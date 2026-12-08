import 'dart:typed_data';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/data/lock_repository.dart';
import 'package:ourlock/core/protocol/lock_client.dart';
import 'package:ourlock/ui/share_page.dart';

LockRecord _record({String? deviceId, String? bleName = 'DL4AB12CD'}) {
  return LockRecord(
    id: 'AA:BB:CC:DD:EE:01',
    deviceId: deviceId,
    address: 'AA:BB:CC:DD:EE:01',
    bleName: bleName,
    label: 'Front door',
    keys: LockKeys(
      adminKey: Uint8List.fromList(List.filled(16, 1)),
      password: Uint8List.fromList([1, 2, 3, 4]),
    ),
    addedAt: DateTime(2026),
  );
}

void main() {
  test('web imports need a picker selection in the current session', () {
    final record = _record(deviceId: 'opaque-id-from-last-session');

    expect(
      importNeedsDiscoveryBeforeOpen(
        record: record,
        isWeb: true,
        platform: TargetPlatform.android,
        hasDiscoveredDevice: false,
      ),
      isTrue,
    );
    expect(
      importNeedsDiscoveryBeforeOpen(
        record: record,
        isWeb: true,
        platform: TargetPlatform.android,
        hasDiscoveredDevice: true,
      ),
      isFalse,
    );
  });

  test('iOS cannot use a MAC address as a connect id', () {
    expect(
      importNeedsDiscoveryBeforeOpen(
        record: _record(deviceId: 'AA:BB:CC:DD:EE:01'),
        isWeb: false,
        platform: TargetPlatform.iOS,
        hasDiscoveredDevice: false,
      ),
      isTrue,
    );
    expect(
      importNeedsDiscoveryBeforeOpen(
        record: _record(deviceId: '550E8400-E29B-41D4-A716-446655440000'),
        isWeb: false,
        platform: TargetPlatform.iOS,
        hasDiscoveredDevice: false,
      ),
      isFalse,
    );
  });

  test('Android can connect directly by MAC', () {
    expect(
      importNeedsDiscoveryBeforeOpen(
        record: _record(deviceId: 'AA:BB:CC:DD:EE:01'),
        isWeb: false,
        platform: TargetPlatform.android,
        hasDiscoveredDevice: false,
      ),
      isFalse,
    );
  });
}
