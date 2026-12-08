import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../ble/transport.dart';
import '../cbor.dart';
import '../crypto/engine.dart';
import '../errors.dart';
import '../hex.dart';
import '../share_token.dart' show normalizePassword;

/// Credentials produced by pairing. Whoever holds these controls the lock.
class LockKeys {
  const LockKeys({required this.adminKey, required this.password});

  /// 16 bytes, from ECDH during pairing.
  final Uint8List adminKey;

  /// Pairing step 4 field 17; sent as field 11 of every admin command.
  final Uint8List password;
}

class LockStatus {
  const LockStatus({this.unlocked, this.doorState, this.raw = const {}});

  /// Status field 12: whether the bolt is open. Null if absent.
  final bool? unlocked;

  /// Status field 14: 0 = closed, 1 = open, other = unknown/sensor absent.
  final int? doorState;

  /// The full decoded response, for diagnostics.
  final Map<Object?, Object?> raw;

  bool? get doorOpen => switch (doorState) {
    0 => false,
    1 => true,
    _ => null,
  };
}

/// Pairing progress, in order. Drives the setup wizard's live checklist.
enum PairStage { connecting, exchangingKeys, confirming, saving, done }

/// Progress of any admin operation: connect → authenticate → command.
enum LinkPhase { connecting, authenticating, working }

typedef PhaseCallback = void Function(LinkPhase phase);

sealed class CardEvent {
  const CardEvent();
}

/// The lock accepted the add/remove-by-tap request and is listening.
class CardModeReady extends CardEvent {
  const CardModeReady(this.window);
  final Duration window;
}

/// A card was tapped on the lock's reader during the window.
class CardDetected extends CardEvent {
  const CardDetected(this.uidHex, {required this.added});
  final String uidHex;

  /// true for add mode (event 101), false for remove mode (event 102).
  final bool added;
}

class LogsPage {
  const LogsPage(
    this.data, {
    required this.hasMore,
    this.removeIdStart,
    this.removeIdEnd,
  });

  /// Opaque log blob (response field 12), in whatever sealed format
  /// the lock firmware emits; see `activity_log.dart` for the local
  /// best-effort decoder.
  final Uint8List data;

  /// Whether another page follows in the same session (field 13).
  final bool hasMore;

  /// First/last entry ids covered by this page (fields 14/15) when
  /// the firmware reports them; the range identifies the page's
  /// entries for later de-duplication/removal bookkeeping.
  final int? removeIdStart;
  final int? removeIdEnd;
}

/// Admin command and response codes. Responses are request + 1; card
/// events arrive unsolicited during card modes.
abstract final class LockCommand {
  static const unpair = 15;
  static const unlock = 21;
  static const status = 31;
  static const readLogs = 41;
  static const setMasterPin = 49;
  static const lock = 51;
  static const addCard = 65;
  static const removeCardByTap = 67;
  static const removeCard = 69;
  static const firmwareVersion = 87;
  static const cardAddedEvent = 101;
  static const cardRemovedEvent = 102;

  /// `Keycard.type` inside an add-by-UID request.
  static const keycardType = 206;
}

/// The BLE door-lock pairing + admin protocol over a [LockTransport].
///
/// One BLE session per call: connect, authenticate,
/// run the command, disconnect. Every method throws `LockException`
/// subtypes from `errors.dart` (argument errors aside, and errors thrown by
/// the caller's own `onKeys` callback, which propagate unchanged).
class LockClient {
  LockClient({
    required this.crypto,
    required this.openTransport,
    this.log,
    Random? random,
    this.commitSettle = const Duration(milliseconds: 900),
  }) : _random = random ?? Random.secure();

  final CryptoEngine crypto;
  final TransportFactory openTransport;
  final void Function(String line)? log;

  /// Pause after the pairing commit before disconnecting (900 ms by default).
  final Duration commitSettle;
  final Random _random;

  static const handshakeTimeout = Duration(seconds: 8);
  static const commandTimeout = Duration(seconds: 10);
  static const cardPollInterval = Duration(seconds: 1);

