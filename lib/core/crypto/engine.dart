import 'dart:typed_data';

/// Session crypto for the BLE door-lock BLE protocol.
///
/// The single implementation is `DartCryptoEngine` — portable pure
/// Dart (Android, iOS, web) with no native library to load.
///
/// All failures throw [CryptoFailure]. Nonce bookkeeping follows the
/// observed lock behaviour exactly, including that a *failed* decrypt
/// still consumes a nonce.
abstract class CryptoEngine {
  /// Short identifier shown in diagnostics.
  String get id;

  /// Starts a pairing session: generates a fresh P-256 key pair and the
  /// app's 12-byte receive nonce.
  Future<PairingCrypto> startPairing();

  /// Starts an admin session with the 16-byte admin key from pairing.
  /// Generates the app's 12-byte nonce.
  Future<AdminCrypto> startAdmin(Uint8List adminKey);
}

abstract class PairingCrypto {
  /// Plaintext CBOR `{0:1, 11:pub}` (+ `12:true` when [mtuExchangeSupported]).
  Future<Uint8List> step1({bool mtuExchangeSupported = false});

  /// Consumes the lock's plaintext step 2 and returns encrypted step 3.
  /// [params] is an optional CBOR map merged into step 3.
  Future<Uint8List> step3(Uint8List step2, {Uint8List? params});

  /// Decrypts + validates step 4 (`{0:4, 11:true, ...}`) and returns the
  /// plaintext CBOR. The receive nonce advances even when this throws.
  Future<Uint8List> step4(Uint8List encryptedStep4);

  /// 16-byte admin key derived in [step3].
  Future<Uint8List> adminKey();

  /// Encrypted commit `{0:5, 11:unixTime}`.
  Future<Uint8List> commit(int unixTime);

  Future<void> close();
}

abstract class AdminCrypto {
  /// Consumes the lock's plaintext step 1 (`{0:6, 11:lockNonce}`) and
  /// returns encrypted step 2.
  Future<Uint8List> step2(Uint8List step1, {bool mtuExchangeSupported = true});

  /// Verifies the lock's step 3. Returns field 12 (or 0) on success and
  /// throws [CryptoFailure] when the lock did not accept our key.
  Future<int> step3(Uint8List step3);

  Future<Uint8List> encrypt(Uint8List plaintext);

  /// Throws [CryptoFailure] on a bad tag; the nonce is consumed regardless.
  Future<Uint8List> decrypt(Uint8List ciphertext);

  Future<void> close();
}

class CryptoFailure implements Exception {
  const CryptoFailure(this.message);
  final String message;
  @override
  String toString() => 'CryptoFailure: $message';
}
