import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/cbor.dart';
import 'package:ourlock/core/crypto/dart_engine.dart';
import 'package:ourlock/core/errors.dart';
import 'package:ourlock/core/hex.dart';
import 'package:ourlock/core/protocol/lock_client.dart';

import 'support/fake_lock.dart';

final uidA = Uint8List.fromList([0x04, 0xa1, 0xb2, 0xc3, 0xd4, 0xe5, 0xf6]);
final uidB = Uint8List.fromList([0xde, 0xad, 0xbe, 0xef]);

LockClient clientFor(FakeLock lock, {List<String>? log}) => LockClient(
  crypto: DartCryptoEngine(random: Random(9)),
  openTransport: lock.open,
  log: log?.add,
  random: Random(5),
  commitSettle: Duration.zero,
);

Future<LockKeys> pairFresh(FakeLock lock) =>
    clientFor(lock).pair(onKeys: (_) async {});

Matcher throwsLock<T extends LockException>() => throwsA(isA<T>());

int nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

void main() {
  group('pairing', () {
    test(
      'pairs a reset lock, reports every stage and saves keys before disconnecting',
      () async {
        final lock = FakeLock();
        final stages = <PairStage>[];
        LockKeys? saved;
        bool? linkOpenWhileSaving;
        final keys = await clientFor(lock).pair(
          onStage: stages.add,
          onKeys: (k) async {
            saved = k;
            linkOpenWhileSaving = !lock.connections.single.closed;
          },
        );
        expect(stages, PairStage.values);
        expect(lock.paired, isTrue);
        expect(keys.adminKey, lock.adminKey);
        expect(keys.password, lock.password);
        expect(keys.adminKey, hasLength(16));
        expect(saved, same(keys));
        expect(linkOpenWhileSaving, isTrue);
        expect(lock.commitTime, closeTo(nowSeconds(), 5));
        expect(lock.connections.single.closed, isTrue);
      },
    );

    test('a lock that is not in pairing mode times out cleanly', () async {
      final lock = FakeLock()..timeScale = 0.01;
      await pairFresh(lock);
      var saved = false;
      await expectLater(
        clientFor(lock).pair(onKeys: (_) async => saved = true),
        throwsLock<LockTimeout>(),
      );
      expect(saved, isFalse);
      expect(lock.connections.every((c) => c.closed), isTrue);
    });

    test('errors thrown while saving keys propagate unchanged', () async {
      final lock = FakeLock();
      await expectLater(
        clientFor(
          lock,
        ).pair(onKeys: (_) async => throw StateError('disk full')),
        throwsStateError,
      );
      expect(lock.connections.single.closed, isTrue);
    });

    test('connection failures surface as ConnectionFailed', () async {
      final lock = FakeLock()..unreachable = true;
      await expectLater(pairFresh(lock), throwsLock<ConnectionFailed>());
    });
  });

  group('admin commands', () {
    late FakeLock lock;
    late LockKeys keys;
    late LockClient client;
    late List<String> log;

    setUp(() async {
      lock = FakeLock(seed: 7);
      keys = await pairFresh(lock);
      log = [];
      client = clientFor(lock, log: log);
    });

    tearDown(() {
      expect(
        lock.connections.every((c) => c.closed),
        isTrue,
        reason: 'every BLE session is closed',
      );
    });

    test('set master PIN', () async {
      final phases = <LinkPhase>[];
      await client.setMasterPin(keys, '654321', onPhase: phases.add);
      expect(lock.pin, '654321');
      expect(phases, LinkPhase.values);
      final cmd = lock.commands.single;
      expect(cmd[0], 49);
      expect(cmd[11], keys.password);
      expect(cmd[12], ascii.encode('654321'));
      expect(
        cmd[100],
        allOf(isA<int>(), greaterThanOrEqualTo(0), lessThan(1 << 31)),
      );
      await expectLater(client.setMasterPin(keys, '12a4'), throwsArgumentError);
      await expectLater(client.setMasterPin(keys, '123'), throwsArgumentError);
      await expectLater(
        client.setMasterPin(keys, '12345678901'),
        throwsArgumentError,
      );
      expect(lock.commands, hasLength(1));
    });

    test('unlock, lock and status', () async {
      await client.unlock(keys);
      expect(lock.unlocked, isTrue);
      expect(lock.commands.last[12], closeTo(nowSeconds(), 5));
      var s = await client.status(keys);
      expect(s.unlocked, isTrue);
      expect(s.doorState, 0);
      expect(s.doorOpen, isFalse);
      expect(s.raw[0], 32);

      await client.lock(keys);
      expect(lock.unlocked, isFalse);
      lock.doorState = 1;
      s = await client.status(keys);
      expect(s.unlocked, isFalse);
      expect(s.doorOpen, isTrue);
      expect([for (final c in lock.commands) c[0]], [21, 31, 51, 31]);
    });

    test('unsolicited events before a response are skipped', () async {
      lock.strayEventBeforeResponse = true;
      await client.unlock(keys);
      expect(lock.unlocked, isTrue);
      expect(log, contains(contains('skipped event 101')));
    });

    test('stray frames before admin step 1 are skipped', () async {
      lock.adminPreStep1Frames = [
        Uint8List.fromList([0xff, 0x00, 0x55]),
        Cbor.encode({
          0: 101,
          11: Uint8List.fromList([9, 9, 9, 9]),
        }),
      ];

      final status = await client.status(keys);

      expect(status.unlocked, isFalse);
      expect(log, contains(contains('ignored pre-admin frame')));
    });

    test(
      'admin handshake retries once when first connection has no valid step 1',
      () async {
        lock
          ..adminGarbageOnlyConnections = 1
          ..timeScale = 0.01;
        final before = lock.connections.length;

        final status = await client.status(keys);

        expect(status.unlocked, isFalse);
        expect(lock.connections.length, before + 2);
        expect(log, contains(contains('retrying admin handshake')));
      },
    );

    test('a non-zero result code becomes LockRejected', () async {
      lock.rejections[21] = 7;
      await expectLater(
        client.unlock(keys),
        throwsA(
          isA<LockRejected>()
              .having((e) => e.command, 'command', 21)
              .having((e) => e.code, 'code', 7),
        ),
      );
    });

    test('a wrong admin key fails authentication', () async {
      final wrong = LockKeys(adminKey: Uint8List(16), password: keys.password);
      await expectLater(
        client.unlock(wrong),
        throwsLock<AuthenticationFailed>(),
      );
      expect(lock.unlocked, isFalse);
      expect(lock.commands, isEmpty);
      // A malformed stored key fails before any Bluetooth traffic.
      final opened = lock.connections.length;
      final short = LockKeys(adminKey: Uint8List(15), password: keys.password);
      await expectLater(
        client.unlock(short),
        throwsLock<AuthenticationFailed>(),
      );
      expect(lock.connections, hasLength(opened));
    });

    test('a silent lock times out', () async {
      lock
        ..silent = true
        ..timeScale = 0.01;
      await expectLater(client.unlock(keys), throwsLock<LockTimeout>());
    });

    test('a stored step-4 password blob still works', () async {
      final blob = Cbor.encode({
        0: 4,
        11: true,
        12: 1,
        13: Uint8List(2),
        14: 3,
        17: keys.password,
      });
      expect(blob[0], 0xa6);
      await client.unlock(LockKeys(adminKey: keys.adminKey, password: blob));
      expect(lock.unlocked, isTrue);
      expect(lock.commands.single[11], keys.password);
    });

    test(
      'add a card by tap; a corrupt message mid-window is skipped',
      () async {
        lock
          ..taps = [uidA]
          ..garbageBeforeTaps = true;
        final events = await client
            .addCardsByTap(keys, window: const Duration(seconds: 2))
            .toList();
        expect(events, hasLength(2));
        expect((events[0] as CardModeReady).window, const Duration(seconds: 2));
        final detected = events[1] as CardDetected;
        expect(detected.uidHex, hexEncode(uidA));
        expect(detected.added, isTrue);
        expect(lock.cards, {hexEncode(uidA)});
        expect(lock.commands.single[12], 2);
        expect(lock.commands.single.containsKey(13), isFalse);
        expect(log, contains(contains('undecodable')));
      },
    );

    test('cancelling a card window closes the link early', () async {
      lock.taps = [uidA, uidB];
      final clock = Stopwatch()..start();
      final events = <CardEvent>[];
      final firstCard = Completer<void>();
      final sub = client
          .addCardsByTap(keys, window: const Duration(seconds: 30))
          .listen((e) {
            events.add(e);
            if (e is CardDetected && !firstCard.isCompleted) {
              firstCard.complete();
            }
          });
      await firstCard.future;
      await sub.cancel();
      expect(clock.elapsed, lessThan(const Duration(seconds: 5)));
      expect(lock.connections.last.closed, isTrue);
      expect(events.whereType<CardDetected>().map((e) => e.uidHex), [
        hexEncode(uidA),
      ]);
    });

    test('remove cards by tap', () async {
      lock
        ..cards.add(hexEncode(uidB))
        ..taps = [uidB];
      final events = await client
          .removeCardsByTap(keys, window: const Duration(seconds: 1))
          .toList();
      final detected = events.whereType<CardDetected>().single;
      expect(detected.uidHex, hexEncode(uidB));
      expect(detected.added, isFalse);
      expect(lock.cards, isEmpty);
      expect(lock.commands.single[0], 67);
    });

    test('a rejected card window is a stream error', () async {
      lock.rejections[65] = 5;
      await expectLater(
        client.addCardsByTap(keys, window: const Duration(seconds: 1)),
        emitsError(isA<LockRejected>()),
      );
      await expectLater(
        client.addCardsByTap(keys, window: Duration.zero),
        emitsError(isArgumentError),
      );
    });

    test('add a card by UID sends a CBOR-encoded keycard array', () async {
      await client.addCardByUid(keys, uidA, seconds: 30);
      final cmd = lock.commands.single;
      expect(cmd[0], 65);
      expect(cmd[12], 30);
      final f13 = cmd[13];
      expect(f13, isA<Uint8List>());
      expect(Cbor.decode(f13 as Uint8List), [
        {0: 206, 11: uidA},
      ]);
      expect(lock.cards, {hexEncode(uidA)});
      await expectLater(
        client.addCardByUid(keys, Uint8List(3)),
        throwsArgumentError,
      );
      await expectLater(
        client.addCardByUid(keys, Uint8List(11)),
        throwsArgumentError,
      );
    });

    test('remove a card by UID', () async {
      lock.cards.add(hexEncode(uidA));
      await client.removeCardByUid(keys, uidA);
      expect(lock.cards, isEmpty);
      expect(lock.commands.last[12], uidA);
      await expectLater(
        client.removeCardByUid(keys, uidB),
        throwsA(isA<LockRejected>().having((e) => e.code, 'code', 3)),
      );
    });

    test(
      'unlock succeeds when the lock drops the link after actuating',
      () async {
        lock.dropBeforeReplyFor.add(21);
        await client.unlock(keys);
        expect(lock.unlocked, isTrue);
      },
    );

    test('lock succeeds when the lock drops the link after actuating', () async {
      lock.unlocked = true;
      lock.dropBeforeReplyFor.add(51);
      await client.lock(keys);
      expect(lock.unlocked, isFalse);
    });

    test(
      'a link dropped after send is ResponseLost for commands that '
      'need the reply',
      () async {
        lock.dropBeforeReplyFor.add(31);
        await expectLater(
          client.status(keys),
          throwsA(
            isA<ResponseLost>().having((e) => e.command, 'command', 31),
          ),
        );
      },
    );

    test('read logs', () async {
      var page = await client.readLogs(keys);
      expect(page.data, lock.logs);
      expect(page.hasMore, isTrue);
      expect(lock.commands.last.containsKey(13), isFalse);
      lock.logsHaveMore = false;
      page = await client.readLogs(keys, since: 1700000000);
      expect(page.hasMore, isFalse);
      expect(lock.commands.last[13], 1700000000);
    });

    test('read all logs stays in one admin session', () async {
      final before = lock.connections.length;
      final commandsBefore = lock.commands
          .where((command) => command[0] == 41)
          .length;

      final pages = await client.readAllLogs(keys);

      expect(pages, hasLength(1));
      expect(pages.single.data, lock.logs);
      expect(lock.connections.length, before + 1);
      expect(
        lock.commands.where((command) => command[0] == 41).length,
        commandsBefore + 2,
        reason: 'second duplicate page ends pagination in the same session',
      );
    });

    test('read logs exposes the entry id range and integer has-more', () async {
      lock.logsRemoveIdStart = 101;
      lock.logsRemoveIdEnd = 119;
      lock.logsHasMoreAsInt = true;
      lock.logsHaveMore = true;
      var page = await client.readLogs(keys);
      expect(page.hasMore, isTrue);
      expect(page.removeIdStart, 101);
      expect(page.removeIdEnd, 119);

      lock.logsHaveMore = false;
      page = await client.readLogs(keys);
      expect(page.hasMore, isFalse);
    });

    test(
      'read all logs keeps pages downloaded before the link drops',
      () async {
        final first = Uint8List.fromList([9, 8, 7]);
        final second = Uint8List.fromList([6, 5, 4]);
        lock.logPageSequence = [first, second];
        lock.dropOnLogRequest = 2;

        final pages = await client.readAllLogs(keys);

        expect(pages, hasLength(1));
        expect(pages.single.data, first);
        expect(lock.connections.length, greaterThanOrEqualTo(1));
      },
    );

    test('read all logs downloads distinct pages until no more', () async {
      final first = Uint8List.fromList([9, 8, 7]);
      final second = Uint8List.fromList([6, 5, 4]);
      lock.logPageSequence = [first, second];
      final before = lock.connections.length;

      final pages = await client.readAllLogs(keys);

      expect(pages.map((p) => p.data), [first, second]);
      expect(lock.connections.length, before + 1);
    });

    test('firmware version', () async {
      expect(await client.firmwareVersion(keys), '01.0A.FF');
      expect(
        LockClient.formatFirmwareVersion(Uint8List.fromList([0, 0x1f])),
        '00.1F',
      );
    });

    test('unpair', () async {
      lock.cards.add('aa');
      await client.unpair(keys);
      expect(lock.wiped, isTrue);
      expect(lock.cards, isEmpty);
      expect(lock.commands.single[12], true);
    });
  });
}
