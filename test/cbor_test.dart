import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/cbor.dart';
import 'package:ourlock/core/hex.dart';

String enc(Object? v) => hexEncode(Cbor.encode(v));
Object? dec(String hex, {bool allowTrailing = false}) =>
    Cbor.decode(hexDecode(hex), allowTrailing: allowTrailing);
Uint8List b(List<int> v) => Uint8List.fromList(v);

void main() {
  group('Cbor.encode', () {
    test('integers use the shortest head', () {
      expect(enc(0), '00');
      expect(enc(23), '17');
      expect(enc(24), '1818');
      expect(enc(255), '18ff');
      expect(enc(256), '190100');
      expect(enc(65535), '19ffff');
      expect(enc(65536), '1a00010000');
      expect(enc(1700000000), '1a6553f100');
      expect(enc(0xffffffff), '1affffffff');
      expect(enc(0x100000000), '1b0000000100000000');
      expect(enc(0x7fffffffffffffff), '1b7fffffffffffffff');
      expect(enc(-1), '20');
      expect(enc(-24), '37');
      expect(enc(-25), '3818');
      expect(enc(-2147483648), '3a7fffffff');
    });

    test('bytes, text, bool, null and arrays', () {
      expect(enc(Uint8List(0)), '40');
      expect(enc(b([1, 2, 3])), '43010203');
      expect(enc(Uint8List(64)).substring(0, 4), '5840');
      expect(enc(Uint8List(300)).substring(0, 6), '59012c');
      expect(enc(''), '60');
      expect(enc('pw'), '627077');
      expect(enc('ồ'), '63e1bb93');
      expect(enc(true), 'f5');
      expect(enc(false), 'f4');
      expect(enc(null), 'f6');
      expect(
        enc([
          1,
          b([2]),
          'x',
        ]),
        '8301410261 78'.replaceAll(' ', ''),
      );
      expect(enc(<Object?>[]), '80');
    });

    test('maps sort integer keys numerically and skip null values', () {
      expect(enc({100: 1, 11: true, 0: 21, 12: null}), 'a300150bf5186401');
      expect(enc(<int, Object?>{}), 'a0');
      expect(enc({13: null}), 'a0');
    });

    test('matches the captured pairing step 3 reference encoding', () {
      // Reference bytes for a step 3 map with every param field set.
      final nonce = b(List.generate(12, (i) => i + 1));
      final m = {
        18: true,
        0: 3,
        11: nonce,
        13: b('1234'.codeUnits),
        14: b('ab'.codeUnits),
        15: 7,
        16: b('cd'.codeUnits),
        17: b('ef'.codeUnits),
      };
      expect(
        enc(m),
        'a800030b4c0102030405060708090a0b0c0d44313233340e4261620f07104263641142656612f5',
      );
    });

    test('add-card-by-UID payload layout', () {
      final cards = Cbor.encode([
        {
          0: 206,
          11: b([4, 0xa1, 0xb2, 0xc3]),
        },
      ]);
      expect(hexEncode(cards), '81a20018ce0b4404a1b2c3');
    });

    test('rejects unsupported types', () {
      expect(() => Cbor.encode(1.5), throwsArgumentError);
      expect(() => Cbor.encode(DateTime(2026)), throwsArgumentError);
    });
  });

  group('Cbor.decode', () {
    test('round-trips every supported type', () {
      final values = <Object?>[
        0,
        23,
        24,
        65536,
        0x100000000,
        -1,
        -2147483649,
        b([]),
        b([0, 255]),
        'text',
        true,
        false,
        null,
        [
          1,
          'a',
          b([9]),
          <Object?>[],
        ],
        {0: 4, 11: true, 17: b(List.filled(16, 7))},
      ];
      for (final v in values) {
        expect(Cbor.decode(Cbor.encode(v)), v, reason: 'value $v');
      }
    });

    test('map keys are ints and wire order is preserved', () {
      final m = dec('a311430102030004 0bf5'.replaceAll(' ', '')) as Map;
      expect(m.keys.toList(), [17, 0, 11]);
      expect(m[17], b([1, 2, 3]));
      expect(m[0], 4);
      expect(m[11], true);
    });

    test('accepts non-canonical integer heads', () {
      expect(dec('1804'), 4);
      expect(dec('190004'), 4);
      expect(dec('1a00000004'), 4);
      expect(dec('1b0000000000000004'), 4);
      expect(dec('a2180004190000f5'), {0: true}); // duplicate key 0: last wins
    });

    test('trailing bytes are rejected unless allowed', () {
      expect(() => dec('a200040bf500'), throwsFormatException);
      expect(dec('a200040bf500', allowTrailing: true), {0: 4, 11: true});
    });

    test('rejects truncated and unsupported input', () {
      for (final bad in [
        '', // empty
        '18', // missing argument
        '19ff', // short argument
        '43 0102'.replaceAll(' ', ''), // short byte string
        '82 01'.replaceAll(' ', ''), // short array
        'a1 00'.replaceAll(' ', ''), // map without value
        'f97c00', // half float
        'fb3ff8000000000000', // double
        'c240', // tag
        '5f', // indefinite byte string
        '9f', // indefinite array
        'f7', // undefined
        '1c', // reserved additional info
        '1b8000000000000000', // > int64
        '62c328', // invalid UTF-8
      ]) {
        expect(() => dec(bad), throwsFormatException, reason: bad);
      }
    });

    test('huge declared lengths fail without allocating', () {
      expect(() => dec('5bffffffffffffff00'), throwsFormatException);
      expect(() => dec('9b7fffffffffffffff'), throwsFormatException);
      expect(() => dec('bb7fffffffffffffff'), throwsFormatException);
      expect(() => dec('5a7fffffff00'), throwsFormatException);
    });

    test('deep nesting is rejected', () {
      final deep = Uint8List.fromList([...List.filled(100, 0x81), 0x00]);
      expect(() => Cbor.decode(deep), throwsFormatException);
      final ok = Uint8List.fromList([...List.filled(20, 0x81), 0x00]);
      expect(Cbor.decode(ok), isA<List<Object?>>());
    });

    test('decodeMap rejects non-maps', () {
      expect(() => Cbor.decodeMap(hexDecode('80')), throwsFormatException);
      expect(Cbor.decodeMap(hexDecode('a0')), isEmpty);
    });
  });

  group('hex', () {
    test('encode and strict decode', () {
      expect(hexEncode([0, 1, 0xab, 0xff]), '0001abff');
      expect(hexEncode([0xab], upperCase: true), 'AB');
      expect(hexDecode('0001AbfF'), [0, 1, 0xab, 0xff]);
      expect(hexDecode(''), isEmpty);
      expect(() => hexDecode('abc'), throwsFormatException);
      expect(() => hexDecode('zz'), throwsFormatException);
      expect(() => hexDecode('0x00'), throwsFormatException);
    });

    test('lenient decode drops separators', () {
      expect(hexDecodeLenient('04:a1-b2 c3'), [4, 0xa1, 0xb2, 0xc3]);
      expect(() => hexDecodeLenient('abc'), throwsFormatException);
    });

    test('parseCardUid accepts protocol UID sizes (4–10 bytes)', () {
      expect(parseCardUid('04 A1 B2 C3'), [4, 0xa1, 0xb2, 0xc3]);
      expect(parseCardUid('04:a1:b2:c3:d4:e5:f6'), hasLength(7));
      expect(parseCardUid('00112233445566778899'), hasLength(10));
      expect(parseCardUid('001122'), isNull); // 3 bytes
      expect(parseCardUid('0011223344556677889900'), isNull); // 11 bytes
      expect(parseCardUid('0011223'), isNull); // odd
      expect(parseCardUid('uid: '), isNull);
    });
  });
}
