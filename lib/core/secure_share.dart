import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/gcm.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/key_derivators/api.dart';
import 'package:pointycastle/key_derivators/scrypt.dart';

import 'hex.dart';
import 'share_token.dart';

/// Encrypted lock sharing (`OURLOCK2:`), replacing the plaintext
/// `OURLOCK1:` JSON export where anyone holding the string controls
/// the lock. Older version-2 prefixed tokens keep decoding (same body).
///
/// Format: `OURLOCK2:` + base64url( version(1) || salt(16) || nonce(12) ||
/// ciphertext+tag ). The key is scrypt(passphrase, salt, N=32768, r=8,
/// p=1, 32 bytes); encryption is AES-256-GCM with the header as AAD, so
/// tampering, a wrong passphrase, or a swapped header all fail closed.
/// The plaintext is the same JSON shape as [ShareToken] plus an expiry
/// (`exp`, unix seconds): expired tokens are rejected, so a leaked token
/// has a short useful life. The passphrase is meant to travel on a
/// different channel (spoken, or shown as a short transfer code) and the
/// receiver compares [fingerprint] with the sender before trusting keys.
abstract final class SecureShare {
  static const prefix = 'OURLOCK2:';
  static final _olderVersion2Prefix = RegExp(r'^[A-Za-z][A-Za-z0-9_-]*2:');
  static const _version = 1;
  static const _saltLength = 16;
  static const _nonceLength = 12;
  static const _keyLength = 32;
  static const _scryptN = 32768;
  static const _scryptR = 8;
  static const _scryptP = 1;

  /// Minimum passphrase length accepted by [encode] and [decode]. The UI
  /// aims higher; this floor only stops trivially weak secrets in code.
  static const minPassphraseLength = 8;

  static bool isSecureToken(String token) {
    final s = token.trim();
    return s.startsWith(prefix) || _olderVersion2Prefix.hasMatch(s);
  }

