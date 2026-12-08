import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/platform/vault.dart';
import 'package:ourlock/ui/theme.dart';
import 'package:ourlock/ui/vault_unlock_page.dart';

class _FakeUnlockableVault implements UnlockableVaultStore {
  VaultSetup setupValue = VaultSetup.passphrase;
  bool unlocked = false;
  bool resetCalled = false;
  final values = <String, String>{'locks.v1': 'sealed'};

  @override
  bool get isLocked => !unlocked;

  @override
  Future<VaultSetup> setup() async => setupValue;

  @override
  Future<bool> passkeyAvailable() async => false;

  @override
  Future<void> initializeWithPassphrase(String passphrase) async {
    setupValue = VaultSetup.passphrase;
    unlocked = true;
  }

  @override
  Future<bool> unlockWithPassphrase(String passphrase) async {
    unlocked = passphrase == 'correct passphrase';
    return unlocked;
  }

  @override
  Future<bool> initializeWithPasskey() async => false;

  @override
  Future<bool> unlockWithPasskey() async => false;

  @override
  Future<void> reset() async {
    resetCalled = true;
    values.clear();
    setupValue = VaultSetup.uninitialized;
    unlocked = false;
  }

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  testWidgets('forgot passphrase flow erases the vault after typing RESET', (
    tester,
  ) async {
    final vault = _FakeUnlockableVault();
    var unlockedCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: VaultUnlockPage(
          vault: vault,
          onUnlocked: () async => unlockedCalls++,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Forgot passphrase? Reset vault'), findsOneWidget);
    await tester.tap(find.text('Forgot passphrase? Reset vault'));
    await tester.pumpAndSettle();

    expect(find.text('Erase this web vault?'), findsOneWidget);
    final eraseButton = find.widgetWithText(FilledButton, 'Erase everything');
    expect(tester.widget<FilledButton>(eraseButton).onPressed, isNull);

    await tester.enterText(find.byType(TextField).last, 'RESET');
    await tester.pump();
    expect(tester.widget<FilledButton>(eraseButton).onPressed, isNotNull);

    await tester.tap(eraseButton);
    await tester.pumpAndSettle();

    expect(vault.resetCalled, isTrue);
    expect(vault.values, isEmpty);
    expect(unlockedCalls, 0);
    expect(find.text('Create vault'), findsOneWidget);
    expect(
      find.text('Vault erased. Create a new vault to continue.'),
      findsOneWidget,
    );
  });
}
