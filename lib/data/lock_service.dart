import 'dart:typed_data';

import '../core/crypto/dart_engine.dart';
import '../core/errors.dart';
import '../core/protocol/lock_client.dart';
import '../platform/ble.dart';
import 'lock_repository.dart';

/// App-facing lock operations: one BLE session per call (connect →
/// authenticate → command → disconnect), with the portable Dart crypto
/// engine on every platform, with no native library and no cloud
/// service, so the exact same code path runs on Android, iOS and web.
class LockService {
  LockService(this._ble, {void Function(String line)? log}) : _log = log;

  final BleService _ble;
  final void Function(String line)? _log;

  LockClient _clientFor(String deviceId) => LockClient(
    crypto: DartCryptoEngine(),
    openTransport: () => _ble.transportFor(deviceId),
    log: _log,
  );

  String _deviceIdOf(LockRecord lock) {
    final id = lock.deviceId ?? lock.address;
    if (id == null || id.isEmpty) {
      throw const LockNotFound(
        'this lock has not been seen by this phone yet — scan for it first',
      );
    }
    return id;
  }

  /// Pairs a factory-reset lock found in [device], persists its keys
  /// through [onKeys] the moment the lock accepts the commit, then sets
  /// the new master PIN in a second session after the lock settles.
  Future<LockKeys> pair({
    required DiscoveredLock device,
    required String newPin,
    required Future<void> Function(LockKeys keys) onKeys,
    void Function(PairStage stage)? onStage,
  }) async {
    final keys = await _clientFor(
      device.id,
    ).pair(onKeys: onKeys, onStage: onStage);
    if (newPin.isNotEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      await _clientFor(device.id).setMasterPin(keys, newPin);
    }
    return keys;
  }

  Future<LockStatus> status(LockRecord lock, {PhaseCallback? onPhase}) =>
      _clientFor(_deviceIdOf(lock)).status(lock.keys, onPhase: onPhase);

  Future<void> unlock(LockRecord lock, {PhaseCallback? onPhase}) =>
      _clientFor(_deviceIdOf(lock)).unlock(lock.keys, onPhase: onPhase);

  Future<void> lockDoor(LockRecord lock, {PhaseCallback? onPhase}) =>
      _clientFor(_deviceIdOf(lock)).lock(lock.keys, onPhase: onPhase);

  Future<void> setMasterPin(LockRecord lock, String pin) =>
      _clientFor(_deviceIdOf(lock)).setMasterPin(lock.keys, pin);

  Stream<CardEvent> addCardsByTap(LockRecord lock) =>
      _clientFor(_deviceIdOf(lock)).addCardsByTap(lock.keys);

  Stream<CardEvent> removeCardsByTap(LockRecord lock) =>
      _clientFor(_deviceIdOf(lock)).removeCardsByTap(lock.keys);

  Future<void> addCardByUid(LockRecord lock, Uint8List uid) =>
      _clientFor(_deviceIdOf(lock)).addCardByUid(lock.keys, uid);

  Future<void> removeCardByUid(LockRecord lock, Uint8List uid) =>
      _clientFor(_deviceIdOf(lock)).removeCardByUid(lock.keys, uid);

  Future<LogsPage> readLogs(LockRecord lock) =>
      _clientFor(_deviceIdOf(lock)).readLogs(lock.keys);

  /// Downloads all log pages in one admin session. Opening a fresh
  /// BLE session per page can race the lock and surface stale frames
  /// as a bogus Admin step 1 on the next connection.
  Future<List<LogsPage>> readAllLogs(LockRecord lock, {int maxPages = 20}) =>
      _clientFor(_deviceIdOf(lock)).readAllLogs(lock.keys, maxPages: maxPages);

  Future<String> firmwareVersion(LockRecord lock) =>
      _clientFor(_deviceIdOf(lock)).firmwareVersion(lock.keys);

  Future<void> unpair(LockRecord lock) =>
      _clientFor(_deviceIdOf(lock)).unpair(lock.keys);
}

/// Plain-language message + recovery hint for every failure the UI can
/// see. Technical detail stays in [LockException.detail] for diagnostics.
(String title, String hint) describeError(Object error) {
  if (error is BluetoothUnavailable) {
    return switch (error.issue) {
      BluetoothIssue.off => (
        'Bluetooth is off',
        'Turn Bluetooth on, then try again.',
      ),
      BluetoothIssue.unauthorized => (
        'Bluetooth permission needed',
        'Allow Nearby devices / Bluetooth for OurLock in Settings.',
      ),
      BluetoothIssue.unsupported => (
        'Bluetooth LE not available',
        'This phone cannot talk to the lock.',
      ),
    };
  }
  if (error is LockNotFound) {
    return (
      'Lock not found nearby',
      'Wake the lock (touch its keypad) and hold the phone close. '
          'If it was just imported on web/iOS, go back, tap Scan, '
          'choose the lock, and link it once.',
    );
  }
  if (error is AuthenticationFailed) {
    return (
      'The lock refused this phone\'s key',
      'It may have been reset or unpaired. Pair it again from scan.',
    );
  }
  if (error is LockTimeout) {
    return (
      'The lock stopped answering',
      'Move closer, wake the lock, and try again.',
    );
  }
  if (error is LockRejected) {
    return (
      'The lock rejected the command (code ${error.code})',
      'Try again; if it persists, check the lock battery.',
    );
  }
  if (error is ResponseLost) {
    return (
      'Connection dropped after the command was sent',
      'The lock received the command and may already have acted. '
          'Wake the lock and check its status before trying again.',
    );
  }
  if (error is ConnectionFailed) {
    return (
      'Could not connect',
      'Move closer and make sure no other phone is connected.',
    );
  }
  if (error is ProtocolError) {
    final detail = error.detail ?? 'Unexpected bytes from the lock.';
    if (detail.contains('admin step 1')) {
      return (
        'Lock is not ready for admin yet',
        'Close other lock apps, press any key on the physical keypad '
            'to confirm the new PIN/finish pairing, wait 10 seconds, '
            'then retry. Technical detail: $detail',
      );
    }
    return ('Unexpected lock response', detail);
  }
  if (error is FormatException) {
    return (error.message, 'Check the input and try again.');
  }
  if (error is ArgumentError) {
    return ('Invalid input', '${error.message ?? 'Check the value.'}');
  }
  return ('Something went wrong', '$error');
}
