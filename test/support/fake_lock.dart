import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:ourlock/core/ble/framing.dart';
import 'package:ourlock/core/ble/transport.dart';
import 'package:ourlock/core/cbor.dart';
import 'package:ourlock/core/crypto/ccm.dart';
import 'package:ourlock/core/crypto/dart_engine.dart';
import 'package:ourlock/core/errors.dart';
import 'package:ourlock/core/hex.dart';

/// In-memory IoT door lock playing the lock's side of the protocol, with
/// the protocol's little-endian key encoding. Every message crosses the real
/// framing code in 20-byte chunks, both ways.
class FakeLock {
  FakeLock({int seed = 1}) : _random = Random(seed) {
    _privateKey = p256GeneratePrivateKeyLe(_random);
    _publicKey = p256PublicKeyLe(_privateKey);
  }

  final Random _random;
  late final Uint8List _privateKey;
  late final Uint8List _publicKey;

  // ---- persistent lock state
  Uint8List? adminKey;
  Uint8List? password;
  bool get paired => adminKey != null;
  String pin = '1234567890';
  bool unlocked = false;
  int doorState = 0;
  final cards = <String>{};
  int? commitTime;
  bool wiped = false;
  Uint8List logs = Uint8List.fromList([1, 2, 3, 4]);
  bool logsHaveMore = true;

  /// Entry-id range reported with each log page (response fields
  /// 14/15), as current firmware sends it. Null omits the fields.
  int? logsRemoveIdStart;
  int? logsRemoveIdEnd;

  /// Send the has-more flag (field 13) as integer 1/0 instead of bool.
  bool logsHasMoreAsInt = false;

  /// Distinct pages served in order within one connection when
  /// non-empty; the last page reports no more.
  List<Uint8List> logPageSequence = [];

  /// 1-based count of the log request on which the link drops
  /// instead of replying (per connection). -1 disables.
  int dropOnLogRequest = -1;
  Uint8List firmware = Uint8List.fromList([0x01, 0x0a, 0xff]);

  // ---- behaviour switches
  /// Result codes to answer per command instead of 0.
  final rejections = <int, int>{};

  /// Commands whose effect is applied (state change, actuation) but
  /// whose reply is never sent because the link drops first, like a
  /// lock that sleeps immediately after driving its motor.
  final dropBeforeReplyFor = <int>{};

  /// Never answer admin commands.
  bool silent = false;

  /// Send an unsolicited card event before every command response.
  bool strayEventBeforeResponse = false;

  /// Framed payloads to emit on the admin channel immediately before
  /// the real admin step 1 challenge (stale/status notifications).
  List<Uint8List> adminPreStep1Frames = [];

  /// Number of initial admin connections that emit only a garbage
  /// frame and no valid step 1 challenge.
  int adminGarbageOnlyConnections = 0;

  /// Card UIDs "tapped" on the reader during add/remove-by-tap modes.
  List<Uint8List> taps = [];
  Duration tapInterval = const Duration(milliseconds: 60);

  /// Send one undecryptable message before the first tap.
  bool garbageBeforeTaps = false;

  /// Scales every receive timeout (to test timeouts quickly).
  double timeScale = 1;

  /// Make `connect()` fail.
  bool unreachable = false;

  // ---- observations
  final commands = <Map<Object?, Object?>>[];
  final connections = <FakeConnection>[];

  /// Use as the client's `TransportFactory`.
  LockTransport open() {
    final c = FakeConnection._(this);
    connections.add(c);
    return c;
  }

  Uint8List _bytes(int n) =>
      Uint8List.fromList(List.generate(n, (_) => _random.nextInt(256)));
}

class FakeConnection implements LockTransport {
  FakeConnection._(this.lock);

  final FakeLock lock;
  bool connected = false;
  bool closed = false;

  final _inbox = {for (final c in LockChannel.values) c: _Inbox()};
  final _toApp = {for (final c in LockChannel.values) c: FrameAssembler()};
  final _toLock = {for (final c in LockChannel.values) c: FrameAssembler()};
  final _subscribed = <LockChannel>{};
  final _timers = <Timer>[];

  // pairing session (lock side)
  Uint8List? _pairKey, _pairFromApp, _pairToApp, _pendingPassword;

  // admin session (lock side)
  Uint8List? _adminLockNonce, _adminFromApp, _adminToApp;
  bool _authenticated = false;
  int _logRequests = 0;
  int _logPageIndex = 0;

  /// Simulates the lock dropping the BLE link mid-conversation.
  void _dropLink() {
    connected = false;
    for (final inbox in _inbox.values) {
      inbox.fail(const ConnectionFailed('fake: disconnected'));
    }
  }

  @override
  Future<void> connect() async {
    if (lock.unreachable) throw const ConnectionFailed('fake: unreachable');
    if (closed) throw const ConnectionFailed('fake: closed');
    connected = true;
  }

