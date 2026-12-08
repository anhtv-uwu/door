import 'dart:async';

import '../core/ble/transport.dart';
import 'ble_types.dart';

/// Non-web placeholder so `ble.dart` can reference [WebBleService]
/// unconditionally; it is only constructed when `kIsWeb` is true,
/// in which case the conditional import swaps in the real one.
class WebBleService {
  WebBleService();

  Never _unsupported() => throw UnsupportedError('web BLE needs a browser');

  Stream<DiscoveredLock> get scanResults => _unsupported();
  Stream<BleState> get stateChanges => _unsupported();
  Future<BleState> state() async => _unsupported();
  Future<BleState> requestPermission() async => _unsupported();
  Future<bool> enable() async => _unsupported();
  Future<void> startScan() async => _unsupported();
  Future<void> stopScan() async => _unsupported();
  Future<String?> knownName(String id) async => _unsupported();
  LockTransport transportFor(String deviceId) => _unsupported();
}
