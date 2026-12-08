import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/secure_share.dart';
import 'package:ourlock/core/share_token.dart';

SharedLock _lock() => SharedLock(
  address: 'AA:BB:CC:DD:EE:FF',
  bleName: 'DL4TEST',
  name: 'Front door',
  adminKey: Uint8List.fromList(List.generate(16, (i) => i * 7 + 1)),
  password: Uint8List.fromList([9, 8, 7, 6, 5, 4, 3, 2]),
);

void main() {
  final rng = Random(42);

  test('round trip restores every field', () {
    final token = SecureShare.encode(
      _lock(),
      passphrase: 'correct horse battery',
      random: rng,
    );
    expect(token, startsWith('OURLOCK2:'));
    expect(SecureShare.isSecureToken(token), isTrue);
    final back = SecureShare.decode(token, passphrase: 'correct horse battery');
    expect(back.address, 'AA:BB:CC:DD:EE:FF');
    expect(back.bleName, 'DL4TEST');
    expect(back.name, 'Front door');
    expect(back.adminKey, _lock().adminKey);
    expect(back.password, _lock().password);
  });

  test('token does not contain the keys in any plain encoding', () {
    final token = SecureShare.encode(
      _lock(),
      passphrase: 'correct horse battery',
      random: rng,
    );
    expect(token.toLowerCase(), isNot(contains('admin_key')));
    expect(token, isNot(contains('AA:BB')));
  });

  test('wrong passphrase fails closed', () {
    final token = SecureShare.encode(
      _lock(),
      passphrase: 'correct horse battery',
      random: rng,
    );
    expect(
      () => SecureShare.decode(token, passphrase: 'wrong passphrase!'),
      throwsFormatException,
    );
  });

  test('tampered token fails closed', () {
    final token = SecureShare.encode(
      _lock(),
      passphrase: 'correct horse battery',
      random: rng,
    );
    final flipAt = token.length - 5;
    final tampered =
        '${token.substring(0, flipAt)}'
        '${token[flipAt] == 'A' ? 'B' : 'A'}'
        '${token.substring(flipAt + 1)}';
    expect(
      () => SecureShare.decode(tampered, passphrase: 'correct horse battery'),
      throwsFormatException,
    );
  });

  test('expired token is rejected, fresh token accepted', () {
    final t0 = DateTime.utc(2026, 1, 1, 12);
    final token = SecureShare.encode(
      _lock(),
      passphrase: 'correct horse battery',
      ttl: const Duration(minutes: 5),
      now: t0,
      random: rng,
    );
    expect(
      SecureShare.decode(
        token,
        passphrase: 'correct horse battery',
        now: t0.add(const Duration(minutes: 4)),
      ).address,
      'AA:BB:CC:DD:EE:FF',
    );
    expect(
      () => SecureShare.decode(
        token,
        passphrase: 'correct horse battery',
        now: t0.add(const Duration(minutes: 6)),
      ),
      throwsFormatException,
    );
  });

  test('short passphrases and over-long ttl are refused', () {
    expect(
      () => SecureShare.encode(_lock(), passphrase: 'short'),
      throwsArgumentError,
    );
    expect(
      () => SecureShare.encode(
        _lock(),
        passphrase: 'long enough passphrase',
        ttl: const Duration(days: 2),
      ),
      throwsArgumentError,
    );
  });

  test('fingerprint is stable, grouped, and key-sensitive', () {
    final a = SecureShare.fingerprint(_lock());
    expect(a, SecureShare.fingerprint(_lock()));
    expect(a, matches(RegExp(r'^([0-9A-F]{4}-){3}[0-9A-F]{4}$')));
    final other = SharedLock(
      adminKey: Uint8List.fromList(List.generate(16, (i) => i)),
      password: _lock().password,
    );
    expect(SecureShare.fingerprint(other), isNot(a));
  });

  test('generated passphrase works as a transfer code', () {
    final code = SecureShare.generatePassphrase(random: rng);
    expect(code, matches(RegExp(r'^([A-Z2-9]{4}-){3}[A-Z2-9]{4}$')));
    final token = SecureShare.encode(_lock(), passphrase: code, random: rng);
    expect(SecureShare.decode(token, passphrase: code).name, 'Front door');
  });

  test('two encodings of the same lock differ (random salt/nonce)', () {
    final a = SecureShare.encode(_lock(), passphrase: 'correct horse battery');
    final b = SecureShare.encode(_lock(), passphrase: 'correct horse battery');
    expect(a, isNot(b));
  });

  test('older version-2 prefixed tokens still decode', () {
    final token = SecureShare.encode(
      _lock(),
      passphrase: 'correct horse battery',
      random: rng,
    );
    final legacy = token.replaceFirst('OURLOCK2:', 'OLDAPP2:');
    expect(SecureShare.isSecureToken(legacy), isTrue);
    expect(
      SecureShare.decode(legacy, passphrase: 'correct horse battery').name,
      'Front door',
    );
  });
}
