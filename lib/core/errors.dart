/// Every failure the UI can see. The UI maps each subtype to a plain-language
/// message plus a recovery action; [detail] is technical and only shown in
/// diagnostics.
sealed class LockException implements Exception {
  const LockException([this.detail]);
  final String? detail;

  @override
  String toString() => '$runtimeType${detail == null ? '' : ': $detail'}';
}

enum BluetoothIssue { off, unauthorized, unsupported }

/// Bluetooth is off, permission was denied, or the phone has no BLE.
class BluetoothUnavailable extends LockException {
  const BluetoothUnavailable(this.issue, [super.detail]);
  final BluetoothIssue issue;
}

/// The lock was not seen nearby (scan found nothing / unknown device).
class LockNotFound extends LockException {
  const LockNotFound([super.detail]);
}

/// GATT connect or service discovery failed.
class ConnectionFailed extends LockException {
  const ConnectionFailed([super.detail]);
}

/// The lock stopped answering mid-conversation.
class LockTimeout extends LockException {
  const LockTimeout([super.detail]);
}

/// The lock refused our admin key: it was reset, unpaired, or the key is
/// wrong. Retrying will not help; the user must pair again.
class AuthenticationFailed extends LockException {
  const AuthenticationFailed([super.detail]);
}

/// The lock answered a command with a non-zero result code.
class LockRejected extends LockException {
  const LockRejected(this.command, this.code, [super.detail]);
  final int command;
  final int code;
}

/// The BLE link dropped after the command had been fully written to
/// the lock but before its reply arrived. The lock may already have
/// acted on [command]; callers must not blindly retry as if nothing
/// happened.
class ResponseLost extends LockException {
  const ResponseLost(this.command, [super.detail]);
  final int command;
}

/// Unexpected bytes on the wire (wrong message type, bad CBOR, bad tag...).
class ProtocolError extends LockException {
  const ProtocolError([super.detail]);
}
