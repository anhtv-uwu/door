import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/lock_repository.dart';
import '../data/lock_service.dart';
import '../platform/ble.dart';
import '../platform/system.dart';

/// App wiring + scan session. Services are plain objects so widget
/// tests can substitute a [MemoryVault]-backed repository.
class AppState extends ChangeNotifier {
  AppState({
    required this.repository,
    required this.ble,
    required this.system,
    required this.locks,
  });

  final LockRepository repository;
  final BleService ble;
  final SystemService system;
  final LockService locks;

  BleState bleState = BleState.unknown;
  bool scanning = false;
  final discovered = <String, DiscoveredLock>{};
  StreamSubscription<DiscoveredLock>? _scanSub;
  StreamSubscription<BleState>? _stateSub;
  Timer? _scanTimer;

  List<DiscoveredLock> get nearby =>
      discovered.values.toList()..sort((a, b) => b.rssi.compareTo(a.rssi));

  Future<void> init() async {
    _stateSub = ble.stateChanges.listen((s) {
      bleState = s;
      if (s != BleState.on && scanning) stopScan();
      notifyListeners();
    });
    bleState = await ble.state();
    notifyListeners();
  }

  /// Walks Bluetooth to `on`: permission prompt, then the system
  /// enable dialog. Returns the resulting state for UI recovery copy.
  Future<BleState> ensureBluetooth() async {
    var state = await ble.state();
    if (state == BleState.unauthorized) {
      state = await ble.requestPermission();
    }
    if (state == BleState.off) {
      if (await ble.enable()) state = await ble.state();
    }
    bleState = state;
    notifyListeners();
    return state;
  }

  Future<void> startScan({
    Duration window = const Duration(seconds: 25),
  }) async {
    if (scanning) return;
    discovered.removeWhere(
      (_, d) =>
          DateTime.now().difference(d.seenAt) > const Duration(seconds: 20),
    );
    _scanSub = ble.scanResults.listen((device) async {
      if (!device.looksLikeLock) return;
      discovered[device.id] = device;
      // Keep the connect id fresh (iOS assigns its own UUIDs).
      final known = repository.match(
        deviceId: device.id,
        address: device.address,
        bleName: device.name,
      );
      if (known != null &&
          (known.deviceId != device.id || known.bleName != device.name)) {
        await repository.upsert(
          known.copyWith(deviceId: device.id, bleName: device.name),
        );
      }
      notifyListeners();
    });
    await ble.startScan();
    scanning = true;
    _scanTimer = Timer(window, stopScan);
    notifyListeners();
  }

  Future<void> stopScan() async {
    _scanTimer?.cancel();
    await _scanSub?.cancel();
    _scanSub = null;
    if (scanning) {
      try {
        await ble.stopScan();
      } catch (_) {
        // Scanning is over either way.
      }
    }
    scanning = false;
    notifyListeners();
  }

  DiscoveredLock? deviceFor(LockRecord lock) => discovered.values
      .where(
        (d) =>
            d.id == lock.deviceId ||
            (lock.address != null && d.address == lock.address) ||
            (lock.bleName != null && d.name == lock.bleName),
      )
      .firstOrNull;

  @override
  void dispose() {
    _scanTimer?.cancel();
    _scanSub?.cancel();
    _stateSub?.cancel();
    super.dispose();
  }
}
