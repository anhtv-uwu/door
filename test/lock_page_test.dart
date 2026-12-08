import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/errors.dart';
import 'package:ourlock/core/protocol/lock_client.dart';
import 'package:ourlock/data/lock_repository.dart';
import 'package:ourlock/data/lock_service.dart';
import 'package:ourlock/platform/ble.dart';
import 'package:ourlock/platform/system.dart';
import 'package:ourlock/platform/vault.dart';
import 'package:ourlock/ui/app_state.dart';
import 'package:ourlock/ui/lock_page.dart';
import 'package:ourlock/ui/theme.dart';

/// Unlock actuates the (fake) lock, after which the lock "sleeps":
/// the immediate status refresh cannot connect. That is exactly the
/// Bluefy report "the door opened, then the app showed a disconnect
/// error".
class _SleepyLockService extends LockService {
  _SleepyLockService() : super(BleService());

  bool unlocked = false;
  bool asleep = false;
  int unlockCalls = 0;

  @override
  Future<void> unlock(LockRecord lock, {PhaseCallback? onPhase}) async {
    unlockCalls++;
    unlocked = true;
    asleep = true;
  }

  @override
  Future<LockStatus> status(
    LockRecord lock, {
    PhaseCallback? onPhase,
  }) async {
    if (asleep) throw const ConnectionFailed('disconnected');
    return LockStatus(unlocked: unlocked, doorState: 0);
  }
}

LockRecord _record() => LockRecord(
  id: LockRecord.idFor(address: 'AA:BB:CC:DD:EE:FF'),
  deviceId: 'AA:BB:CC:DD:EE:FF',
  address: 'AA:BB:CC:DD:EE:FF',
  bleName: 'DL4AB12CD',
  label: 'Front door',
  keys: LockKeys(
    adminKey: Uint8List.fromList(List.filled(16, 7)),
    password: Uint8List.fromList([1, 2, 3, 4]),
  ),
  addedAt: DateTime(2026),
);

void main() {
  testWidgets(
    'a failed status refresh after a successful unlock shows no error',
    (tester) async {
      final repository = LockRepository(MemoryVault());
      await repository.load();
      final record = _record();
      await repository.upsert(record);
      final locks = _SleepyLockService();
      final app = AppState(
        repository: repository,
        ble: BleService(),
        system: SystemService(),
        locks: locks,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: LockPage(app: app, lockId: record.id),
        ),
      );
      // Initial status check completes (the hero animation never
      // settles, so pump fixed steps instead of pumpAndSettle).
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Locked'), findsOneWidget);

      await tester.tap(find.text('Unlock'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));

      expect(locks.unlockCalls, 1);
      // No error sheet: the action itself succeeded.
      expect(find.text('Got it'), findsNothing);
      expect(find.text('Could not connect'), findsNothing);
      // The hero reflects the actuated state, not the stale one.
      expect(find.text('Unlocked'), findsOneWidget);
      expect(
        find.text('Done. The lock is asleep, so status was not refreshed.'),
        findsOneWidget,
      );
    },
  );
}