  /// Pairs a factory-reset lock.
  ///
  /// [onKeys] is awaited right after the commit message is sent, before the
  /// link is closed, so the caller can persist the keys before anything
  /// else can fail (the lock is paired from that point on).
  Future<LockKeys> pair({
    required Future<void> Function(LockKeys keys) onKeys,
    void Function(PairStage stage)? onStage,
  }) async {
    LockTransport? link;
    PairingCrypto? pc;
    final LockKeys keys;
    try {
      onStage?.call(PairStage.connecting);
      link = openTransport();
      await link.connect();
      await link.subscribe(LockChannel.pairing);

      onStage?.call(PairStage.exchangingKeys);
      pc = await crypto.startPairing();
      await link.send(
        LockChannel.pairing,
        await pc.step1(mtuExchangeSupported: false),
      );
      final step2 = await _receive(
        link,
        LockChannel.pairing,
        handshakeTimeout,
        'pairing step 2',
      );
      final step3 = await _cryptoStep(() => pc!.step3(step2), 'pairing step 2');
      await link.send(LockChannel.pairing, step3);
      final step4raw = await _receive(
        link,
        LockChannel.pairing,
        handshakeTimeout,
        'pairing step 4',
      );
      final step4 = await _cryptoStep(
        () => pc!.step4(step4raw),
        'pairing step 4',
      );
      keys = LockKeys(
        adminKey: await pc.adminKey(),
        password: _pairingPassword(step4),
      );
      _log('pairing step 4 accepted');

      onStage?.call(PairStage.confirming);
      final commit = await pc.commit(_nowSeconds());
      await link.send(LockChannel.pairing, commit);
      _log('pairing commit sent');
    } on LockException {
      await _closeQuietly(pc, link);
      rethrow;
    } catch (e) {
      await _closeQuietly(pc, link);
      throw ProtocolError('pairing: $e');
    }

    try {
      onStage?.call(PairStage.saving);
      await onKeys(keys); // caller errors propagate unchanged
      await Future<void>.delayed(commitSettle);
    } finally {
      await _closeQuietly(pc, link);
    }
    onStage?.call(PairStage.done);
    return keys;
  }

  /// Command 49. [pin] is 4–10 ASCII digits.
  Future<void> setMasterPin(
    LockKeys keys,
    String pin, {
    PhaseCallback? onPhase,
  }) async {
    if (!RegExp(r'^[0-9]{4,10}$').hasMatch(pin)) {
      throw ArgumentError.value('<hidden>', 'pin', 'must be 4–10 digits');
    }
    return _admin(keys, onPhase, (s) async {
      final r = await s.command(LockCommand.setMasterPin, {
        12: Uint8List.fromList(ascii.encode(pin)),
      });
      _checkResult(LockCommand.setMasterPin, r);
    });
  }

  /// Command 21. A link that drops after the command was fully
  /// written is treated as success: the session was authenticated
  /// and locks commonly sleep (dropping BLE) right after driving
  /// the motor, before the result frame can be read.
  Future<void> unlock(LockKeys keys, {PhaseCallback? onPhase}) =>
      _actuate(LockCommand.unlock, keys, onPhase);

  /// Command 51. Same dropped-reply handling as [unlock].
  Future<void> lock(LockKeys keys, {PhaseCallback? onPhase}) =>
      _actuate(LockCommand.lock, keys, onPhase);

  Future<void> _actuate(
    int command,
    LockKeys keys,
    PhaseCallback? onPhase,
  ) async {
    try {
      await _admin(keys, onPhase, (s) async {
        _checkResult(command, await s.command(command, {12: _nowSeconds()}));
      });
    } on ResponseLost catch (e) {
      _log(
        'command $command sent, reply lost (${e.detail}); '
        'treating as actuated',
      );
    }
  }

  /// Command 31.
  ///
  /// The generic result field is not checked for status: only fields 12
  /// and 14 are interpreted.
  Future<LockStatus> status(LockKeys keys, {PhaseCallback? onPhase}) =>
      _admin(keys, onPhase, (s) async {
        final r = await s.command(LockCommand.status, const {});
        final lock = r[12], door = r[14];
        return LockStatus(
          unlocked: lock is bool ? lock : null,
          doorState: door is int ? door : null,
          raw: Map.unmodifiable(r),
        );
      });

