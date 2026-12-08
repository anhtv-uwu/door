import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

enum AuthResult { success, cancelled, failed, unavailable }

/// Policy for actions that reveal, export, replace, or destroy lock
/// credentials. Mobile fails closed when no device credential exists;
/// the web vault has already been opened with its own passphrase or
/// passkey, so an unavailable OS prompt does not add a second gate.
bool sensitiveActionAllowed(AuthResult result, {required bool isWeb}) {
  return result == AuthResult.success ||
      (isWeb && result == AuthResult.unavailable);
}

enum NfcState { on, off, unsupported, unknown }

class AppInfo {
  const AppInfo({
    this.version,
    this.build,
    this.hasInternet = false,
    this.platform,
    this.osVersion,
  });

  final String? version;
  final int? build;

  /// Whether the build holds the INTERNET permission/entitlement. The
  /// shipped app deliberately does not: keys can never leave the phone.
  final bool hasInternet;
  final String? platform;
  final String? osVersion;
}

/// Dart side of the `ourlock/system` bridges: biometric/device-credential
/// confirmation, share sheet, NFC card reads and settings deep links.
/// Every call degrades gracefully when no bridge exists (tests).
class SystemService {
  SystemService() : _channel = const MethodChannel('ourlock/system');

  final MethodChannel _channel;

  /// OS biometric or screen-lock prompt. Gate for unpair, key export
  /// and other irreversible actions. Returns [AuthResult.unavailable]
  /// when the device has no screen lock — callers decide policy.
  Future<AuthResult> authenticate({
    required String title,
    required String reason,
  }) async {
    try {
      final raw = await _channel.invokeMethod<String>('authenticate', {
        'title': title,
        'reason': reason,
      });
      return switch (raw) {
        'success' => AuthResult.success,
        'cancelled' => AuthResult.cancelled,
        'unavailable' => AuthResult.unavailable,
        _ => AuthResult.failed,
      };
    } on MissingPluginException {
      return AuthResult.unavailable;
    } on PlatformException {
      return AuthResult.failed;
    }
  }

  Future<bool> share(String text, {String? subject}) =>
      _bool('share', {'text': text, 'subject': subject});

  Future<bool> openAppSettings() => _bool('openAppSettings');
  Future<bool> openBluetoothSettings() => _bool('openBluetoothSettings');
  Future<bool> openLocationSettings() => _bool('openLocationSettings');

  Future<NfcState> nfcState() async {
    try {
      return switch (await _channel.invokeMethod<String>('nfcState')) {
        'on' => NfcState.on,
        'off' => NfcState.off,
        'unsupported' => NfcState.unsupported,
        _ => NfcState.unknown,
      };
    } on MissingPluginException {
      return NfcState.unknown;
    } on PlatformException {
      return NfcState.unknown;
    }
  }

  /// Reads the next card's UID (hex) with the phone's NFC reader, or
  /// null when cancelled/unavailable. On iOS this presents the system
  /// NFC sheet.
  Future<String?> nfcReadUid() async {
    try {
      return await _channel.invokeMethod<String>('nfcReadUid');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<void> nfcCancel() async {
    try {
      await _channel.invokeMethod<void>('nfcCancel');
    } on MissingPluginException {
      // No reader to stop.
    } on PlatformException {
      // No reader to stop.
    }
  }

  Future<AppInfo> appInfo() async {
    if (kIsWeb) {
      return const AppInfo(
        hasInternet: true,
        platform: 'web',
        osVersion: 'browser / Bluefy',
      );
    }
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>('appInfo');
      if (raw == null) return const AppInfo();
      return AppInfo(
        version: raw['version'] as String?,
        build: (raw['build'] as num?)?.toInt(),
        hasInternet: raw['internet'] == true,
        platform: raw['platform'] as String?,
        osVersion: raw['osVersion'] as String?,
      );
    } on MissingPluginException {
      return const AppInfo();
    } on PlatformException {
      return const AppInfo();
    }
  }

  Future<bool> _bool(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<bool>(method, args) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
