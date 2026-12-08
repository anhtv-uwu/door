import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/cbor.dart';
import 'package:ourlock/core/hex.dart';
import 'package:ourlock/core/share_token.dart';

final key = Uint8List.fromList(List.generate(16, (i) => i));
final pw = Uint8List.fromList(List.generate(16, (i) => 0x60 + i));

/// What older version-1 exporter produces.
String olderToken(Map<String, Object?> json) =>
    'OLDAPP1:${base64.encode(utf8.encode(jsonEncode(json)))}';

void main() {
  test('round trip with every field', () {
    final token = ShareToken.encode(
      SharedLock(
        address: 'aa:bb:cc:dd:ee:ff',
        bleName: 'DL4AB12CD',
        name: 'Cửa trước',
        adminKey: key,
        password: pw,
      ),
    );
    expect(token, startsWith('OURLOCK1:'));
    final s = ShareToken.decode(token);
    expect(s.address, 'AA:BB:CC:DD:EE:FF');
    expect(s.bleName, 'DL4AB12CD');
    expect(s.name, 'Cửa trước');
    expect(s.adminKey, key);
    expect(s.password, pw);
  });

  test('older version-1 tokens import', () {
    final s = ShareToken.decode(
      olderToken({
        'v': 1,
        'address': 'aa:bb:cc:dd:ee:01',
        'admin_key': hexEncode(key),
        'password': hexEncode(pw),
      }),
    );
    expect(s.address, 'AA:BB:CC:DD:EE:01');
    expect(s.name, isNull);
    expect(s.bleName, isNull);
    expect(s.adminKey, key);
    expect(s.password, pw);
  });

  test('address is optional (iPhone-made tokens carry the BLE name)', () {
    final token = ShareToken.encode(
      SharedLock(bleName: 'DL4', adminKey: key, password: pw),
    );
    final json =
        jsonDecode(
              utf8.decode(
                base64.decode(token.substring(ShareToken.prefix.length)),
              ),
            )
            as Map;
    expect(json.containsKey('address'), isFalse);
    final s = ShareToken.decode(token);
    expect(s.address, isNull);
    expect(s.bleName, 'DL4');
  });

  test(
    'raw JSON, whitespace, line breaks and URL-safe base64 are accepted',
    () {
      final json = jsonEncode({
        'address': 'AA:BB:CC:DD:EE:03',
        'admin_key': hexEncode(key),
        'password': hexEncode(pw),
      });
      expect(ShareToken.decode('  $json \n').address, 'AA:BB:CC:DD:EE:03');
      final b64 = base64Url.encode(utf8.encode(json)).replaceAll('=', '');
      final wrapped = 'OLDAPP1:${b64.substring(0, 20)}\n${b64.substring(20)}';
      expect(ShareToken.decode(wrapped).adminKey, key);
      // Separators inside hex are tolerated by the lenient decoder.
      final spaced = jsonEncode({
        'admin_key': hexEncode(
          key,
        ).replaceAllMapped(RegExp('..'), (m) => '${m[0]} '),
        'password': hexEncode(pw),
      });
      expect(ShareToken.decode(spaced).adminKey, key);
    },
  );

  test('bad tokens are rejected', () {
    final good = {
      'address': 'AA:BB:CC:DD:EE:04',
      'admin_key': hexEncode(key),
      'password': hexEncode(pw),
    };
    final bad = <String>[
      'OLDAPP1:%%%',
      'OLDAPP1:${base64.encode(utf8.encode('not json'))}',
      '[1,2]',
      '',
      olderToken({...good, 'admin_key': hexEncode(key.sublist(0, 15))}),
      olderToken({...good, 'admin_key': 'abc'}),
      olderToken({...good, 'password': ''}),
      olderToken({...good, 'address': 'AA:BB:CC:DD:EE'}),
      olderToken({...good, 'address': 12}),
      olderToken({...good, 'v': 2}),
      olderToken({'address': 'AA:BB:CC:DD:EE:04', 'password': hexEncode(pw)}),
      olderToken({'address': 'AA:BB:CC:DD:EE:04', 'admin_key': hexEncode(key)}),
    ];
    for (final t in bad) {
      expect(() => ShareToken.decode(t), throwsFormatException, reason: t);
    }
  });

  test('encode validates its input', () {
    expect(
      () =>
          ShareToken.encode(SharedLock(adminKey: Uint8List(15), password: pw)),
      throwsArgumentError,
    );
    expect(
      () =>
          ShareToken.encode(SharedLock(adminKey: key, password: Uint8List(0))),
      throwsArgumentError,
    );
    expect(
      () => ShareToken.encode(
        SharedLock(address: 'nope', adminKey: key, password: pw),
      ),
      throwsArgumentError,
    );
  });

  group('normalizePassword', () {
    // The early storage bug stored the whole 6-entry step 4 map as the password.
    final blob = Cbor.encode({
      0: 4,
      11: true,
      12: 1,
      13: Uint8List(2),
      14: 5,
      17: pw,
    });

    test('unwraps a stored step 4 map', () {
      expect(blob[0], 0xa6);
      expect(normalizePassword(blob), pw);
    });

    test('leaves real passwords alone, even ones starting with 0xA6', () {
      expect(normalizePassword(pw), pw);
      final lookalike = Uint8List.fromList([
        0xa6,
        ...List.generate(15, (i) => i + 1),
      ]);
      expect(normalizePassword(lookalike), lookalike);
      final noField17 = Cbor.encode({0: 4, 1: 1, 2: 2, 3: 3, 4: 4, 5: 5});
      expect(normalizePassword(noField17), noField17);
    });

    test('decode normalizes imported passwords', () {
      final s = ShareToken.decode(
        olderToken({'admin_key': hexEncode(key), 'password': hexEncode(blob)}),
      );
      expect(s.password, pw);
    });
  });
}
