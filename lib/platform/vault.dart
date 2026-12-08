import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

import 'vault_store.dart';
import 'vault_web_stub.dart'
    if (dart.library.js_interop) 'vault_web.dart'
    as web_vault;

export 'vault_store.dart';

/// The vault for this platform: OS keystore bridges on mobile,
/// passkey/passphrase-sealed browser storage on web.
VaultStore createVaultStore() => kIsWeb ? web_vault.WebVault() : ChannelVault();

/// [VaultStore] over the `ourlock/vault` bridges (Android Keystore /
/// iOS Keychain).
class ChannelVault implements VaultStore {
  ChannelVault() : _channel = const MethodChannel('ourlock/vault');

  final MethodChannel _channel;

  @override
  Future<String?> read(String key) =>
      _channel.invokeMethod<String>('read', {'key': key});

  @override
  Future<void> write(String key, String value) =>
      _channel.invokeMethod<void>('write', {'key': key, 'value': value});

  @override
  Future<void> delete(String key) =>
      _channel.invokeMethod<void>('delete', {'key': key});
}

/// Volatile [VaultStore] for tests and design previews. Never used by
/// the shipped app entry point.
class MemoryVault implements VaultStore {
  final _values = <String, String>{};

  @override
  Future<String?> read(String key) async => _values[key];
  @override
  Future<void> write(String key, String value) async => _values[key] = value;
  @override
  Future<void> delete(String key) async => _values.remove(key);
}
