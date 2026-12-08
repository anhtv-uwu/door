import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

import '../core/ble/framing.dart';
import '../core/ble/transport.dart';
import '../core/errors.dart';
import '../core/hex.dart';
import 'ble_types.dart';
import 'ble_web_stub.dart'
    if (dart.library.js_interop) 'ble_web.dart'
    as web_ble;

export 'ble_types.dart';

/// Unified BLE facade. On Android/iOS it talks to the
/// `ourlock/ble` bridges (Android `BleBridge.kt`, iOS `BleBridge` in
/// `AppDelegate.swift`); on web it delegates to Web Bluetooth (see
/// `ble_web.dart`, for Chrome and Bluefy). All framing and protocol
/// work stays in Dart.
class BleService {
  BleService()
    : _web = kIsWeb ? web_ble.WebBleService() : null,
      _methods = const MethodChannel('ourlock/ble'),
      _events = const EventChannel('ourlock/ble/events');

  final web_ble.WebBleService? _web;
  final MethodChannel _methods;
  final EventChannel _events;
  final _activeTransports = <String, _ChannelTransport>{};
  Stream<Map<Object?, Object?>>? _rawEvents;

  Stream<Map<Object?, Object?>> get _raw => _rawEvents ??= _events
      .receiveBroadcastStream()
      .map((e) => (e as Map).cast<Object?, Object?>());

  Stream<DiscoveredLock> get scanResults => _web != null
      ? _web.scanResults
      : _raw.where((e) => e['event'] == 'scan').map((e) {
          final mfr = e['manufacturerData'];
          return DiscoveredLock(
            id: e['id'] as String? ?? '',
            name: e['name'] as String? ?? 'Smart lock',
            rssi: (e['rssi'] as num?)?.toInt() ?? -100,
            serviceUuids: [
              for (final u in (e['serviceUuids'] as List? ?? const [])) '$u',
            ],
            manufacturerDataHex: mfr is Uint8List && mfr.isNotEmpty
                ? hexEncode(mfr)
                : null,
            seenAt: DateTime.now(),
          );
        });

  Stream<BleState> get stateChanges => _web != null
      ? _web.stateChanges
      : _raw
            .where((e) => e['event'] == 'state')
            .map((e) => parseBleState(e['state']));

  Future<BleState> state() async {
    if (_web != null) return _web.state();
    try {
      return parseBleState(await _methods.invokeMethod<Object?>('state'));
    } on MissingPluginException {
      return BleState.unknown;
    } on PlatformException {
      return BleState.unknown;
    }
  }

  Future<BleState> requestPermission() async {
    if (_web != null) return _web.requestPermission();
    try {
      return parseBleState(
        await _methods.invokeMethod<Object?>('requestPermission'),
      );
    } on MissingPluginException {
      return BleState.unknown;
    } on PlatformException catch (e) {
      throw _mapError(e);
    }
  }