  /// Encrypts [lock] for transfer. [ttl] bounds how long the token stays
  /// importable (default 15 minutes, at most 24 hours).
  static String encode(
    SharedLock lock, {
    required String passphrase,
    Duration ttl = const Duration(minutes: 15),
    DateTime? now,
    Random? random,
  }) {
    _checkPassphrase(passphrase);
    if (lock.adminKey.length != 16) {
      throw ArgumentError.value(lock.adminKey.length, 'adminKey');
    }
    if (lock.password.isEmpty) {
      throw ArgumentError.value(lock.password, 'password', 'empty');
    }
    if (ttl <= Duration.zero || ttl > const Duration(hours: 24)) {
      throw ArgumentError.value(ttl, 'ttl', 'must be within 24 hours');
    }
    final rng = random ?? Random.secure();
    final salt = _randomBytes(rng, _saltLength);
    final nonce = _randomBytes(rng, _nonceLength);
    final exp =
        (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000 + ttl.inSeconds;
    final payload = jsonEncode({
      'v': 2,
      'address': ?lock.address?.toUpperCase(),
      'admin_key': hexEncode(lock.adminKey),
      'password': hexEncode(lock.password),
      'name': ?lock.name,
      'ble_name': ?lock.bleName,
      'exp': exp,
    });
    final header = Uint8List.fromList([_version, ...salt, ...nonce]);
    final sealed = _gcm(
      key: _deriveKey(passphrase, salt),
      nonce: nonce,
      aad: header,
      input: utf8.encode(payload),
      encrypt: true,
    );
    return prefix + base64Url.encode([...header, ...sealed]);
  }

  /// Decrypts a token from [encode]. Throws [FormatException] on a wrong
  /// passphrase, tampering, malformed input, or an expired token — the
  /// caller cannot tell the first three apart, by design.
  static SharedLock decode(
    String token, {
    required String passphrase,
    DateTime? now,
  }) {
    _checkPassphrase(passphrase);
    final s = token.trim();
    final matchedLength = s.startsWith(prefix)
        ? prefix.length
        : _olderVersion2Prefix.firstMatch(s)?.end;
    if (matchedLength == null) {
      throw const FormatException('not an OURLOCK2 token');
    }
    final Uint8List blob;
    try {
      blob = base64Url.decode(
        base64.normalize(
          s.substring(matchedLength).replaceAll(RegExp(r'\s'), ''),
        ),
      );
    } on FormatException {
      throw const FormatException('token is not valid base64');
    }
    const headerLength = 1 + _saltLength + _nonceLength;
    if (blob.length <= headerLength + 16 || blob[0] != _version) {
      throw const FormatException('unsupported or truncated token');
    }
    final header = Uint8List.sublistView(blob, 0, headerLength);
    final salt = Uint8List.sublistView(blob, 1, 1 + _saltLength);
    final nonce = Uint8List.sublistView(blob, 1 + _saltLength, headerLength);
    final Uint8List plain;
    try {
      plain = _gcm(
        key: _deriveKey(passphrase, salt),
        nonce: nonce,
        aad: header,
        input: Uint8List.sublistView(blob, headerLength),
        encrypt: false,
      );
    } catch (_) {
      throw const FormatException('wrong passphrase or damaged token');
    }
    final Object? parsed;
    try {
      parsed = jsonDecode(utf8.decode(plain));
    } on FormatException {
      throw const FormatException('wrong passphrase or damaged token');
    }
    if (parsed is! Map<String, Object?>) {
      throw const FormatException('token payload is not an object');
    }
    final exp = parsed['exp'];
    final nowSeconds = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    if (exp is! int || exp < nowSeconds) {
      throw const FormatException('this transfer token has expired');
    }
    // Reuse the OURLOCK1 field validation (MAC, 16-byte key, password fix-up).
    return ShareToken.decode(jsonEncode({...parsed, 'v': 1, 'exp': null}));
  }

  /// Short human-comparable fingerprint of the keys, e.g. `9F3A-41C0-…`.
  /// Both phones show it after import; if they differ, the token was not
  /// the sender's. It is a truncated SHA-256 and cannot reconstruct keys.
  static String fingerprint(SharedLock lock) {
    final digest = SHA256Digest().process(
      Uint8List.fromList([...lock.adminKey, ...lock.password]),
    );
    final hex = hexEncode(digest.sublist(0, 8), upperCase: true);
    return [
      for (var i = 0; i < hex.length; i += 4) hex.substring(i, i + 4),
    ].join('-');
  }

  /// A speakable one-time transfer passphrase like `K7Q2-M9XD-4TPA-8R3N`
  /// (~66 bits: scrypt makes offline guessing slow, and [encode] expiry
  /// bounds the window). Show it on the sending phone only.
  static String generatePassphrase({Random? random}) {
    const alphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
    final rng = random ?? Random.secure();
    String group() => [
      for (var i = 0; i < 4; i++) alphabet[rng.nextInt(alphabet.length)],
    ].join();
    return [group(), group(), group(), group()].join('-');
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

  static Uint8List _deriveKey(String passphrase, Uint8List salt) {
    final derivator = Scrypt()
      ..init(
        ScryptParameters(
          _scryptN,
          _scryptR,
          _scryptP,
          _keyLength,
          Uint8List.fromList(salt),
        ),
      );
    return derivator.process(Uint8List.fromList(utf8.encode(passphrase)));
  }

  static Uint8List _gcm({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required List<int> input,
    required bool encrypt,
  }) {
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        encrypt,
        AEADParameters(
          KeyParameter(key),
          128,
          Uint8List.fromList(nonce),
          Uint8List.fromList(aad),
        ),
      );
    return cipher.process(Uint8List.fromList(input));
  }

  static Uint8List _randomBytes(Random rng, int n) =>
      Uint8List.fromList([for (var i = 0; i < n; i++) rng.nextInt(256)]);
}
