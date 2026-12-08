import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/gcm.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/key_derivators/api.dart';
import 'package:pointycastle/key_derivators/scrypt.dart';

/// Pure-Dart sealing helpers for the web vault. Kept platform-free so
/// unit tests can exercise them on the VM; `vault_web.dart` supplies
/// the browser storage and passkey glue.
///
/// Sealed format: base64( nonce(12) || AES-256-GCM ciphertext+tag ),
/// with the vault entry name as associated data so values cannot be
/// swapped between keys.
const webVaultKeyLength = 32;
const _nonceLength = 12;

/// scrypt(N=32768, r=8, p=1) — same cost parameters as OURLOCK2.
Uint8List deriveWebVaultPassphraseKey(String passphrase, Uint8List salt) {
  final derivator = Scrypt()
    ..init(
      ScryptParameters(
        32768,
        8,
        1,
        webVaultKeyLength,
        Uint8List.fromList(salt),
      ),
    );
  return derivator.process(Uint8List.fromList(utf8.encode(passphrase)));
}

/// The WebAuthn PRF secret is already high-entropy; hash it once to
/// a fixed-size AES key so any PRF output length works.
Uint8List deriveWebVaultPasskeyKey(Uint8List prfSecret) =>
    SHA256Digest().process(Uint8List.fromList(prfSecret));

String sealWebVaultValue({
  required Uint8List key,
  required String name,
  required String value,
  Random? random,
}) {
  final rng = random ?? Random.secure();
  final nonce = Uint8List.fromList([
    for (var i = 0; i < _nonceLength; i++) rng.nextInt(256),
  ]);
  final cipher = GCMBlockCipher(AESEngine())
    ..init(
      true,
      AEADParameters(
        KeyParameter(key),
        128,
        nonce,
        Uint8List.fromList(utf8.encode(name)),
      ),
    );
  final sealed = cipher.process(Uint8List.fromList(utf8.encode(value)));
  return base64.encode([...nonce, ...sealed]);
}

/// Inverse of [sealWebVaultValue]. Throws [FormatException] on a
/// wrong key or tampered value.
String openWebVaultValue({
  required Uint8List key,
  required String name,
  required String sealed,
}) {
  final Uint8List blob;
  try {
    blob = base64.decode(sealed);
  } on FormatException {
    throw const FormatException('stored value is not valid base64');
  }
  if (blob.length <= _nonceLength + 16) {
    throw const FormatException('stored value is truncated');
  }
  final cipher = GCMBlockCipher(AESEngine())
    ..init(
      false,
      AEADParameters(
        KeyParameter(key),
        128,
        Uint8List.sublistView(blob, 0, _nonceLength),
        Uint8List.fromList(utf8.encode(name)),
      ),
    );
  try {
    return utf8.decode(
      cipher.process(Uint8List.sublistView(blob, _nonceLength)),
    );
  } catch (_) {
    throw const FormatException('wrong key or damaged value');
  }
}
