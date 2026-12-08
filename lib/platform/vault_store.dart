/// Encrypted-at-rest string storage. Implementations must never
/// persist values in plaintext: Android seals with AES-256-GCM under
/// a non-exportable Keystore key, iOS uses Keychain items that stay
/// on the device, and web seals with AES-256-GCM under a key derived
/// from a passkey (WebAuthn PRF) or a user passphrase.
abstract interface class VaultStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// How a web vault was configured on first use.
enum VaultSetup { uninitialized, passphrase, passkey }

/// Thrown when an [UnlockableVaultStore] is used before unlocking.
class VaultLockedException implements Exception {
  const VaultLockedException([this.message = 'vault is locked']);
  final String message;

  @override
  String toString() => 'VaultLockedException: $message';
}

/// A [VaultStore] that starts locked and needs an explicit user
/// gesture to open (the web vault: passkey or passphrase). The app
/// shows an unlock screen before loading the repository.
abstract interface class UnlockableVaultStore implements VaultStore {
  bool get isLocked;
  Future<VaultSetup> setup();
  Future<bool> passkeyAvailable();
  Future<void> initializeWithPassphrase(String passphrase);
  Future<bool> unlockWithPassphrase(String passphrase);

  /// Returns false when passkeys/PRF are unavailable (e.g. inside
  /// embedded browsers such as Bluefy) or the ceremony fails; the
  /// passphrase path remains available.
  Future<bool> initializeWithPasskey();
  Future<bool> unlockWithPasskey();

  /// Permanently erases the vault metadata and every stored value,
  /// returning it to the uninitialized state. This is the recovery
  /// path when both the passphrase and any passkey are unavailable;
  /// erased lock keys cannot be recovered from this vault.
  Future<void> reset();
}
