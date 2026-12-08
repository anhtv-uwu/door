import 'dart:async';
import 'dart:collection';
import 'dart:js_interop';
import 'dart:typed_data';

import '../core/ble/framing.dart';
import '../core/ble/transport.dart';
import '../core/errors.dart';
import 'ble_types.dart';

// Bindings for web/ourlock_web.js (Web Bluetooth in Chrome and in
// Bluefy on iOS). Async calls resolve to result maps; see that file.

@JS('ourlockBleIsSupported')
external bool _jsIsSupported();

@JS('ourlockBleGetAvailability')
external JSPromise<JSBoolean> _jsGetAvailability();

@JS('ourlockBleSetAvailabilityHandler')
external void _jsSetAvailabilityHandler(JSFunction fn);

@JS('ourlockBleSetNotifyHandler')
external void _jsSetNotifyHandler(JSFunction fn);

@JS('ourlockBleSetDisconnectHandler')
external void _jsSetDisconnectHandler(JSFunction fn);

@JS('ourlockBleRequestDevice')
external JSPromise<JSObject> _jsRequestDevice(
  JSString serviceUuid,
  JSString prefixesCsv,
);

@JS('ourlockBleKnownName')
external JSString? _jsKnownName(JSString id);

@JS('ourlockBleConnect')
external JSPromise<JSObject> _jsConnect(JSString id, JSString serviceUuid);

@JS('ourlockBleSubscribe')
external JSPromise<JSObject> _jsSubscribe(
  JSString id,
  JSString serviceUuid,
  JSString charUuid,
);

@JS('ourlockBleWrite')
external JSPromise<JSObject> _jsWrite(
  JSString id,
  JSString serviceUuid,
  JSString charUuid,
  JSUint8Array bytes,
);

@JS('ourlockBleDisconnect')
external JSPromise<JSObject> _jsDisconnect(JSString id);

/// Web Bluetooth backend behind [BleService] on web builds.
///
/// Scanning works differently from mobile: browsers have no ambient
/// scan list, so [startScan] opens the system device picker (it must
/// be called from a user tap) and emits the picked lock as one
/// [scanResults] event. Cancelling the picker is silent. A picked
/// device stays usable for the rest of the page session; after a
/// page reload the user must pick it once more, which
/// [LockTransport.connect] reports as [LockNotFound].
class WebBleService {
  WebBleService() {
    _jsSetNotifyHandler(_onNotify.toJS);
    _jsSetDisconnectHandler(_onDisconnected.toJS);
    _jsSetAvailabilityHandler(_onAvailability.toJS);
  }

  final _scanOut = StreamController<DiscoveredLock>.broadcast();
  final _stateOut = StreamController<BleState>.broadcast();
  final _notifyOut =
      StreamController<({String id, String uuid, Uint8List value})>.broadcast();
  final _disconnectOut = StreamController<String>.broadcast();
  final _activeTransports = <String, _WebLockTransport>{};

  void _onNotify(JSString id, JSString uuid, JSUint8Array bytes) {
    _notifyOut.add((
      id: id.toDart,
      uuid: uuid.toDart.toLowerCase(),
      value: bytes.toDart,
    ));
  }

  void _onDisconnected(JSString id, JSString reason) {
    _disconnectOut.add(id.toDart);
  }

  void _onAvailability(JSBoolean available) {
    _stateOut.add(available.toDart ? BleState.on : BleState.off);
  }

  Stream<DiscoveredLock> get scanResults => _scanOut.stream;
  Stream<BleState> get stateChanges => _stateOut.stream;

  Future<BleState> state() async {
    try {
      if (!_jsIsSupported()) return BleState.unsupported;
      final available = (await _jsGetAvailability().toDart).toDart;
      return available ? BleState.on : BleState.off;
    } catch (_) {
      return BleState.unknown;
    }
  }

  /// The device picker itself is the permission grant on web.
  Future<BleState> requestPermission() => state();

  Future<bool> enable() async => false;

  Future<void> startScan() async {
    final result = await _result(
      _jsRequestDevice(
        LockGatt.service.toJS,
        LockGatt.namePrefixes.join(',').toJS,
      ),
    );
    if (result['cancelled'] == true) return;
    final id = result['id'] as String? ?? '';
    if (id.isEmpty) return;
    _scanOut.add(
      DiscoveredLock(
        id: id,
        name: result['name'] as String? ?? 'Smart lock',
        // Web Bluetooth does not expose RSSI before connecting.
        rssi: -60,
        serviceUuids: const [LockGatt.service],
        seenAt: DateTime.now(),
      ),
    );
  }

  Future<void> stopScan() async {}

  Future<String?> knownName(String id) async {
    try {
      return _jsKnownName(id.toJS)?.toDart;
    } catch (_) {
      return null;
    }
  }

  LockTransport transportFor(String deviceId) {
    final transport = _WebLockTransport(this, deviceId);
    _activeTransports[deviceId] = transport;
    return transport;
  }

  static Future<Map<Object?, Object?>> _result(
    JSPromise<JSObject> promise,
  ) async {
    final map = ((await promise.toDart).dartify() as Map?) ?? const {};
    final result = map.cast<Object?, Object?>();
    if (result['ok'] == true) return result;
    throw _mapCode(
      result['code'] as String? ?? 'gatt_error',
      result['message'] as String? ?? '',
    );
  }

