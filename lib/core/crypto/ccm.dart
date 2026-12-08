import 'dart:typed_data';

import 'package:pointycastle/api.dart' show KeyParameter;
import 'package:pointycastle/block/aes.dart';

import 'engine.dart';

/// AES-CCM (RFC 3610 / NIST SP 800-38C), written out by hand so the nonce
/// length (7–13 bytes), tag length and optional AAD are all explicit.
///
/// The BLE door-lock protocol uses a 12-byte nonce, an 8-byte tag and no AAD.
class AesCcm {
  AesCcm(Uint8List key, {this.tagLength = 8}) : _aes = AESEngine() {
    if (key.length != 16 && key.length != 24 && key.length != 32) {
      throw ArgumentError.value(
        key.length,
        'key',
        'AES key must be 16, 24 or 32 bytes',
      );
    }
    if (tagLength < 4 || tagLength > 16 || tagLength.isOdd) {
      throw ArgumentError.value(
        tagLength,
        'tagLength',
        'must be one of 4, 6, …, 16',
      );
    }
    _aes.init(true, KeyParameter(key));
  }

  final AESEngine _aes;
  final int tagLength;

  /// Returns `ciphertext || tag`.
  Uint8List encrypt(Uint8List nonce, Uint8List plaintext, {Uint8List? aad}) {
    final q = _lengthFieldSize(nonce, plaintext.length);
    final tag = _mac(nonce, q, plaintext, aad);
    final out = Uint8List(plaintext.length + tagLength);
    _ctr(nonce, q, plaintext, out);
    final s0 = _block(_counter(nonce, q, 0));
    for (var i = 0; i < tagLength; i++) {
      out[plaintext.length + i] = tag[i] ^ s0[i];
    }
    return out;
  }

  /// Verifies and decrypts `ciphertext || tag`. Throws [CryptoFailure] on a
  /// bad tag or when the input is shorter than the tag.
  Uint8List decrypt(Uint8List nonce, Uint8List ciphertext, {Uint8List? aad}) {
    if (ciphertext.length < tagLength) {
      throw const CryptoFailure('ciphertext shorter than the CCM tag');
    }
    final n = ciphertext.length - tagLength;
    final q = _lengthFieldSize(nonce, n);
    final plaintext = Uint8List(n);
    _ctr(nonce, q, Uint8List.sublistView(ciphertext, 0, n), plaintext);
    final expected = _mac(nonce, q, plaintext, aad);
    final s0 = _block(_counter(nonce, q, 0));
    var diff = 0;
    for (var i = 0; i < tagLength; i++) {
      diff |= (expected[i] ^ s0[i]) ^ ciphertext[n + i];
    }
    if (diff != 0) {
      plaintext.fillRange(0, plaintext.length, 0);
      throw const CryptoFailure('CCM authentication failed');
    }
    return plaintext;
  }

  int _lengthFieldSize(Uint8List nonce, int messageLength) {
    if (nonce.length < 7 || nonce.length > 13) {
      throw ArgumentError.value(
        nonce.length,
        'nonce',
        'CCM nonce must be 7–13 bytes',
      );
    }
    final q = 15 - nonce.length;
    if (q < 8 && messageLength >= (1 << (8 * q))) {
      throw ArgumentError.value(
        messageLength,
        'message',
        'too long for this nonce size',
      );
    }
    return q;
  }

  Uint8List _block(Uint8List input) {
    final out = Uint8List(16);
    _aes.processBlock(input, 0, out, 0);
    return out;
  }

  Uint8List _counter(Uint8List nonce, int q, int i) {
    final a = Uint8List(16);
    a[0] = q - 1;
    a.setRange(1, 1 + nonce.length, nonce);
    for (var k = 0; k < q && k < 8; k++) {
      a[15 - k] = (i >> (8 * k)) & 0xff;
    }
    return a;
  }

  void _ctr(Uint8List nonce, int q, Uint8List input, Uint8List output) {
    for (var off = 0, i = 1; off < input.length; off += 16, i++) {
      final s = _block(_counter(nonce, q, i));
      final end = off + 16 < input.length ? off + 16 : input.length;
      for (var k = off; k < end; k++) {
        output[k] = input[k] ^ s[k - off];
      }
    }
  }

  Uint8List _mac(Uint8List nonce, int q, Uint8List message, Uint8List? aad) {
    final hasAad = aad != null && aad.isNotEmpty;
    final b0 = Uint8List(16);
    b0[0] = (hasAad ? 0x40 : 0) | (((tagLength - 2) ~/ 2) << 3) | (q - 1);
    b0.setRange(1, 1 + nonce.length, nonce);
    for (var k = 0; k < q && k < 8; k++) {
      b0[15 - k] = (message.length >> (8 * k)) & 0xff;
    }
    var x = _block(b0);

    void absorb(Uint8List data) {
      for (var off = 0; off < data.length; off += 16) {
        final blk = Uint8List(16);
        final end = off + 16 < data.length ? off + 16 : data.length;
        blk.setRange(0, end - off, data, off);
        for (var k = 0; k < 16; k++) {
          blk[k] ^= x[k];
        }
        x = _block(blk);
      }
    }

    if (hasAad) {
      final a = aad;
      final header = BytesBuilder();
      if (a.length < 0xff00) {
        header.add([a.length >> 8, a.length & 0xff]);
      } else {
        header.add([0xff, 0xfe]);
        for (var s = 24; s >= 0; s -= 8) {
          header.addByte((a.length >> s) & 0xff);
        }
      }
      header.add(a);
      absorb(header.toBytes());
    }
    absorb(message);
    return Uint8List.sublistView(x, 0, tagLength);
  }
}
