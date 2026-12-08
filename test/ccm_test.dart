import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/crypto/ccm.dart';
import 'package:ourlock/core/crypto/engine.dart';
import 'package:ourlock/core/hex.dart';

Uint8List h(String s) => hexDecode(s.replaceAll(' ', ''));

void main() {
  test('RFC 3610 packet vector #1 (13-byte nonce, 8-byte tag, AAD)', () {
    final ccm = AesCcm(h('C0C1C2C3C4C5C6C7C8C9CACBCCCDCECF'));
    final nonce = h('00000003020100A0A1A2A3A4A5');
    final aad = h('0001020304050607');
    final pt = h('08090A0B0C0D0E0F101112131415161718191A1B1C1D1E');
    final ct = ccm.encrypt(nonce, pt, aad: aad);
    expect(
      hexEncode(ct, upperCase: true),
      '588C979A61C663D2F066D0C2C0F989806D5F6B61DAC38417E8D12CFDF926E0',
    );
    expect(ccm.decrypt(nonce, ct, aad: aad), pt);
  });

  // 12-byte nonce, 8-byte tag, no AAD — the BLE door-lock parameters. The first
  // five are captured protocol vectors; all were checked against
  // OpenSSL's AES-CCM.
  const protocolVectors = [
    [
      '7d149b12c8a6beb1aeac61c815165c70',
      '4408ba998686dda5f189afd5',
      '4a',
      'd69c9967e83f53b8ee',
    ],
    [
      'b258549dca2fa0f83c3afa2924779b63',
      '0224a69c8fdb85a724a75328',
      'cf790a4425f36475cd1a2a96cb70e0e3b66ccdcab92c0576c4d83cfbd37fc83333d48e15c54c',
      'b19b4cb8327d733889648bc69f1103f577489896dedadc9da4f61f78f3f90548f0115f371a742f6a05116de02d49',
    ],
    [
      'ea8b262e1bc8de8033d89969773600f5',
      'd234034dd3f8d1b88f939bc7',
      '2f8614226b4b847c2f87599a9a0ff2b9350b4fe3bf25643359869229751e1027461b02a10b63b94770a4aa115559bbd1588624fa0b7823618ce8a73e814fcfae9ab8d1f93161a664878d4d',
      '7b1a3c21d9a6288a88730ea94e6792b58744a7872ee03de88046a217cb3f8914776c1acf1776819f79997af1a52be59fb8f35370ca3418302c92203867bbd59bcfe61308b15106489ca3573ca1ea4fcdf66b0c',
    ],
    [
      '1746c2c0c3432492b7ee57adcfde6f31',
      'b0729e8af9c496a9e8b11eb9',
      'fd1bae76cf3a5c84450555c34ce94485fe1dd5f7db2e065ebcfdbc95455132dc5363d0bd765e3f057503c55d816c029cd67e552dfc2fbe0c64e47138c9453d8a94def5c02d235e815417e31c89efbdc8578de1220fbd1ceebeead57612905ca1e77a05a636dc56c65f093a842376ae85',
      'd75ce490dee4624fab1f845c43b5bc24b97da7100d7269c84c8a2a598222270a749c3a7a30ae5402a1a27bded5879ca7a80720240da60ccea8bb87779a95a7b0078865104d8f2f1670eb057bfa9e61608080f7741efbe646efa6e9e014a15504ba0c65aeb4e00633c9145a9953d16cb2761c97727b71c697',
    ],
    [
      '9c003f3f424b2a42048b83b944b08d2c',
      '85e371386f72de2209f24e33',
      '65bdaef97c24e08025f02606b12ced79b01cda88b68e4cfba0d1931520735921838551aca559dd74a38ba370380aac47c4e2360609b712ba0278ee311867693400c9bf7c24e00b9bd368909a40e7a386850a24db376521581d6aa0ac0fe38b5a1d7fb33f0651ad671c42a9426d446eac157f5bf7cb290894e75d34c20554e9fc748c5a36f4bd9d937ef08d9f123c8ceb43eb31a48a',
      'a0f69b2ae4dfcbe860d1b95d5e77829079f2cbfb0fb2ef0441ca423dadcf0a69d8d34e29b90c5962ce87d2f9916e9b29e946e5f2be4b6b7ef5877c3640f9afd5053a3db8d095ae26d52e628f6d84bb8e384fd47609faf41344c2ad3bfce867f7a2ada8fb4a4778056ddf193f06e18bcd93b15940018427da47cacb9412187623323c43badcca9073fc0f9ccd8cec0d8343fe578f4cede112a0d5a4b470',
    ],
  ];

  test('lock parameter vectors (captured + OpenSSL)', () {
    for (final [k, n, p, c] in protocolVectors) {
      final ccm = AesCcm(h(k));
      expect(hexEncode(ccm.encrypt(h(n), h(p))), c);
      expect(hexEncode(ccm.decrypt(h(n), h(c))), p);
    }
  });

  test('block-boundary lengths match OpenSSL', () {
    final ccm = AesCcm(Uint8List.fromList(List.generate(16, (i) => 0x40 + i)));
    final nonce = Uint8List.fromList(List.generate(12, (i) => 0xa0 + i));
    const expected = {
      0: '1c65ac8e9a623d1d',
      1: 'af05aff245229db667',
      15: 'af26429cb91be62003761e86691cffc77a1cb16138cdd8',
      16: 'af26429cb91be62003761e86691cff3a9da896dacd9b4065',
      17: 'af26429cb91be62003761e86691cff3a068dedff2bf05f325d',
      33: 'af26429cb91be62003761e86691cff3a065a133e0edfe624dc050a7f657cd275c4ff6e4ef3908ec08e',
    };
    expected.forEach((len, ct) {
      final pt = Uint8List.fromList(
        List.generate(len, (i) => (i * 7 + 3) & 0xff),
      );
      expect(hexEncode(ccm.encrypt(nonce, pt)), ct, reason: 'length $len');
      expect(ccm.decrypt(nonce, h(ct)), pt);
    });
  });

  test('other nonce and tag sizes match OpenSSL', () {
    final t16 = AesCcm(Uint8List(16), tagLength: 16);
    final aad = Uint8List.fromList('aad-bytes'.codeUnits);
    final n13 = Uint8List.fromList(List.generate(13, (i) => i));
    // Expected bytes produced independently with OpenSSL (via Node crypto).
    final c = t16.encrypt(n13, Uint8List.fromList('lock!'.codeUnits), aad: aad);
    expect(hexEncode(c), '803bb4a360f2c1cc93d7e28c2618812da0840eecd9');
    expect(String.fromCharCodes(t16.decrypt(n13, c, aad: aad)), 'lock!');

    final n7 = AesCcm(Uint8List.fromList(List.filled(16, 1)), tagLength: 4);
    expect(
      hexEncode(
        n7.encrypt(
          Uint8List.fromList(List.generate(7, (i) => i)),
          Uint8List.fromList(List.filled(40, 0x78)),
        ),
      ),
      'db4e6ac0f361a4a3d37fee8452090bd467c5c6ed396bdbf3fd0d587f17197b8add7768bad84cf040aa9a555f',
    );
  });

  test('tampering, wrong nonce and wrong AAD are rejected', () {
    final r = Random(7);
    final ccm = AesCcm(
      Uint8List.fromList(List.generate(16, (_) => r.nextInt(256))),
    );
    final nonce = Uint8List.fromList(List.generate(12, (_) => r.nextInt(256)));
    final pt = Uint8List.fromList('hello lock'.codeUnits);
    final ct = ccm.encrypt(nonce, pt);
    for (var i = 0; i < ct.length; i++) {
      final bad = Uint8List.fromList(ct)..[i] ^= 0x01;
      expect(
        () => ccm.decrypt(nonce, bad),
        throwsA(isA<CryptoFailure>()),
        reason: 'bit flip at $i',
      );
    }
    final otherNonce = Uint8List.fromList(nonce)..[11] ^= 1;
    expect(() => ccm.decrypt(otherNonce, ct), throwsA(isA<CryptoFailure>()));
    expect(
      () => ccm.decrypt(nonce, Uint8List.sublistView(ct, 0, ct.length - 1)),
      throwsA(isA<CryptoFailure>()),
    );
    expect(
      () => ccm.decrypt(nonce, Uint8List(7)),
      throwsA(isA<CryptoFailure>()),
    );
    final withAad = ccm.encrypt(nonce, pt, aad: Uint8List.fromList([1]));
    expect(() => ccm.decrypt(nonce, withAad), throwsA(isA<CryptoFailure>()));
  });

  test('random round trips with the protocol parameters', () {
    final r = Random(42);
    for (var i = 0; i < 200; i++) {
      final ccm = AesCcm(
        Uint8List.fromList(List.generate(16, (_) => r.nextInt(256))),
      );
      final nonce = Uint8List.fromList(
        List.generate(12, (_) => r.nextInt(256)),
      );
      final pt = Uint8List.fromList(
        List.generate(r.nextInt(600), (_) => r.nextInt(256)),
      );
      final ct = ccm.encrypt(nonce, pt);
      expect(ct.length, pt.length + 8);
      expect(ccm.decrypt(nonce, ct), pt);
    }
  });

  test('parameter validation', () {
    expect(() => AesCcm(Uint8List(15)), throwsArgumentError);
    expect(() => AesCcm(Uint8List(16), tagLength: 5), throwsArgumentError);
    expect(() => AesCcm(Uint8List(16), tagLength: 18), throwsArgumentError);
    final ccm = AesCcm(Uint8List(16));
    expect(() => ccm.encrypt(Uint8List(6), Uint8List(1)), throwsArgumentError);
    expect(() => ccm.encrypt(Uint8List(14), Uint8List(1)), throwsArgumentError);
    // 13-byte nonce leaves a 2-byte length field: at most 65535 bytes.
    expect(
      () => ccm.encrypt(Uint8List(13), Uint8List(65536)),
      throwsArgumentError,
    );
  });
}