  /// Android: system "turn on Bluetooth" dialog. iOS has no equivalent
  /// and returns false; the UI then deep-links to Settings.
  Future<bool> enable() async {
    if (_web != null) return _web.enable();
    try {
      return await _methods.invokeMethod<bool>('enable') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> startScan() =>
      _web != null ? _web.startScan() : _call('startScan');
  Future<void> stopScan() => _web != null ? _web.stopScan() : _call('stopScan');

  Future<String?> knownName(String id) async {
    if (_web != null) return _web.knownName(id);
    try {
      return await _methods.invokeMethod<String>('knownName', {'id': id});
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// A fresh message-level link to [deviceId] for [LockClient].
  LockTransport transportFor(String deviceId) {
    if (_web != null) return _web.transportFor(deviceId);
    final transport = _ChannelTransport(this, deviceId);
    _activeTransports[deviceId] = transport;
    return transport;
  }

  Future<void> _call(String method, [Map<String, Object?>? args]) async {
    try {
      await _methods.invokeMethod<void>(method, args);
    } on MissingPluginException {
      throw const BluetoothUnavailable(
        BluetoothIssue.unsupported,
        'no BLE bridge on this platform',
      );
    } on PlatformException catch (e) {
      throw _mapError(e);
    }
  }

  static LockException _mapError(PlatformException e) {
    final detail = '${e.code}: ${e.message ?? ''}';
    return switch (e.code) {
      'off' => BluetoothUnavailable(BluetoothIssue.off, detail),
      'unauthorized' || 'locationOff' => BluetoothUnavailable(
        BluetoothIssue.unauthorized,
        detail,
      ),
      'unsupported' => BluetoothUnavailable(BluetoothIssue.unsupported, detail),
      'not_found' => LockNotFound(detail),
      'timeout' => LockTimeout(detail),
      _ => ConnectionFailed(detail),
    };
  }
}

/// [LockTransport] over the bridge: length-prefix framing and MTU
/// chunking in Dart, one bridge `write` awaited at a time (the bridges
/// allow exactly one pending GATT operation).
class _ChannelTransport implements LockTransport {
  _ChannelTransport(this._ble, this._deviceId);

  final BleService _ble;
  final String _deviceId;
  int _mtu = 23;
  bool _closed = false;
  Timer? _disconnectGrace;
  StreamSubscription<Map<Object?, Object?>>? _sub;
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
    _sub = _ble._raw.listen(_onEvent);
    try {
      final res = await _ble._methods.invokeMapMethod<String, Object?>(
        'connect',
        {'id': _deviceId, 'timeoutMs': 12000},
      );
      _mtu = (res?['mtu'] as num?)?.toInt() ?? 23;
    } on MissingPluginException {
      throw const BluetoothUnavailable(
        BluetoothIssue.unsupported,
        'no BLE bridge on this platform',
      );
    } on PlatformException catch (e) {
      throw BleService._mapError(e);
    }
  }

  @override
  Future<void> subscribe(LockChannel channel) async {
    // Buffer from connect on: a lock with notifications already
    // enabled from an earlier session can emit its challenge before
    // subscribe() runs. Replay those chunks first, then enable.
    _assemblers[channel] = FrameAssembler(resyncToFirstCborMap: true);
    _queues[channel] = Queue<Uint8List>();
    final early = _earlyChunks[channel]!;
    final replay = [...early];
    early.clear();
    for (final chunk in replay) {
      _feed(channel, chunk);
    }
    await _ble._call('enableNotifications', {
      'id': _deviceId,
      'characteristic': _uuid(channel),
    });
  }

  @override
  Future<void> send(LockChannel channel, Uint8List message) async {
    for (final chunk in frameAndChunk(
      message,
      chunkSize: chunkSizeForMtu(_mtu),
    )) {
      await _ble._call('write', {
        'id': _deviceId,
        'characteristic': _uuid(channel),
        'value': chunk,
      });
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
    await _sub?.cancel();
    // A newer transport for the same lock may already own the bridge
    // link; this stale transport must not disconnect it.
    final isCurrent = identical(_ble._activeTransports[_deviceId], this);
    if (isCurrent) _ble._activeTransports.remove(_deviceId);
    if (!isCurrent) return;
    try {
      await _ble._methods.invokeMethod<void>('disconnect', {'id': _deviceId});
    } on MissingPluginException {
      // Nothing to disconnect without a bridge.
    } on PlatformException {
      // Already gone is fine on teardown.
    }
  }

  void _onEvent(Map<Object?, Object?> e) {
    if (e['id'] != _deviceId) return;
    switch (e['event']) {
      case 'notify':
        final uuid = (e['characteristic'] as String? ?? '').toLowerCase();
        final channel = uuid == LockGatt.pairing
            ? LockChannel.pairing
            : uuid == LockGatt.admin
            ? LockChannel.admin
            : null;
        final value = e['value'];
        if (channel == null || value is! Uint8List) return;
        if (!_assemblers.containsKey(channel)) {
          final early = _earlyChunks[channel]!;
          early.add(Uint8List.fromList(value));
          if (early.length > 64) early.removeAt(0);
          return;
        }
        _feed(channel, value);
      case 'disconnected':
        _closed = true;
        // A reply whose notifications are already in flight can be
        // queued behind this event (locks often drop the link right
        // after answering); give complete frames a brief chance to
        // reach waiters before failing them.
        _disconnectGrace = Timer(const Duration(milliseconds: 300), () {
          _disconnectGrace = null;
          _failWaiters(ConnectionFailed('disconnected: ${e['reason']}'));
        });
    }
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