  /// Command 65, then events 101 until [window] ends or the listener cancels
  /// (cancelling closes the BLE link). Emits [CardModeReady] first.
  Stream<CardEvent> addCardsByTap(
    LockKeys keys, {
    Duration window = const Duration(seconds: 45),
    PhaseCallback? onPhase,
  }) => _cardMode(keys, add: true, window: window, onPhase: onPhase);

  /// Command 65 with field 13 = CBOR `[{0:206, 11:uid}]`.
  ///
  /// Field 13 carries that array *encoded* as a CBOR
  /// byte string.
  Future<void> addCardByUid(
    LockKeys keys,
    Uint8List uid, {
    int seconds = 45,
    PhaseCallback? onPhase,
  }) async {
    _checkUid(uid);
    if (seconds < 1 || seconds > 0xffff) {
      throw ArgumentError.value(seconds, 'seconds');
    }
    return _admin(keys, onPhase, (s) async {
      final cards = Cbor.encode([
        {0: LockCommand.keycardType, 11: Uint8List.fromList(uid)},
      ]);
      final r = await s.command(LockCommand.addCard, {
        12: seconds,
        13: cards,
      }, expect: LockCommand.addCard + 1);
      _checkResult(LockCommand.addCard, r);
    });
  }

  /// Command 67, then events 102. Same stream contract as [addCardsByTap].
  Stream<CardEvent> removeCardsByTap(
    LockKeys keys, {
    Duration window = const Duration(seconds: 45),
    PhaseCallback? onPhase,
  }) => _cardMode(keys, add: false, window: window, onPhase: onPhase);

  /// Command 69.
  Future<void> removeCardByUid(
    LockKeys keys,
    Uint8List uid, {
    PhaseCallback? onPhase,
  }) async {
    _checkUid(uid);
    return _admin(keys, onPhase, (s) async {
      final r = await s.command(LockCommand.removeCard, {
        12: Uint8List.fromList(uid),
      }, expect: LockCommand.removeCard + 1);
      _checkResult(LockCommand.removeCard, r);
    });
  }

  /// Command 41 (opaque bytes; the lock's own log format).
  Future<LogsPage> readLogs(
    LockKeys keys, {
    int? since,
    PhaseCallback? onPhase,
  }) => _admin(keys, onPhase, (s) => _readLogsPage(s, since));

  /// Downloads every available log page inside **one** admin
  /// session. Reconnecting between pages can race the lock's BLE
  /// stack and make later handshakes see stale frames, so pagination
  /// deliberately reuses the authenticated session. Stops when the
  /// lock reports no more, returns an empty/duplicate page, or
  /// [maxPages] is reached.
  Future<List<LogsPage>> readAllLogs(
    LockKeys keys, {
    int maxPages = 20,
    PhaseCallback? onPhase,
  }) {
    if (maxPages < 1) {
      throw ArgumentError.value(maxPages, 'maxPages', 'must be at least 1');
    }
    return _admin(keys, onPhase, (s) async {
      final pages = <LogsPage>[];
      final seen = <String>{};
      for (var i = 0; i < maxPages; i++) {
        final LogsPage page;
        try {
          page = await _readLogsPage(s, null);
        } on LockException catch (e) {
          // A dropped link or timeout midway must not discard pages
          // already downloaded in this session; the caller archives
          // whatever arrived and a later download re-reads the rest
          // (pages are de-duplicated by exact bytes in the vault).
          // Rejections/auth failures still propagate.
          if (pages.isEmpty ||
              e is! ConnectionFailed &&
                  e is! ResponseLost &&
                  e is! LockTimeout) {
            rethrow;
          }
          _log('log download stopped early, keeping ${pages.length} '
              'page(s): $e');
          break;
        }
        if (page.data.isEmpty) break;
        if (!seen.add(hexEncode(page.data))) break;
        pages.add(page);
        if (!page.hasMore) break;
      }
      return List.unmodifiable(pages);
    });
  }

  Future<LogsPage> _readLogsPage(_AdminSession s, int? since) async {
    final r = await s.command(LockCommand.readLogs, {
      13: since,
    }, expect: LockCommand.readLogs + 1);
    _checkResult(LockCommand.readLogs, r);
    final data = r[12], more = r[13];
    final start = r[14], end = r[15];
    return LogsPage(
      data is Uint8List ? data : Uint8List(0),
      // Firmware sends 1 while more pages follow (older builds use
      // a CBOR bool); anything else ends pagination.
      hasMore: more == true || more == 1,
      removeIdStart: start is int ? start : null,
      removeIdEnd: end is int ? end : null,
    );
  }

