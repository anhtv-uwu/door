import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/ecc/api.dart';
import 'package:pointycastle/ecc/curves/secp256r1.dart';

import '../cbor.dart';
import 'ccm.dart';
import 'engine.dart';

/// Portable implementation of the BLE door-lock session crypto for
/// Android, iOS and web. It is written directly from the observed
/// wire protocol and exercised against protocol vectors and an
/// in-memory lock in the test suite.
///
/// Wire conventions (little-endian key encoding):
///  * public keys are `x || y`, each coordinate 32 bytes little-endian;
///  * private keys are 32 bytes little-endian;
///  * the ECDH secret is the shared x-coordinate, little-endian, and the
///    16-byte admin key is its first 16 bytes;
///  * messages are AES-128-CCM, 12-byte nonce, 8-byte tag, no AAD; nonces
///    are incremented big-endian after every use, *including failed
///    decryptions*, so both sides stay in step.
///
/// Strict validation choices (all fail-closed):
///  1. The lock's public key must be a valid P-256 point; unvalidated
///     points are never fed into ECDH (invalid-curve attack surface).
///  2. Pairing step 3 `params` must be a CBOR map using only keys 13, 14,
///     16, 17 (byte strings), 15 (int32) and 18 (bool). Mistyped values
///     are rejected instead of being silently remapped or ignored.
///  3. Mistyped handshake fields are rejected (e.g. `{0: true}` as step 4
///     or admin step 3) rather than interpreted as success.
///  4. Ciphertexts of 8 bytes or less fail cleanly (consuming the nonce).
///  5. [PairingCrypto.adminKey] throws before step 3 rather than
///     returning placeholder zero bytes.
class DartCryptoEngine implements CryptoEngine {
  DartCryptoEngine({Random? random}) : _random = random ?? Random.secure();

  final Random _random;

  @override
  String get id => 'portable';

  @override
  Future<PairingCrypto> startPairing() async =>
      DartPairingCrypto.generate(_random);

  @override
  Future<AdminCrypto> startAdmin(Uint8List adminKey) async =>
      DartAdminCrypto.withNonce(adminKey, _randomBytes(_random, nonceLength));
}

const nonceLength = 12;
const _tagLength = 8;

/// Pairing (factory-reset lock → admin key + password).
class DartPairingCrypto implements PairingCrypto {
  DartPairingCrypto._(this._privateKey, this._publicKeyLe, this._rxNonce);

  /// Fresh key pair and receive nonce from [random].
  factory DartPairingCrypto.generate(Random random) {
    // Draw 32 key bytes, then the 12-byte nonce.
    final d = _fromLe(p256GeneratePrivateKeyLe(random));
    return DartPairingCrypto._(
      d,
      _publicKeyFor(d),
      _randomBytes(random, nonceLength),
    );
  }

  /// Test hook: fixed private key (32 bytes little-endian, in `[1, n-1]`)
  /// and receive nonce, matching the inputs consumed at session setup.
  factory DartPairingCrypto.withKeys({
    required Uint8List privateKeyLe,
    required Uint8List rxNonce,
  }) {
    if (rxNonce.length != nonceLength) {
      throw ArgumentError.value(rxNonce.length, 'rxNonce');
    }
    final d = _scalar(privateKeyLe);
    return DartPairingCrypto._(
      d,
      _publicKeyFor(d),
      Uint8List.fromList(rxNonce),
    );
  }

  BigInt? _privateKey;
  final Uint8List _publicKeyLe;
  final Uint8List _rxNonce;
  Uint8List? _txNonce;
  Uint8List? _adminKey;
  bool _closed = false;

  /// Our public key as sent in step 1 (`x || y`, little-endian).
  Uint8List get publicKeyLe => Uint8List.fromList(_publicKeyLe);

  @override
  Future<Uint8List> step1({bool mtuExchangeSupported = false}) async {
    _checkOpen();
    return Cbor.encode({
      0: 1,
      11: _publicKeyLe,
      if (mtuExchangeSupported) 12: true,
    });
  }

