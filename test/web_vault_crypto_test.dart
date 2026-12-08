import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/platform/web_vault_crypto.dart';

void main() {
  final rng = Random(7);
  final salt = Uint8List.fromList(List.generate(16, (i) => i * 3 + 1));

  test('passphrase seal/open round trip', () {
    final key = deriveWebVaultPassphraseKey('correct horse battery', salt);
    final sealed = sealWebVaultValue(
      key: key,
      name: 'locks.v1',
      value: '{"hello":"world"}',
      random: rng,
    );
    expect(sealed, isNot(contains('hello')));
    expect(
      openWebVaultValue(key: key, name: 'locks.v1', sealed: sealed),
      '{"hello":"world"}',
    );
  });

  test('wrong passphrase and wrong entry name fail closed', () {
    final key = deriveWebVaultPassphraseKey('correct horse battery', salt);
    final sealed = sealWebVaultValue(
      key: key,
      name: 'locks.v1',
      value: 'secret',
      random: rng,
    );
    final wrong = deriveWebVaultPassphraseKey('wrong horse battery', salt);
    expect(
      () => openWebVaultValue(key: wrong, name: 'locks.v1', sealed: sealed),
      throwsFormatException,
    );
    expect(
      () => openWebVaultValue(key: key, name: 'other.v1', sealed: sealed),
      throwsFormatException,
    );
  });

  test('passkey-derived key seals and opens', () {
    final secret = Uint8List.fromList(List.generate(32, (i) => 255 - i));
    final key = deriveWebVaultPasskeyKey(secret);
    expect(key, deriveWebVaultPasskeyKey(secret));
    expect(key.length, webVaultKeyLength);
    final sealed = sealWebVaultValue(
      key: key,
      name: 'locks.v1',
      value: 'via passkey',
      random: rng,
    );
    expect(
      openWebVaultValue(key: key, name: 'locks.v1', sealed: sealed),
      'via passkey',
    );
  });
}
