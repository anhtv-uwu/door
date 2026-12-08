import '../core/ble/transport.dart';

/// Bluetooth readiness as reported by the platform bridges
/// (`ourlock/ble` `state` on mobile, Web Bluetooth availability on
/// web), plus `blocked` (permission permanently denied) and
/// `unknown` (no bridge, e.g. widget tests).
enum BleState {
  on,
  off,
  unauthorized,
  locationOff,
  unsupported,
  blocked,
  unknown,
}

BleState parseBleState(Object? raw) => switch (raw) {
  'on' => BleState.on,
  'off' => BleState.off,
  'unauthorized' => BleState.unauthorized,
  'locationOff' => BleState.locationOff,
  'unsupported' => BleState.unsupported,
  'blocked' => BleState.blocked,
  _ => BleState.unknown,
};

/// One discovered lock: a BLE advertisement on mobile, or the device
/// the user picked in the browser picker on web.
class DiscoveredLock {
  const DiscoveredLock({
    required this.id,
    required this.name,
    required this.rssi,
    required this.serviceUuids,
    this.manufacturerDataHex,
    required this.seenAt,
  });

  /// Platform device id: MAC on Android, `CBPeripheral` UUID on iOS,
  /// opaque per-origin id on web.
  final String id;
  final String name;
  final int rssi;
  final List<String> serviceUuids;
  final String? manufacturerDataHex;
  final DateTime seenAt;

  /// MAC address when the platform exposes one (Android), else null.
  String? get address =>
      RegExp(r'^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$').hasMatch(id)
      ? id.toUpperCase()
      : null;

  bool get looksLikeLock {
    final upper = name.toUpperCase();
    return LockGatt.namePrefixes.any(upper.startsWith) ||
        serviceUuids.any((u) => u.toLowerCase() == LockGatt.service);
  }

  /// 0 (far) … 1 (touching the lock), for signal meters. Web
  /// Bluetooth does not report RSSI; the picker flow reports a
  /// neutral mid value instead.
  double get signal => ((rssi + 95) / 55).clamp(0.0, 1.0);
}
