import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/activity_log.dart';
import 'package:ourlock/core/cbor.dart';
import 'package:ourlock/core/crypto/ccm.dart';
import 'package:ourlock/core/protocol/lock_client.dart';

LockKeys _keys() => LockKeys(
  adminKey: Uint8List.fromList(List.generate(16, (i) => i * 5 + 3)),
  password: Uint8List.fromList(List.generate(16, (i) => 0xa0 + i)),
);

void main() {
  test('decodes plain CBOR activity events and redacts PIN values', () {
    final data = Cbor.encode([
      {
        'logType': 43,
        'entryDate': 1780000100,
        'operationId': 9,
        'keyId': 0,
        'value5': 123456,
      },
      {
        'logType': 18,
        'entryDate': 1780000000,
        'operationId': 8,
        'keyId': 0,
        'pin': '123456',
      },
    ]);

    final result = decodeActivityLogPage(data, keys: _keys());

    expect(result.status, ActivityLogDecodeStatus.decoded);
    expect(result.events, hasLength(2));
    // Newest first for timeline display.
    expect(result.events.first.typeCode, 43);
    expect(result.events.first.title, 'Card unlock');
    expect(result.events.last.title, 'Unlock with master PIN');
    expect(result.events.last.fields['pin'], '••••');
    expect(
      result.events.last.occurredAt?.millisecondsSinceEpoch,
      1780000000000,
    );
  });

  test('decrypts an AES-CCM log container with a nonce prefix', () {
    final keys = _keys();
    final nonce = Uint8List.fromList(List.generate(12, (i) => 0x40 + i));
    final plaintext = Cbor.encode([
      [11, 1780000200, 77, 0],
      [37, 1780000300, 78, 0],
    ]);
    final sealed = AesCcm(keys.adminKey).encrypt(nonce, plaintext);
    final blob = Uint8List.fromList([...nonce, ...sealed]);

    final result = decodeActivityLogPage(blob, keys: keys);

    expect(result.status, ActivityLogDecodeStatus.decoded);
    expect(result.method, contains('nonce prefix'));
    expect(result.events.map((e) => e.title), [
      'Bluetooth lock',
      'Bluetooth unlock',
    ]);
    expect(result.events.first.operationId, 78);
  });

  test('high-entropy bytes stay unrecognized with the wrong keys', () {
    final rng = Random(42);
    final data = Uint8List.fromList([
      for (var i = 0; i < 190; i++) rng.nextInt(256),
    ]);

    final result = decodeActivityLogPage(data, keys: _keys());

    expect(result.status, ActivityLogDecodeStatus.unrecognized);
    expect(result.events, isEmpty);
    expect(result.diagnostics.byteLength, 190);
    expect(result.diagnostics.entropyBitsPerByte, greaterThan(6.5));
    expect(result.diagnostics.sha256Hex, hasLength(64));
  });
}
