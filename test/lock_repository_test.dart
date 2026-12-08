import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/share_token.dart';
import 'package:ourlock/data/lock_repository.dart';
import 'package:ourlock/platform/vault.dart';

SharedLock _addressOnlyToken() => SharedLock(
  address: 'aa:bb:cc:dd:ee:01',
  adminKey: Uint8List.fromList(List.filled(16, 3)),
  password: Uint8List.fromList([4, 3, 2, 1]),
);

void main() {
  test(
    'address-only imported lock can be linked to an opaque web device',
    () async {
      final repo = LockRepository(MemoryVault());
      await repo.load();

      final imported = await repo.importShared(_addressOnlyToken());
      expect(imported.address, 'AA:BB:CC:DD:EE:01');
      expect(imported.bleName, isNull);
      expect(imported.deviceId, 'aa:bb:cc:dd:ee:01');

      // Web Bluetooth and iOS never expose the lock MAC, so an exact
      // match is impossible until the user picks the physical lock.
      expect(
        repo.match(deviceId: 'opaque-web-device-id', bleName: 'DL4AB12CD'),
        isNull,
      );
      expect(
        repo
            .linkCandidates(
              deviceId: 'opaque-web-device-id',
              bleName: 'DL4AB12CD',
            )
            .map((lock) => lock.id),
        [imported.id],
      );

      final linked = await repo.linkDiscoveredLock(
        lockId: imported.id,
        deviceId: 'opaque-web-device-id',
        bleName: 'DL4AB12CD',
      );

      expect(linked.id, imported.id);
      expect(linked.address, imported.address);
      expect(linked.deviceId, 'opaque-web-device-id');
      expect(linked.bleName, 'DL4AB12CD');
      expect(linked.keys.adminKey, imported.keys.adminKey);
      expect(repo.match(deviceId: 'opaque-web-device-id')?.id, imported.id);
      expect(repo.match(bleName: 'DL4AB12CD')?.id, imported.id);
      expect(
        repo.linkCandidates(
          deviceId: 'opaque-web-device-id',
          bleName: 'DL4AB12CD',
        ),
        isEmpty,
      );
    },
  );

  test('locks that already know a BLE name are not link candidates', () async {
    final repo = LockRepository(MemoryVault());
    await repo.load();
    final named = await repo.importShared(
      SharedLock(
        address: 'AA:BB:CC:DD:EE:02',
        bleName: 'DL-OTHER',
        adminKey: Uint8List.fromList(List.filled(16, 9)),
        password: Uint8List.fromList([8, 7, 6, 5]),
      ),
    );

    expect(
      repo.linkCandidates(deviceId: 'another-opaque-id', bleName: 'DL-NEW'),
      isEmpty,
    );
    expect(repo.byId(named.id)?.bleName, 'DL-OTHER');
  });

  group('manual credentials', () {
    test('parses grouped hex admin key and password', () {
      final keys = parseManualCredentials(
        adminKeyHex: '00 11:22-33 44 55 66 77 88 99 AA BB CC DD EE FF',
        passwordHex: 'DE AD BE EF',
      );

      expect(keys.adminKey, [
        0x00,
        0x11,
        0x22,
        0x33,
        0x44,
        0x55,
        0x66,
        0x77,
        0x88,
        0x99,
        0xaa,
        0xbb,
        0xcc,
        0xdd,
        0xee,
        0xff,
      ]);
      expect(keys.password, [0xde, 0xad, 0xbe, 0xef]);
    });

    test('rejects each invalid manual credential field', () {
      const validKey = '00112233445566778899aabbccddeeff';
      const validPassword = '01020304';

      expect(
        () => parseManualCredentials(
          adminKeyHex: 'abc',
          passwordHex: validPassword,
        ),
        throwsFormatException,
      );
      expect(
        () => parseManualCredentials(
          adminKeyHex: '00112233445566778899aabbccddee',
          passwordHex: validPassword,
        ),
        throwsFormatException,
      );
      expect(
        () => parseManualCredentials(adminKeyHex: validKey, passwordHex: 'abc'),
        throwsFormatException,
      );
      expect(
        () => parseManualCredentials(adminKeyHex: validKey, passwordHex: '   '),
        throwsFormatException,
      );
    });

    test('saves manually entered keys for the selected device', () async {
      final repo = LockRepository(MemoryVault());
      await repo.load();
      final keys = parseManualCredentials(
        adminKeyHex: '10' * 16,
        passwordHex: '20212223',
      );

      final saved = await repo.saveManualCredentials(
        keys: keys,
        deviceId: 'opaque-web-device-id',
        bleName: 'DL4AB12CD',
        label: 'Front door',
      );

      expect(saved.deviceId, 'opaque-web-device-id');
      expect(saved.bleName, 'DL4AB12CD');
      expect(saved.keys.adminKey, List.filled(16, 0x10));
      expect(saved.keys.password, [0x20, 0x21, 0x22, 0x23]);
      expect(repo.match(deviceId: 'opaque-web-device-id')?.id, saved.id);
    });

    test('manual save replaces keys without losing record data', () async {
      final repo = LockRepository(MemoryVault());
      await repo.load();
      final imported = await repo.importShared(_addressOnlyToken());
      await repo.upsert(imported.copyWith(cards: const ['04a1b2c3']));

      final replacement = parseManualCredentials(
        adminKeyHex: 'ff' * 16,
        passwordHex: '010203',
      );
      final saved = await repo.saveManualCredentials(
        keys: replacement,
        lockId: imported.id,
        deviceId: 'ios-uuid',
        bleName: 'DL4AB12CD',
      );

      expect(saved.id, imported.id);
      expect(saved.address, imported.address);
      expect(saved.deviceId, 'ios-uuid');
      expect(saved.bleName, 'DL4AB12CD');
      expect(saved.cards, ['04a1b2c3']);
      expect(saved.keys.adminKey, List.filled(16, 0xff));
      expect(saved.keys.password, [1, 2, 3]);
    });
  });

  test(
    'exact device id match wins over another lock with same BLE name',
    () async {
      final repo = LockRepository(MemoryVault());
      await repo.load();

      final first = await repo.importShared(
        SharedLock(
          address: 'AA:BB:CC:DD:EE:01',
          bleName: 'DL-SHARED',
          adminKey: Uint8List.fromList(List.filled(16, 1)),
          password: Uint8List.fromList([1, 2, 3, 4]),
        ),
      );
      final second = await repo.importShared(
        SharedLock(
          address: 'AA:BB:CC:DD:EE:02',
          bleName: 'DL-OTHER',
          adminKey: Uint8List.fromList(List.filled(16, 2)),
          password: Uint8List.fromList([5, 6, 7, 8]),
        ),
      );
      await repo.upsert(second.copyWith(deviceId: 'opaque-web-device-id'));

      expect(first.id, isNot(second.id));
      expect(
        repo.match(deviceId: 'opaque-web-device-id', bleName: 'DL-SHARED')?.id,
        second.id,
      );
    },
  );

  test('import conflict detects a different key for the same lock', () async {
    final repo = LockRepository(MemoryVault());
    await repo.load();
    final imported = await repo.importShared(_addressOnlyToken());

    final same = SharedLock(
      address: imported.address,
      adminKey: imported.keys.adminKey,
      password: imported.keys.password,
    );
    final different = SharedLock(
      address: imported.address,
      adminKey: Uint8List.fromList(List.filled(16, 0x44)),
      password: Uint8List.fromList([9, 9, 9, 9]),
    );
    final unrelated = SharedLock(
      address: 'AA:BB:CC:DD:EE:99',
      adminKey: Uint8List.fromList(List.filled(16, 0x44)),
      password: Uint8List.fromList([9, 9, 9, 9]),
    );

    expect(repo.conflictingImport(same), isNull);
    expect(repo.conflictingImport(different)?.id, imported.id);
    expect(repo.conflictingImport(unrelated), isNull);
  });

  test('raw activity log pages are archived once per exact bytes', () async {
    final repo = LockRepository(MemoryVault());
    await repo.load();
    final first = Uint8List.fromList([1, 2, 3]);
    final second = Uint8List.fromList([4, 5, 6]);
    final stamp = DateTime(2026, 1, 2, 3, 4, 5);

    await repo.appendRawLogPages(
      'lock-1',
      [first, first, Uint8List(0), second],
      source: 'pasted',
      downloadedAt: stamp,
    );
    final pages = await repo.appendRawLogPages(
      'lock-1',
      [first],
      source: 'lock',
      downloadedAt: stamp,
    );

    expect(pages, hasLength(2));
    expect(pages.map((p) => p.data), [first, second]);
    expect(pages.first.source, 'pasted');
    expect(pages.first.downloadedAt, stamp);
    expect(await repo.loadRawLogPages('lock-1'), hasLength(2));

    await repo.clearRawLogPages('lock-1');
    expect(await repo.loadRawLogPages('lock-1'), isEmpty);
  });

  test('downloaded log pages keep their entry id range', () async {
    final repo = LockRepository(MemoryVault());
    await repo.load();
    final page = Uint8List.fromList([7, 8, 9]);

    final stored = await repo.appendDownloadedLogPages('lock-2', [
      (data: page, removeIdStart: 101, removeIdEnd: 119),
    ]);

    expect(stored.single.removeIdStart, 101);
    expect(stored.single.removeIdEnd, 119);
    final reloaded = await repo.loadRawLogPages('lock-2');
    expect(reloaded.single.removeIdStart, 101);
    expect(reloaded.single.removeIdEnd, 119);

    // Re-downloading identical bytes without a range keeps the
    // range learned earlier instead of dropping it.
    final again = await repo.appendRawLogPages('lock-2', [page]);
    expect(again.single.removeIdStart, 101);
  });
}