  @override
  Future<Uint8List> step3(Uint8List step2, {Uint8List? params}) async {
    _checkOpen();
    final m = _decodeHandshake(step2, 'pairing step 2');
    _expectOp(m, 2, 'pairing step 2');
    final lockPub = _bytes(m, 11, 64, 'pairing step 2 public key');
    final lockNonce = _bytes(m, 12, nonceLength, 'pairing step 2 nonce');
    final mtu = m[13];
    if (mtu != null && (mtu is! int || mtu < 0)) {
      throw const CryptoFailure(
        'pairing step 2 MTU is not an unsigned integer',
      );
    }
    final extras = params == null
        ? const <int, Object>{}
        : _step3Params(params);

    final secret = _sharedSecretLe(_privateKey!, lockPub);
    final key = Uint8List.sublistView(secret, 0, 16);
    final plaintext = Cbor.encode({0: 3, 11: _rxNonce, ...extras});
    final tx = Uint8List.fromList(lockNonce);
    final out = AesCcm(key, tagLength: _tagLength).encrypt(tx, plaintext);
    incrementNonce(tx);
    _adminKey = Uint8List.fromList(key);
    _txNonce = tx;
    secret.fillRange(0, secret.length, 0);
    return out;
  }

  @override
  Future<Uint8List> step4(Uint8List encryptedStep4) async {
    _checkOpen();
    final key = _requireKey();
    final plaintext = _decryptAndAdvance(key, _rxNonce, encryptedStep4);
    final m = _decodeHandshake(plaintext, 'pairing step 4');
    _expectOp(m, 4, 'pairing step 4');
    if (m[11] != true) {
      throw const CryptoFailure('lock did not confirm pairing step 4');
    }
    return plaintext;
  }

  @override
  Future<Uint8List> adminKey() async {
    _checkOpen();
    return Uint8List.fromList(_requireKey());
  }

  @override
  Future<Uint8List> commit(int unixTime) async {
    _checkOpen();
    if (unixTime < 0 || unixTime > 0xffffffff) {
      throw ArgumentError.value(unixTime, 'unixTime');
    }
    final key = _requireKey();
    final tx = _txNonce!;
    final out = AesCcm(
      key,
      tagLength: _tagLength,
    ).encrypt(tx, Cbor.encode({0: 5, 11: unixTime}));
    incrementNonce(tx);
    return out;
  }

  @override
  Future<void> close() async {
    _closed = true;
    _privateKey = null;
    _adminKey?.fillRange(0, 16, 0);
    _adminKey = null;
  }

  void _checkOpen() {
    if (_closed) throw const CryptoFailure('pairing session closed');
  }

  Uint8List _requireKey() =>
      _adminKey ??
      (throw const CryptoFailure(
        'admin key not derived yet (run step 3 first)',
      ));

  /// Vendor field layout for step 3 params; see class doc, difference 2.
  static Map<int, Object> _step3Params(Uint8List params) {
    final Map<Object?, Object?> m;
    try {
      m = Cbor.decodeMap(params);
    } on FormatException catch (e) {
      throw CryptoFailure(
        'pairing step 3 params are not a CBOR map: ${e.message}',
      );
    }
    final out = <int, Object>{};
    for (final MapEntry(:key, :value) in m.entries) {
      switch ((key, value)) {
        case (13 || 14 || 16 || 17, Uint8List v):
          if (v.isNotEmpty) {
            out[key as int] = v; // empty byte strings are omitted
          }
        case (15, int v):
          if (v < -0x80000000 || v > 0x7fffffff) {
            throw CryptoFailure(
              'pairing step 3 param 15 out of int32 range: $v',
            );
          }
          out[15] = v;
        case (18, bool v):
          if (v) out[18] = true; // false is omitted
        default:
          throw CryptoFailure(
            'unsupported pairing step 3 param $key: ${value.runtimeType}',
          );
      }
    }
    return out;
  }
}

/// Admin session (pre-shared admin key from pairing).
class DartAdminCrypto implements AdminCrypto {
  /// [appNonce] is the app-side 12-byte nonce; injectable so tests can
  /// run deterministic admin sessions.
  DartAdminCrypto.withNonce(Uint8List adminKey, Uint8List appNonce)
    : _key = Uint8List.fromList(adminKey),
      _appNonce = Uint8List.fromList(appNonce),
      _rxNonce = Uint8List.fromList(appNonce) {
    if (adminKey.length != 16) {
      throw const CryptoFailure('admin key must be 16 bytes');
    }
    if (appNonce.length != nonceLength) {
      throw ArgumentError.value(appNonce.length, 'appNonce');
    }
  }

