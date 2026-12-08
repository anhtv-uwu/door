import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/protocol/lock_client.dart';
import 'package:ourlock/data/lock_repository.dart';
import 'package:ourlock/data/lock_service.dart';
import 'package:ourlock/main.dart';
import 'package:ourlock/platform/ble.dart';
import 'package:ourlock/platform/system.dart';
import 'package:ourlock/platform/vault.dart';
import 'package:ourlock/ui/app_state.dart';

Future<AppState> _appState(MemoryVault vault) async {
  final repository = LockRepository(vault);
  await repository.load();
  final ble = BleService();
  return AppState(
    repository: repository,
    ble: ble,
    system: SystemService(),
    locks: LockService(ble),
  );
}

LockRecord _record() => LockRecord(
  id: LockRecord.idFor(address: 'AA:BB:CC:DD:EE:FF'),
  deviceId: 'AA:BB:CC:DD:EE:FF',
  address: 'AA:BB:CC:DD:EE:FF',
  bleName: 'DL4TEST',
  label: 'Front door',
  keys: LockKeys(
    adminKey: Uint8List.fromList(List.filled(16, 7)),
    password: Uint8List.fromList([1, 2, 3, 4]),
  ),
  addedAt: DateTime(2026),
);

void main() {
  testWidgets('home shows scan hero and empty states', (tester) async {
    final app = await _appState(MemoryVault());
    await tester.pumpWidget(OurLockApp(app: app));
    await tester.pump();

    expect(find.text('OurLock'), findsWidgets);
    expect(find.text('Scan for locks'), findsOneWidget);
    expect(find.text('NEARBY LOCKS'), findsOneWidget);
    expect(find.text('Import a shared lock'), findsOneWidget);
  });

  testWidgets('saved lock appears under My locks', (tester) async {
    final vault = MemoryVault();
    final seedRepo = LockRepository(vault);
    await seedRepo.load();
    await seedRepo.upsert(_record());

    final app = await _appState(vault);
    await tester.pumpWidget(OurLockApp(app: app));
    await tester.pump();

    expect(find.text('MY LOCKS'), findsOneWidget);
    expect(find.text('Front door'), findsOneWidget);
    expect(find.text('Not nearby'), findsOneWidget);
  });

  test('repository round-trips through the vault', () async {
    final vault = MemoryVault();
    final repo = LockRepository(vault);
    await repo.load();
    await repo.upsert(_record());

    final reloaded = LockRepository(vault);
    await reloaded.load();
    final lock = reloaded.locks.single;
    expect(lock.label, 'Front door');
    expect(lock.keys.adminKey, List.filled(16, 7));
    expect(lock.toShared().address, 'AA:BB:CC:DD:EE:FF');
  });
}