  /// Command 87, rendered as uppercase hex bytes joined by dots.
  Future<String> firmwareVersion(LockKeys keys, {PhaseCallback? onPhase}) =>
      _admin(keys, onPhase, (s) async {
        final r = await s.command(LockCommand.firmwareVersion, const {});
        _checkResult(LockCommand.firmwareVersion, r);
        final v = r[12];
        if (v is! Uint8List || v.isEmpty) {
          throw const ProtocolError('lock did not report a firmware version');
        }
        return formatFirmwareVersion(v);
      });

  /// Command 15 with field 12 = true. Wipes PINs/cards/fingerprints on the
  /// lock; the master PIN is kept.
  Future<void> unpair(LockKeys keys, {PhaseCallback? onPhase}) =>
      _admin(keys, onPhase, (s) async {
        _checkResult(
          LockCommand.unpair,
          await s.command(LockCommand.unpair, {12: true}),
        );
      });

  /// `01 0A FF` → `01.0A.FF`.
  static String formatFirmwareVersion(Uint8List bytes) => [
    for (final b in bytes) hexEncode([b], upperCase: true),
  ].join('.');

  // ------------------------------------------------------------ internals

  Future<T> _admin<T>(
    LockKeys keys,
    PhaseCallback? onPhase,
    Future<T> Function(_AdminSession s) body,
  ) async {
    for (var attempt = 0; ; attempt++) {
      LockTransport? link;
      AdminCrypto? session;
      var handshakeComplete = false;
      try {
        try {
          session = await crypto.startAdmin(keys.adminKey);
        } on CryptoFailure catch (e) {
          throw AuthenticationFailed('stored admin key unusable: ${e.message}');
        }

        onPhase?.call(LinkPhase.connecting);
        link = openTransport();
        await link.connect();

        onPhase?.call(LinkPhase.authenticating);
        await link.subscribe(LockChannel.admin);
        // The lock sends step 1 as soon as notifications are enabled.
        // It may first emit one or more stale/status frames on the
        // same characteristic; skip anything that is not a
        // well-formed step 1 challenge instead of aborting the whole
        // admin session.
        final step1 = await _receiveAdminStep1(link);
        final step2 = await _cryptoStep(
          () => session!.step2(step1, mtuExchangeSupported: true),
          'admin step 1',
        );
        await link.send(LockChannel.admin, step2);
        final step3 = await _receive(
          link,
          LockChannel.admin,
          handshakeTimeout,
          'admin step 3',
        );
        try {
          await session.step3(step3);
        } on CryptoFailure catch (e) {
          throw AuthenticationFailed(e.message);
        }
        handshakeComplete = true;
        _log('admin session authenticated');

        onPhase?.call(LinkPhase.working);
        return await body(
          _AdminSession(this, link, session, normalizePassword(keys.password)),
        );
      } catch (e) {
        final failure = (e is LockException || e is ArgumentError)
            ? e
            : ProtocolError('$e');
        if (!handshakeComplete &&
            attempt == 0 &&
            _isRetryableAdminHandshakeFailure(failure)) {
          _log('retrying admin handshake after first attempt failed: $failure');
          await _closeQuietly(session, link);
          session = null;
          link = null;
          await Future<void>.delayed(const Duration(milliseconds: 400));
          continue;
        }
        throw failure;
      } finally {
        await _closeQuietly(session, link);
      }
    }
  }

  static bool _isRetryableAdminHandshakeFailure(Object error) {
    if (error is! ProtocolError && error is! LockTimeout) return false;
    final detail = error is LockException ? (error.detail ?? '') : '$error';
    return detail.contains('admin step 1');
  }