  @override
  Future<void> subscribe(LockChannel channel) async {
    _checkOpen();
    _subscribed.add(channel);
    if (channel == LockChannel.admin && lock.paired) {
      for (final frame in lock.adminPreStep1Frames) {
        _deliver(channel, frame);
      }
      if (lock.adminGarbageOnlyConnections > 0) {
        lock.adminGarbageOnlyConnections--;
        _deliver(channel, Uint8List.fromList([0xff, 0x00, 0x55]));
        return;
      }
      // Admin step 1 goes out as soon as notifications are enabled.
      _adminLockNonce = lock._bytes(12);
      _deliver(channel, Cbor.encode({0: 6, 11: _adminLockNonce}));
    }
  }

  @override
  Future<void> send(LockChannel channel, Uint8List message) async {
    _checkOpen();
    for (final chunk in frameAndChunk(message, chunkSize: 20)) {
      for (final m in _toLock[channel]!.feed(chunk)) {
        channel == LockChannel.pairing ? _onPairing(m) : _onAdmin(m);
      }
    }
  }

  @override
  Future<Uint8List> receive(LockChannel channel, Duration timeout) {
    _checkOpen();
    if (!_subscribed.contains(channel)) {
      throw StateError('receive before subscribe');
    }
    return _inbox[channel]!.take(timeout * lock.timeScale);
  }

  @override
  Future<void> close() async {
    closed = true;
    for (final t in _timers) {
      t.cancel();
    }
  }

  void _checkOpen() {
    if (!connected || closed) {
      throw const ConnectionFailed('fake: not connected');
    }
  }

  void _deliver(LockChannel channel, Uint8List message) {
    if (closed) return;
    for (final chunk in frameAndChunk(message, chunkSize: 20)) {
      for (final m in _toApp[channel]!.feed(chunk)) {
        _inbox[channel]!.push(m);
      }
    }
  }

  // ------------------------------------------------------------ pairing

  void _onPairing(Uint8List m) {
    if (lock.paired) return; // not in pairing mode: stays silent
    if (_pairKey == null) {
      final s1 = Cbor.decodeMap(m);
      if (s1[0] != 1) throw StateError('expected pairing step 1');
      final nonce = lock._bytes(12);
      _pairKey = p256SharedSecretLe(
        lock._privateKey,
        s1[11] as Uint8List,
      ).sublist(0, 16);
      _pairFromApp = Uint8List.fromList(nonce);
      _deliver(
        LockChannel.pairing,
        Cbor.encode({0: 2, 11: lock._publicKey, 12: nonce, 13: 185}),
      );
    } else if (_pairToApp == null) {
      final s3 = _open(_pairKey!, _pairFromApp!, m);
      if (s3[0] != 3) throw StateError('expected pairing step 3');
      _pairToApp = Uint8List.fromList(s3[11] as Uint8List);
      _pendingPassword = lock._bytes(16);
      // Six entries, like the real lock (covers the 0xA6 stored-blob case).
      _seal(LockChannel.pairing, _pairKey!, _pairToApp!, {
        0: 4,
        11: true,
        12: 1,
        13: Uint8List(2),
        14: 3,
        17: _pendingPassword,
      });
    } else {
      final c = _open(_pairKey!, _pairFromApp!, m);
      if (c[0] != 5) throw StateError('expected pairing commit');
      lock
        ..commitTime = c[11] as int
        ..adminKey = _pairKey
        ..password = _pendingPassword;
    }
  }

  // ------------------------------------------------------------ admin

