import 'vault_store.dart';

/// Non-web placeholder so `vault.dart` can reference [WebVault]
/// unconditionally; it is only constructed when `kIsWeb` is true,
/// in which case the conditional import swaps in the real one.
class WebVault implements UnlockableVaultStore {
  WebVault();

  Never _unsupported() => throw UnsupportedError('web vault needs a browser');

  @override
  bool get isLocked => _unsupported();
  @override
  Future<VaultSetup> setup() async => _unsupported();
  @override
  Future<bool> passkeyAvailable() async => _unsupported();
  @override
  Future<void> initializeWithPassphrase(String passphrase) async =>
      _unsupported();
  @override
  Future<bool> unlockWithPassphrase(String passphrase) async => _unsupported();
  @override
  Future<bool> initializeWithPasskey() async => _unsupported();
  @override
  Future<bool> unlockWithPasskey() async => _unsupported();
  @override
  Future<void> reset() async => _unsupported();
  @override
  Future<String?> read(String key) async => _unsupported();
  @override
  Future<void> write(String key, String value) async => _unsupported();
  @override
  Future<void> delete(String key) async => _unsupported();
}