  final Uint8List _key;
  final Uint8List _appNonce;
  final Uint8List _rxNonce;
  Uint8List? _txNonce;
  bool _closed = false;

  @override
  Future<Uint8List> step2(
    Uint8List step1, {
    bool mtuExchangeSupported = true,
  }) async {
    _checkOpen();
    final m = _decodeHandshake(step1, 'admin step 1');
    _expectOp(m, 6, 'admin step 1');
    final tx = Uint8List.fromList(
      _bytes(m, 11, nonceLength, 'admin step 1 nonce'),
    );
    final plaintext = Cbor.encode({
      0: 7,
      11: _appNonce,
      if (mtuExchangeSupported) 12: true,
    });
    final out = AesCcm(_key, tagLength: _tagLength).encrypt(tx, plaintext);
    incrementNonce(tx);
    _txNonce = tx;
    return out;
  }

  @override
  Future<int> step3(Uint8List step3) async {
    _checkOpen();
    final plaintext = _decryptAndAdvance(_key, _rxNonce, step3);
    final m = _decodeHandshake(plaintext, 'admin step 3');
    _expectOp(m, 8, 'admin step 3');
    if (m[11] != true) throw const CryptoFailure('lock rejected the admin key');
    final f12 = m[12];
    // Field 12 is interpreted as a signed 32-bit value. The protocol
    // uses -1 as its failure sentinel, so that value is a failure here too.
    final result = f12 is int ? f12.toSigned(32) : 0;
    if (result == -1) throw const CryptoFailure('admin step 3 returned -1');
    return result;
  }

  @override
  Future<Uint8List> encrypt(Uint8List plaintext) async {
    _checkOpen();
    final tx = _txNonce ?? (throw const CryptoFailure('admin step 2 not done'));
    final out = AesCcm(_key, tagLength: _tagLength).encrypt(tx, plaintext);
    incrementNonce(tx);
    return out;
  }

  @override
  Future<Uint8List> decrypt(Uint8List ciphertext) async {
    _checkOpen();
    return _decryptAndAdvance(_key, _rxNonce, ciphertext);
  }

  @override
  Future<void> close() async {
    _closed = true;
    _key.fillRange(0, _key.length, 0);
  }

  void _checkOpen() {
    if (_closed) throw const CryptoFailure('admin session closed');
  }
}

/// Big-endian increment with carry, in place.
void incrementNonce(Uint8List nonce) {
  for (var i = nonce.length - 1; i >= 0; i--) {
    nonce[i] = (nonce[i] + 1) & 0xff;
    if (nonce[i] != 0) return;
  }
}

/// Decrypts with [nonce] and advances it whether or not decryption worked.
/// Ciphertexts of 8 bytes or less (no payload) always fail cleanly.
Uint8List _decryptAndAdvance(
  Uint8List key,
  Uint8List nonce,
  Uint8List ciphertext,
) {
  try {
    if (ciphertext.length <= _tagLength) {
      throw const CryptoFailure('ciphertext has no payload');
    }
    return AesCcm(key, tagLength: _tagLength).decrypt(nonce, ciphertext);
  } finally {
    incrementNonce(nonce);
  }
}

/// Handshake messages may carry trailing bytes; anything that is not a
/// CBOR map fails.
Map<Object?, Object?> _decodeHandshake(Uint8List data, String what) {
  try {
    return Cbor.decodeMap(data, allowTrailing: true);
  } on FormatException catch (e) {
    throw CryptoFailure('$what is not valid CBOR: ${e.message}');
  }
}

/// A missing op code is accepted as the expected step for wire
/// compatibility, but a different op code is rejected.
void _expectOp(Map<Object?, Object?> m, int op, String what) {
  final v = m[0];
  if (v != null && v != op) {
    throw CryptoFailure('$what has op $v, expected $op');
  }
  if (m.containsKey(0) && v == null) throw CryptoFailure('$what has a null op');
}

Uint8List _bytes(Map<Object?, Object?> m, int key, int length, String what) {
  final v = m[key];
  if (v is! Uint8List || v.length != length) {
    throw CryptoFailure('$what must be $length bytes');
  }
  return v;
}

Uint8List _randomBytes(Random random, int n) {
  final b = Uint8List(n);
  for (var i = 0; i < n; i++) {
    b[i] = random.nextInt(256);
  }
  return b;
}