  static LockException _mapCode(String code, String message) {
    final detail = '$code: $message';
    return switch (code) {
      'off' => BluetoothUnavailable(BluetoothIssue.off, detail),
      'unauthorized' => BluetoothUnavailable(
        BluetoothIssue.unauthorized,
        detail,
      ),
      'unsupported' => BluetoothUnavailable(BluetoothIssue.unsupported, detail),
      'not_found' || 'no_service' => LockNotFound(detail),
      'timeout' => LockTimeout(detail),
      _ => ConnectionFailed(detail),
    };
  }
}

/// [LockTransport] over a picked Web Bluetooth device. Framing and
/// reassembly are identical to the mobile bridge; writes use 20-byte
/// chunks because Web Bluetooth hides the negotiated MTU.
class _WebLockTransport implements LockTransport {
  _WebLockTransport(this._ble, this._deviceId);

  final WebBleService _ble;
  final String _deviceId;
  bool _closed = false;
  Timer? _disconnectGrace;
  StreamSubscription<({String id, String uuid, Uint8List value})>? _notifySub;
  StreamSubscription<String>? _disconnectSub;
  final _assemblers = <LockChannel, FrameAssembler>{};
  final _queues = <LockChannel, Queue<Uint8List>>{};
  final _waiters = <LockChannel, Completer<Uint8List>>{};
  final _earlyChunks = <LockChannel, List<Uint8List>>{
    for (final channel in LockChannel.values) channel: <Uint8List>[],
  };

  static String _uuid(LockChannel c) =>
      c == LockChannel.pairing ? LockGatt.pairing : LockGatt.admin;

  @override
  Future<void> connect() async {
    _notifySub = _ble._notifyOut.stream.listen(_onNotify);
    _disconnectSub = _ble._disconnectOut.stream.listen((id) {
      if (id == _deviceId && !_closed) {
        _closed = true;
        // A reply whose notifications were already handed to Dart
        // can still be queued behind this disconnect event (locks
        // often drop the link right after answering). Give complete
        // frames a brief chance to reach waiters before failing them.
        _disconnectGrace = Timer(const Duration(milliseconds: 300), () {
          _disconnectGrace = null;
          _failWaiters(const ConnectionFailed('disconnected'));
        });
      }
    });
    try {
      await WebBleService._result(
        _jsConnect(_deviceId.toJS, LockGatt.service.toJS),
      );
    } catch (_) {
      await _notifySub?.cancel();
      await _disconnectSub?.cancel();
      rethrow;
    }
  }

  @override
  Future<void> subscribe(LockChannel channel) async {
    _assemblers[channel] = FrameAssembler(resyncToFirstCborMap: true);
    _queues[channel] = Queue<Uint8List>();
    final early = _earlyChunks[channel]!;
    final replay = [...early];
    early.clear();
    for (final chunk in replay) {
      _feed(channel, chunk);
    }
    await WebBleService._result(
      _jsSubscribe(_deviceId.toJS, LockGatt.service.toJS, _uuid(channel).toJS),
    );
  }

  @override
  Future<void> send(LockChannel channel, Uint8List message) async {
    for (final chunk in frameAndChunk(
      message,
      chunkSize: chunkSizeForMtu(23),
    )) {
      await WebBleService._result(
        _jsWrite(
          _deviceId.toJS,
          LockGatt.service.toJS,
          _uuid(channel).toJS,
          chunk.toJS,
        ),
      );
    }
  }

  @override
  Future<Uint8List> receive(LockChannel channel, Duration timeout) async {
    final queue = _queues[channel];
    if (queue == null) {
      throw ProtocolError('receive before subscribe on $channel');
    }
    if (queue.isNotEmpty) return queue.removeFirst();
    if (_closed) throw const ConnectionFailed('link closed');
    final waiter = Completer<Uint8List>();
    _waiters[channel] = waiter;
    try {
      return await waiter.future.timeout(timeout);
    } on TimeoutException {
      if (identical(_waiters[channel], waiter)) _waiters.remove(channel);
      throw LockTimeout('no message on $channel within $timeout');
    }
  }

  @override
  Future<void> close() async {
    final gracePending = _disconnectGrace != null;
    _disconnectGrace?.cancel();
    _disconnectGrace = null;
    if (_closed && !gracePending) return;
    _closed = true;
    _failWaiters(const ConnectionFailed('link closed'));
    await _notifySub?.cancel();
    await _disconnectSub?.cancel();
    final isCurrent = identical(_ble._activeTransports[_deviceId], this);
    if (isCurrent) _ble._activeTransports.remove(_deviceId);
    if (!isCurrent) return;
    try {
      await _jsDisconnect(_deviceId.toJS).toDart;
    } catch (_) {
      // Already gone is fine on teardown.
    }
  }

  void _onNotify(({String id, String uuid, Uint8List value}) e) {
    if (e.id != _deviceId) return;
    final channel = e.uuid == LockGatt.pairing
        ? LockChannel.pairing
        : e.uuid == LockGatt.admin
        ? LockChannel.admin
        : null;
    if (channel == null) return;
    if (!_assemblers.containsKey(channel)) {
      final early = _earlyChunks[channel]!;
      early.add(Uint8List.fromList(e.value));
      if (early.length > 64) early.removeAt(0);
      return;
    }
    _feed(channel, e.value);
  }

  void _feed(LockChannel channel, Uint8List value) {
    final assembler = _assemblers[channel];
    if (assembler == null) return;
    for (final message in assembler.feed(value)) {
      final waiter = _waiters.remove(channel);
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete(message);
      } else {
        _queues[channel]?.add(message);
      }
    }
  }

  void _failWaiters(LockException error) {
    for (final waiter in _waiters.values) {
      if (!waiter.isCompleted) waiter.completeError(error);
    }
    _waiters.clear();
  }
}