  Stream<CardEvent> _cardMode(
    LockKeys keys, {
    required bool add,
    required Duration window,
    PhaseCallback? onPhase,
  }) {
    if (window < const Duration(seconds: 1) || window.inSeconds > 0xffff) {
      return Stream.error(
        ArgumentError.value(window, 'window', 'must be 1–65535 s'),
      );
    }
    final cmd = add ? LockCommand.addCard : LockCommand.removeCardByTap;
    final event = add
        ? LockCommand.cardAddedEvent
        : LockCommand.cardRemovedEvent;
    var cancelled = false;
    Future<void>? running;
    late final StreamController<CardEvent> controller;

    Future<void> run() => _admin(keys, onPhase, (s) async {
      final r = await s.command(cmd, {12: window.inSeconds}, expect: cmd + 1);
      _checkResult(cmd, r);
      if (cancelled) return;
      controller.add(CardModeReady(window));
      _log('card mode open for ${window.inSeconds} s');
      final clock = Stopwatch()..start();
      while (!cancelled && clock.elapsed < window) {
        final left = window - clock.elapsed;
        final Map<Object?, Object?> ev;
        try {
          ev = await s.receiveMessage(
            left < cardPollInterval ? left : cardPollInterval,
          );
        } on LockTimeout {
          continue;
        } on ProtocolError catch (e) {
          _log('ignored undecodable message in card mode: ${e.detail}');
          continue; // the nonce advanced in step with the lock
        }
        final uid = ev[11];
        if (ev[0] == event && uid is Uint8List) {
          if (!cancelled) {
            controller.add(CardDetected(hexEncode(uid), added: add));
          }
        } else {
          _log('ignored message type ${ev[0]} in card mode');
        }
      }
    });

    controller = StreamController<CardEvent>(
      onListen: () {
        running = run()
            .then<void>(
              (_) {},
              onError: (Object e, StackTrace st) {
                if (!cancelled) controller.addError(e, st);
              },
            )
            .whenComplete(() {
              if (!controller.isClosed) controller.close();
            });
      },
      onCancel: () async {
        cancelled = true;
        await running;
      },
    );
    return controller.stream;
  }

  /// Waits for a well-formed admin step 1 (`{0: 6, 11: 12-byte nonce}`),
  /// ignoring stray framed notifications that can arrive first when a
  /// lock has just finished pairing or a Master PIN change.
  Future<Uint8List> _receiveAdminStep1(LockTransport link) async {
    final clock = Stopwatch()..start();
    var skipped = 0;
    String? firstSkipped;

    while (true) {
      final left = handshakeTimeout - clock.elapsed;
      if (left <= Duration.zero) {
        throw LockTimeout(
          skipped == 0
              ? 'waiting for admin step 1'
              : 'waiting for admin step 1 after $skipped stray '
                    'frame(s); first was $firstSkipped',
        );
      }
      final Uint8List frame;
      try {
        frame = await _receive(link, LockChannel.admin, left, 'admin step 1');
      } on LockTimeout {
        if (skipped == 0) rethrow;
        throw ProtocolError(
          'admin step 1 was not valid CBOR after $skipped stray '
          'frame(s); first was $firstSkipped',
        );
      }
      if (_isAdminStep1(frame)) return frame;

      skipped++;
      final preview = _framePreview(frame);
      firstSkipped ??= preview;
      _log('ignored pre-admin frame (${frame.length} bytes, starts $preview)');
    }
  }

  static bool _isAdminStep1(Uint8List frame) {
    final Map<Object?, Object?> message;
    try {
      message = Cbor.decodeMap(frame, allowTrailing: true);
    } on FormatException {
      return false;
    }
    final nonce = message[11];
    return message[0] == 6 && nonce is Uint8List && nonce.length == 12;
  }

  static String _framePreview(Uint8List frame) {
    if (frame.isEmpty) return '<empty>';
    final end = min(frame.length, 16);
    final suffix = frame.length > end ? '…' : '';
    return '${hexEncode(Uint8List.sublistView(frame, 0, end))}$suffix';
  }

  Future<Uint8List> _receive(
    LockTransport link,
    LockChannel channel,
    Duration timeout,
    String what,
  ) async {
    try {
      return await link.receive(channel, timeout);
    } on LockTimeout catch (e) {
      throw LockTimeout(
        e.detail == null
            ? 'waiting for $what'
            : 'waiting for $what: ${e.detail}',
      );
    }
  }

  Future<R> _cryptoStep<R>(Future<R> Function() step, String what) async {
    try {
      return await step();
    } on CryptoFailure catch (e) {
      throw ProtocolError('$what: ${e.message}');
    }
  }