// ---------------------------------------------------------------- P-256

/// Random P-256 private key, 32 bytes little-endian, in `[1, n-1]`.
Uint8List p256GeneratePrivateKeyLe(Random random) {
  while (true) {
    final b = _randomBytes(random, 32);
    final d = _fromLe(b);
    if (d > BigInt.zero && d < _P256.n) return b;
  }
}

/// Public key `x || y` (little-endian) for [privateKeyLe].
Uint8List p256PublicKeyLe(Uint8List privateKeyLe) =>
    _publicKeyFor(_scalar(privateKeyLe));

/// ECDH with the protocol encoding: the shared x-coordinate, 32 bytes
/// little-endian. Throws [CryptoFailure] for an invalid peer key. Used by
/// the engine and by tests that play the lock's side.
Uint8List p256SharedSecretLe(
  Uint8List privateKeyLe,
  Uint8List peerPublicKeyLe,
) {
  if (peerPublicKeyLe.length != 64) {
    throw const CryptoFailure('public key must be 64 bytes');
  }
  return _sharedSecretLe(_scalar(privateKeyLe), peerPublicKeyLe);
}

BigInt _scalar(Uint8List privateKeyLe) {
  final d = _fromLe(privateKeyLe);
  if (privateKeyLe.length != 32 || d == BigInt.zero || d >= _P256.n) {
    throw ArgumentError.value(
      '<hidden>',
      'privateKeyLe',
      'not a 32-byte scalar in [1, n-1]',
    );
  }
  return d;
}

abstract final class _P256 {
  static final domain = ECCurve_secp256r1();
  static final p = BigInt.parse(
    'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
    radix: 16,
  );
  static final b = BigInt.parse(
    '5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b',
    radix: 16,
  );
  static final n = BigInt.parse(
    'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
    radix: 16,
  );
}

BigInt _fromLe(List<int> bytes) {
  var v = BigInt.zero;
  for (var i = bytes.length - 1; i >= 0; i--) {
    v = (v << 8) | BigInt.from(bytes[i]);
  }
  return v;
}

Uint8List _toLe32(BigInt v) {
  final out = Uint8List(32);
  var x = v;
  final mask = BigInt.from(0xff);
  for (var i = 0; i < 32; i++) {
    out[i] = (x & mask).toInt();
    x = x >> 8;
  }
  return out;
}

Uint8List _publicKeyFor(BigInt d) {
  final q = (_P256.domain.G * d)!;
  return Uint8List(64)
    ..setRange(0, 32, _toLe32(q.x!.toBigInteger()!))
    ..setRange(32, 64, _toLe32(q.y!.toBigInteger()!));
}

/// True when [publicKeyLe] (`x || y`, little-endian) is a point on P-256.
bool p256IsValidPublicKeyLe(Uint8List publicKeyLe) =>
    publicKeyLe.length == 64 &&
    _isOnP256(
      _fromLe(Uint8List.sublistView(publicKeyLe, 0, 32)),
      _fromLe(Uint8List.sublistView(publicKeyLe, 32)),
    );

/// True when `(x, y)` satisfies `y² = x³ − 3x + b (mod p)` with both
/// coordinates reduced. P-256 has cofactor 1, so every such point other
/// than infinity (which has no affine encoding) is in the prime-order group.
bool _isOnP256(BigInt x, BigInt y) {
  final p = _P256.p;
  if (x.isNegative || y.isNegative || x >= p || y >= p) return false;
  final lhs = (y * y) % p;
  final rhs = (x * x * x - BigInt.from(3) * x + _P256.b) % p;
  return lhs == rhs;
}

/// Shared x-coordinate, little-endian (32 bytes).
Uint8List _sharedSecretLe(BigInt privateKey, Uint8List lockPublicLe) {
  final x = _fromLe(Uint8List.sublistView(lockPublicLe, 0, 32));
  final y = _fromLe(Uint8List.sublistView(lockPublicLe, 32, 64));
  if (!_isOnP256(x, y)) {
    throw const CryptoFailure('lock public key is not a valid P-256 point');
  }
  final ECPoint peer = _P256.domain.curve.createPoint(x, y);
  final s = peer * privateKey;
  if (s == null || s.isInfinity) {
    throw const CryptoFailure('ECDH produced the point at infinity');
  }
  return _toLe32(s.x!.toBigInteger()!);
}
