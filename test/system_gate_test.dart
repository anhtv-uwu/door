import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/platform/system.dart';

void main() {
  test('sensitive actions require successful authentication on mobile', () {
    expect(sensitiveActionAllowed(AuthResult.success, isWeb: false), isTrue);
    expect(sensitiveActionAllowed(AuthResult.cancelled, isWeb: false), isFalse);
    expect(sensitiveActionAllowed(AuthResult.failed, isWeb: false), isFalse);
    expect(
      sensitiveActionAllowed(AuthResult.unavailable, isWeb: false),
      isFalse,
      reason: 'a phone with no screen lock must not expose/export keys',
    );
  });

  test('web relies on its already-unlocked vault instead of OS auth', () {
    expect(sensitiveActionAllowed(AuthResult.success, isWeb: true), isTrue);
    expect(sensitiveActionAllowed(AuthResult.unavailable, isWeb: true), isTrue);
    expect(sensitiveActionAllowed(AuthResult.cancelled, isWeb: true), isFalse);
    expect(sensitiveActionAllowed(AuthResult.failed, isWeb: true), isFalse);
  });
}
