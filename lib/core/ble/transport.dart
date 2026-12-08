import 'dart:typed_data';

/// BLE door-lock GATT layout.
abstract final class LockGatt {
  static const service = '5c3a1523-897e-45e1-b016-007107c96df6';
  static const pairing = '5c3a659e-897e-45e1-b016-007107c96df6';
  static const admin = '5c3a659f-897e-45e1-b016-007107c96df6';

  /// Advertised-name prefixes of IoT door locks.
  static const namePrefixes = ['ML5', 'IGM', 'IGB', 'IGK', 'SP2', 'MP1', 'MT1'];
}

enum LockChannel { pairing, admin }

/// A message-level link to one lock. Implementations apply the BLE door-lock
/// length-prefix framing (see `framing.dart`) and MTU chunking, so callers
/// only ever see whole protocol messages.
abstract class LockTransport {
  /// Connects and discovers the BLE door-lock service.
  /// Throws a `LockException` subtype on failure.
  Future<void> connect();

  /// Enables notifications on [channel]. Messages that arrive after this call
  /// are buffered until [receive] takes them, so nothing sent by the lock
  /// immediately after subscription (admin step 1) is lost.
  Future<void> subscribe(LockChannel channel);

  Future<void> send(LockChannel channel, Uint8List message);

  /// Next whole message on [channel]; throws `LockTimeout` after [timeout].
  Future<Uint8List> receive(LockChannel channel, Duration timeout);

  /// Disconnects. Safe to call more than once.
  Future<void> close();
}

typedef TransportFactory = LockTransport Function();