  Uint8List _pairingPassword(Uint8List step4) {
    final Map<Object?, Object?> m;
    try {
      m = Cbor.decodeMap(step4, allowTrailing: true);
    } on FormatException catch (e) {
      throw ProtocolError('pairing step 4: ${e.message}');
    }
    final pw = m[17];
    if (pw is! Uint8List || pw.isEmpty) {
      throw const ProtocolError('no password in pairing step 4');
    }
    return pw;
  }

  static void _checkResult(int command, Map<Object?, Object?> response) {
    final code = response[11];
    if (code is! int) {
      throw ProtocolError('response to command $command has no result code');
    }
    if (code != 0) throw LockRejected(command, code);
  }

  static void _checkUid(Uint8List uid) {
    if (uid.length < 4 || uid.length > 10) {
      throw ArgumentError.value(uid.length, 'uid', 'must be 4–10 bytes');
    }
  }

  Future<void> _closeQuietly(Object? session, LockTransport? link) async {
    try {
      if (session is PairingCrypto) await session.close();
      if (session is AdminCrypto) await session.close();
    } catch (_) {}
    try {
      await link?.close();
    } catch (_) {}
  }

  int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  void _log(String line) => log?.call(line);
}

class _AdminSession {
  _AdminSession(this._client, this._link, this._crypto, this._password)
    : _op = _client._random.nextInt(0x80000000);

  final LockClient _client;
  final LockTransport _link;
  final AdminCrypto _crypto;
  final Uint8List _password;
  int _op;

  /// Sends `{0: command, 11: password, ...fields, 100: op}` and waits for
  /// the response. Unsolicited events (type ≥ 100) are skipped. When
  /// [expect] is set any other response type is a [ProtocolError];
  /// otherwise a mismatch is only logged, matching observed wire
  /// those response types.
  Future<Map<Object?, Object?>> command(
    int command,
    Map<int, Object?> fields, {
    int? expect,
  }) async {
    final message = <int, Object?>{
      ...fields,
      0: command,
      11: _password,
      100: _op,
    };
    _op = (_op + 1) & 0x7fffffff;
    await _link.send(LockChannel.admin, await _encrypt(Cbor.encode(message)));
    // Past this point every frame chunk was written with response,
    // so the lock holds the whole command. A disconnect while
    // waiting for the reply is reported distinctly: the command may
    // already have been acted on.
    final clock = Stopwatch()..start();
    while (true) {
      final left = LockClient.commandTimeout - clock.elapsed;
      if (left <= Duration.zero) {
        throw LockTimeout('no response to command $command');
      }
      final Map<Object?, Object?> r;
      try {
        r = await receiveMessage(left);
      } on LockTimeout {
        throw LockTimeout('no response to command $command');
      } on ConnectionFailed catch (e) {
        throw ResponseLost(
          command,
          e.detail ?? 'disconnected after command $command was sent',
        );
      }
      final type = r[0];
      if (type is int && type >= 100) {
        _client._log('skipped event $type while waiting for command $command');
        continue;
      }
      if (type != (expect ?? command + 1)) {
        if (expect != null) {
          throw ProtocolError(
            'unexpected response type $type to command $command',
          );
        }
        _client._log(
          'response type $type to command $command (expected ${command + 1})',
        );
      }
      return r;
    }
  }

  /// Next message from the lock, decrypted and decoded. Decryption or CBOR
  /// failures become [ProtocolError] (the receive nonce still advances).
  Future<Map<Object?, Object?>> receiveMessage(Duration timeout) async {
    final raw = await _link.receive(LockChannel.admin, timeout);
    final Uint8List plain;
    try {
      plain = await _crypto.decrypt(raw);
    } on CryptoFailure catch (e) {
      throw ProtocolError('decrypt: ${e.message}');
    }
    try {
      return Cbor.decodeMap(plain);
    } on FormatException catch (e) {
      throw ProtocolError('bad CBOR from lock: ${e.message}');
    }
  }

  Future<Uint8List> _encrypt(Uint8List plaintext) async {
    try {
      return await _crypto.encrypt(plaintext);
    } on CryptoFailure catch (e) {
      throw ProtocolError('encrypt: ${e.message}');
    }
  }
}