  void _onAdmin(Uint8List m) {
    final key = lock.adminKey!;
    if (!_authenticated) {
      Map<Object?, Object?>? s2;
      try {
        s2 = _open(
          key,
          _adminLockNonce!,
          Uint8List.fromList(m),
          advance: false,
        );
      } catch (_) {}
      if (s2 == null || s2[0] != 7) {
        // Wrong admin key: answer with noise the app cannot authenticate.
        _deliver(LockChannel.admin, lock._bytes(24));
        return;
      }
      _adminFromApp = Uint8List.fromList(_adminLockNonce!);
      incrementNonce(_adminFromApp!);
      _adminToApp = Uint8List.fromList(s2[11] as Uint8List);
      _authenticated = true;
      _seal(LockChannel.admin, key, _adminToApp!, {0: 8, 11: true});
      return;
    }

    final cmd = _open(key, _adminFromApp!, m);
    lock.commands.add(cmd);
    if (lock.silent) return;
    final op = cmd[0] as int;
    void reply(Map<int, Object?> r) {
      if (lock.dropBeforeReplyFor.contains(op)) {
        _dropLink();
        return;
      }
      _seal(LockChannel.admin, key, _adminToApp!, r);
    }

    if (lock.strayEventBeforeResponse) {
      reply({
        0: 101,
        11: Uint8List.fromList([9, 9, 9, 9]),
      });
    }
    if (!_same(cmd[11], lock.password)) return reply({0: op + 1, 11: 2});
    final rejection = lock.rejections[op];
    if (rejection != null) return reply({0: op + 1, 11: rejection});

    switch (op) {
      case 49:
        lock.pin = ascii.decode(cmd[12] as Uint8List);
        reply({0: 50, 11: 0});
      case 21:
        lock.unlocked = true;
        reply({0: 22, 11: 0});
      case 51:
        lock.unlocked = false;
        reply({0: 52, 11: 0});
      case 31:
        reply({0: 32, 11: 0, 12: lock.unlocked, 14: lock.doorState});
      case 65:
        final list = cmd[13];
        if (list is Uint8List) {
          for (final card in Cbor.decode(list) as List<Object?>) {
            lock.cards.add(hexEncode((card as Map)[11] as Uint8List));
          }
          reply({0: 66, 11: 0});
        } else {
          reply({0: 66, 11: 0});
          _scheduleTaps(add: true);
        }
      case 67:
        reply({0: 68, 11: 0});
        _scheduleTaps(add: false);
      case 69:
        final known = lock.cards.remove(hexEncode(cmd[12] as Uint8List));
        reply({0: 70, 11: known ? 0 : 3});
      case 41:
        _logRequests++;
        if (_logRequests == lock.dropOnLogRequest) {
          _dropLink();
          return;
        }
        final sequenced = lock.logPageSequence.isNotEmpty;
        final data = sequenced
            ? lock.logPageSequence[_logPageIndex <
                      lock.logPageSequence.length
                  ? _logPageIndex
                  : lock.logPageSequence.length - 1]
            : lock.logs;
        final haveMore = sequenced
            ? _logPageIndex < lock.logPageSequence.length - 1
            : lock.logsHaveMore;
        if (sequenced) _logPageIndex++;
        reply({
          0: 42,
          11: 0,
          12: data,
          13: lock.logsHasMoreAsInt ? (haveMore ? 1 : 0) : haveMore,
          if (lock.logsRemoveIdStart != null) 14: lock.logsRemoveIdStart,
          if (lock.logsRemoveIdEnd != null) 15: lock.logsRemoveIdEnd,
        });
      case 87:
        reply({0: 88, 11: 0, 12: lock.firmware});
      case 15:
        lock
          ..wiped = cmd[12] == true
          ..cards.clear();
        reply({0: 16, 11: 0});
      default:
        reply({0: op + 1, 11: 1});
    }
  }

  void _scheduleTaps({required bool add}) {
    final key = lock.adminKey!;
    var delay = lock.tapInterval;
    if (lock.garbageBeforeTaps) {
      _timers.add(
        Timer(delay, () {
          // Undecryptable, but it still uses up one lock → app nonce.
          _deliver(LockChannel.admin, lock._bytes(20));
          incrementNonce(_adminToApp!);
        }),
      );
      delay += lock.tapInterval;
    }
    for (final uid in lock.taps) {
      _timers.add(
        Timer(delay, () {
          final hex = hexEncode(uid);
          add ? lock.cards.add(hex) : lock.cards.remove(hex);
          _seal(LockChannel.admin, key, _adminToApp!, {
            0: add ? 101 : 102,
            11: uid,
          });
        }),
      );
      delay += lock.tapInterval;
    }
  }

  /// Decrypts with [nonce] (advancing it unless told not to) and decodes.
  Map<Object?, Object?> _open(
    Uint8List key,
    Uint8List nonce,
    Uint8List m, {
    bool advance = true,
  }) {
    try {
      return Cbor.decodeMap(AesCcm(key).decrypt(nonce, m));
    } finally {
      if (advance) incrementNonce(nonce);
    }
  }

  void _seal(
    LockChannel channel,
    Uint8List key,
    Uint8List nonce,
    Map<int, Object?> message,
  ) {
    _deliver(channel, AesCcm(key).encrypt(nonce, Cbor.encode(message)));
    incrementNonce(nonce);
  }

  static bool _same(Object? a, Uint8List? b) =>
      a is Uint8List &&
      b != null &&
      a.length == b.length &&
      hexEncode(a) == hexEncode(b);
}

/// Message queue for one characteristic; [take] honours its timeout and
/// throws [LockTimeout], like a real transport.
class _Inbox {
  final _items = Queue<Uint8List>();
  Completer<void>? _waiter;
  Object? _failure;

  void push(Uint8List m) {
    _items.add(m);
    _waiter?.complete();
    _waiter = null;
  }

  void fail(Object error) {
    _failure ??= error;
    _waiter?.complete();
    _waiter = null;
  }

  Future<Uint8List> take(Duration timeout) async {
    final clock = Stopwatch()..start();
    while (_items.isEmpty) {
      final failure = _failure;
      if (failure != null) throw failure;
      final left = timeout - clock.elapsed;
      if (left <= Duration.zero) throw const LockTimeout('fake: no message');
      final waiter = _waiter ??= Completer<void>();
      try {
        await waiter.future.timeout(left);
      } on TimeoutException {
        throw const LockTimeout('fake: no message');
      }
    }
    return _items.removeFirst();
  }
}
