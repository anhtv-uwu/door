import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'data/lock_repository.dart';
import 'data/lock_service.dart';
import 'platform/ble.dart';
import 'platform/system.dart';
import 'platform/vault.dart';
import 'ui/app_state.dart';
import 'ui/home_page.dart';
import 'ui/theme.dart';
import 'ui/vault_unlock_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final vault = createVaultStore();
  if (vault is UnlockableVaultStore) {
    // Web: the vault starts locked and needs a user gesture
    // (passkey ceremony or passphrase entry) before any key can be
    // read, so the unlock screen comes first.
    runApp(_VaultGateApp(vault: vault));
    return;
  }

  // The vault bridge seals keys with the OS key store. If a platform
  // has no bridge (design previews, tests), fall back to memory so the
  // UI still runs — shipped Android/iOS builds always have the bridge.
  final repository = LockRepository(vault);
  try {
    await repository.load();
  } on MissingPluginException {
    final fallback = LockRepository(MemoryVault());
    await fallback.load();
    runApp(OurLockApp(app: _appState(fallback)));
    return;
  }
  runApp(OurLockApp(app: _appState(repository)));
}

AppState _appState(LockRepository repository) {
  final ble = BleService();
  return AppState(
    repository: repository,
    ble: ble,
    system: SystemService(),
    locks: LockService(ble, log: (line) => debugPrint('ourlock: $line')),
  );
}

/// Web entry: unlock screen first, then the regular app once the
/// repository has been loaded from the opened vault.
class _VaultGateApp extends StatefulWidget {
  const _VaultGateApp({required this.vault});
  final UnlockableVaultStore vault;

  @override
  State<_VaultGateApp> createState() => _VaultGateAppState();
}

class _VaultGateAppState extends State<_VaultGateApp> {
  AppState? _app;
  String? _error;

  Future<void> _finishUnlock() async {
    final repository = LockRepository(widget.vault);
    await repository.load();
    if (mounted) setState(() => _app = _appState(repository));
  }

  @override
  Widget build(BuildContext context) {
    final app = _app;
    if (app != null) return OurLockApp(app: app);
    return MaterialApp(
      title: 'OurLock',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      home: _error != null
          ? Scaffold(body: Center(child: Text(_error!)))
          : VaultUnlockPage(
              vault: widget.vault,
              onUnlocked: () async {
                try {
                  await _finishUnlock();
                } catch (e) {
                  if (mounted) setState(() => _error = '$e');
                }
              },
            ),
    );
  }
}

class OurLockApp extends StatefulWidget {
  const OurLockApp({super.key, required this.app});
  final AppState app;

  @override
  State<OurLockApp> createState() => _OurLockAppState();
}

class _OurLockAppState extends State<OurLockApp> {
  @override
  void initState() {
    super.initState();
    widget.app.init();
  }

  @override
  void dispose() {
    widget.app.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'OurLock',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      home: HomePage(app: widget.app),
    );
  }
}
