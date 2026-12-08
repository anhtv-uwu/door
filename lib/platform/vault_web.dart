import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'vault_store.dart';
import 'web_vault_crypto.dart';

// Bindings for the storage/passkey helpers in web/ourlock_web.js.

@JS('ourlockStorageGet')
external JSString? _storageGet(JSString key);

@JS('ourlockStorageSet')
external bool _storageSet(JSString key, JSString value);

@JS('ourlockStorageRemove')
external void _storageRemove(JSString key);

@JS('ourlockStorageRemoveByPrefix')
external int _storageRemoveByPrefix(JSString prefix);

@JS('ourlockPasskeyAvailable')
external JSPromise<JSBoolean> _passkeyAvailable();

@JS('ourlockPasskeyCreate')
external JSPromise<JSObject> _passkeyCreate(JSString saltB64);

@JS('ourlockPasskeyGet')
external JSPromise<JSObject> _passkeyGet(
  JSString? credentialIdB64,
  JSString saltB64,
);

/// Browser vault: AES-256-GCM ciphertext in `localStorage`, opened
/// by a passkey (WebAuthn PRF, biometric-backed where available) or
/// a passphrase (scrypt). Browsers have no OS keystore, so nothing
/// decrypts until the user unlocks; clearing site data destroys the
/// vault, which is why the UI pushes OURLOCK2 backups.
class WebVault implements UnlockableVaultStore {
  WebVault({Random? random}) : _random = random ?? Random.secure();

  static const _metaKey = 'ourlock.web.vault.meta.v1';
  static const _dataPrefix = 'ourlock.web.vault.data.v1.';
  static const _verifierName = '__verifier__';
  static const _verifierText = 'OURLOCK_WEB_VAULT_V1';
  static const minPassphraseLength = 8;

  final Random _random;
  Uint8List? _key;

  @override
  bool get isLocked => _key == null;

  Map<String, Object?>? get _meta {
    final raw = _storageGet(_metaKey.toJS)?.toDart;
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } on FormatException {
      return null;
    }
  }

  @override
  Future<VaultSetup> setup() async {
    final mode = _meta?['mode'];
    return switch (mode) {
      'passkey' => VaultSetup.passkey,
      'passphrase' => VaultSetup.passphrase,
      _ => VaultSetup.uninitialized,
    };
  }

  @override
  Future<bool> passkeyAvailable() async {
    try {
      return (await _passkeyAvailable().toDart).toDart;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> initializeWithPassphrase(String passphrase) async {
    _checkPassphrase(passphrase);
    if (await setup() != VaultSetup.uninitialized) {
      throw StateError('web vault is already initialized');
    }
    final salt = _randomBytes(16);
    final key = deriveWebVaultPassphraseKey(passphrase, salt);
    _writeMeta({
      'v': 1,
      'mode': 'passphrase',
      'salt': base64Url.encode(salt),
      'verifier': sealWebVaultValue(
        key: key,
        name: _verifierName,
        value: _verifierText,
        random: _random,
      ),
    });
    _key = key;
  }

  @override
  Future<bool> unlockWithPassphrase(String passphrase) async {
    final meta = _meta;
    final saltB64 = meta?['salt'] as String?;
    if (meta == null || meta['mode'] != 'passphrase' || saltB64 == null) {
      return false;
    }
    final key = deriveWebVaultPassphraseKey(passphrase, _decodeB64(saltB64));
    return _tryOpen(key, meta);
  }

  @override
  Future<bool> initializeWithPasskey() async {
    if (await setup() != VaultSetup.uninitialized) return false;
    final salt = _randomBytes(32);
    final result = await _passkeyResult(
      _passkeyCreate(base64Url.encode(salt).toJS),
    );
    final secret = result['secret'] as String?;
    final credentialId = result['credentialId'] as String?;
    if (result['ok'] != true || secret == null) return false;
    final key = deriveWebVaultPasskeyKey(_decodeB64(secret));
    _writeMeta({
      'v': 1,
      'mode': 'passkey',
      'salt': base64Url.encode(salt),
      'credentialId': credentialId,
      'verifier': sealWebVaultValue(
        key: key,
        name: _verifierName,
        value: _verifierText,
        random: _random,
      ),
    });
    _key = key;
    return true;
  }

  @override
  Future<bool> unlockWithPasskey() async {
    final meta = _meta;
    final saltB64 = meta?['salt'] as String?;
    if (meta == null || meta['mode'] != 'passkey' || saltB64 == null) {
      return false;
    }
    final credentialId = meta['credentialId'] as String?;
    final result = await _passkeyResult(
      _passkeyGet(credentialId?.toJS, saltB64.toJS),
    );
    final secret = result['secret'] as String?;
    if (result['ok'] != true || secret == null) return false;
    return _tryOpen(deriveWebVaultPasskeyKey(_decodeB64(secret)), meta);
  }

  @override
  Future<void> reset() async {
    _key = null;
    _storageRemove(_metaKey.toJS);
    _storageRemoveByPrefix(_dataPrefix.toJS);
  }

  @override
  Future<String?> read(String key) async {
    final k = _requireKey();
    final sealed = _storageGet(_dataKey(key).toJS)?.toDart;
    if (sealed == null) return null;
    return openWebVaultValue(key: k, name: key, sealed: sealed);
  }

  @override
  Future<void> write(String key, String value) async {
    final k = _requireKey();
    final ok = _storageSet(
      _dataKey(key).toJS,
      sealWebVaultValue(key: k, name: key, value: value, random: _random).toJS,
    );
    if (!ok) throw StateError('browser storage rejected the write');
  }

  @override
  Future<void> delete(String key) async {
    _requireKey();
    _storageRemove(_dataKey(key).toJS);
  }

  String _dataKey(String key) => '$_dataPrefix$key';

  Uint8List _requireKey() => _key ?? (throw const VaultLockedException());

  bool _tryOpen(Uint8List key, Map<String, Object?> meta) {
    final verifier = meta['verifier'] as String?;
    if (verifier == null) return false;
    try {
      final opened = openWebVaultValue(
        key: key,
        name: _verifierName,
        sealed: verifier,
      );
      if (opened != _verifierText) return false;
    } on FormatException {
      return false;
    }
    _key = key;
    return true;
  }

  void _writeMeta(Map<String, Object?> meta) {
    if (!_storageSet(_metaKey.toJS, jsonEncode(meta).toJS)) {
      throw StateError('browser storage rejected the write');
    }
  }

  static Future<Map<Object?, Object?>> _passkeyResult(
    JSPromise<JSObject> promise,
  ) async {
    try {
      final map = ((await promise.toDart).dartify() as Map?) ?? const {};
      return map.cast<Object?, Object?>();
    } catch (_) {
      return const {};
    }
  }

  static void _checkPassphrase(String passphrase) {
    if (passphrase.length < minPassphraseLength) {
      throw ArgumentError.value(
        '<hidden>',
        'passphrase',
        'must be at least $minPassphraseLength characters',
      );
    }
  }

  Uint8List _randomBytes(int n) =>
      Uint8List.fromList([for (var i = 0; i < n; i++) _random.nextInt(256)]);

  static Uint8List _decodeB64(String s) =>
      base64Url.decode(base64Url.normalize(s));
}
