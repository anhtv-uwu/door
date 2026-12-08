import 'dart:convert';
import 'dart:typed_data';

import 'cbor.dart';
import 'hex.dart';

/// A lock's credentials as carried by a share token. Anyone holding these
/// controls the lock.
class SharedLock {
  const SharedLock({
    this.address,
    this.bleName,
    this.name,
    required this.adminKey,
    required this.password,
  });

  /// Bluetooth MAC (`AA:BB:CC:DD:EE:FF`). Android only: iOS never sees MAC
  /// addresses, so tokens made on an iPhone carry [bleName] instead.
  final String? address;

  /// Advertised BLE name, e.g. `DL4...`; identifies the lock on any phone.
  final String? bleName;

  /// User-facing label.
  final String? name;

  /// 16 bytes.
  final Uint8List adminKey;

  /// Non-empty; normalized with [normalizePassword].
  final Uint8List password;
}

/// `OURLOCK1:` + base64(JSON) — the original plaintext share format:
///
/// ```json
/// {"v":1, "address":"AA:BB:…", "admin_key":"<hex>", "password":"<hex>",
///  "name":"Front door", "ble_name":"DL4…"}
/// ```
///
/// Tokens exported by older builds use a different version-1 prefix
/// with the identical JSON body; [decode] accepts those too so old
/// backups and transfers keep working. New exports always use
/// [prefix].
abstract final class ShareToken {
  static const prefix = 'OURLOCK1:';
  static final _olderVersion1Prefix = RegExp(r'^[A-Za-z][A-Za-z0-9_-]*1:');
  static final _mac = RegExp(r'^([0-9A-F]{2}:){5}[0-9A-F]{2}$');

  static String encode(SharedLock lock) {
    if (lock.adminKey.length != 16) {
      throw ArgumentError.value(lock.adminKey.length, 'adminKey');
    }
    if (lock.password.isEmpty) {
      throw ArgumentError.value(lock.password, 'password', 'empty');
    }
    final address = lock.address?.toUpperCase();
    if (address != null && !_mac.hasMatch(address)) {
      throw ArgumentError.value(address, 'address');
    }
    final json = <String, Object>{
      'v': 1,
      'address': ?address,
      'admin_key': hexEncode(lock.adminKey),
      'password': hexEncode(lock.password),
      'name': ?lock.name,
      'ble_name': ?lock.bleName,
    };
    return prefix + base64.encode(utf8.encode(jsonEncode(json)));
  }

  /// Accepts `OURLOCK1:<base64>`, an older version-1 prefixed token,
  /// or the bare JSON object. Throws [FormatException] with a short
  /// reason when the token is unusable.
  static SharedLock decode(String token) {
    var s = token.trim();
    final matchedLength = s.startsWith(prefix)
        ? prefix.length
        : _olderVersion1Prefix.firstMatch(s)?.end;
    if (matchedLength != null) {
      final b64 = s
          .substring(matchedLength)
          .replaceAll(RegExp(r'\s'), '')
          .replaceAll('-', '+')
          .replaceAll('_', '/');
      try {
        s = utf8.decode(base64.decode(base64.normalize(b64)));
      } on FormatException {
        throw const FormatException('share token is not valid base64');
      }
    }
    final Object? parsed;
    try {
      parsed = jsonDecode(s);
    } on FormatException {
      throw const FormatException('share token is not valid JSON');
    }
    if (parsed is! Map<String, Object?>) {
      throw const FormatException('share token is not a JSON object');
    }

    final v = parsed['v'];
    if (v != null && v != 1) {
      throw FormatException('unsupported share token version $v');
    }

    String? address;
    final rawAddress = parsed['address'];
    if (rawAddress != null) {
      if (rawAddress is! String) {
        throw const FormatException('address must be a string');
      }
      address = rawAddress.trim().toUpperCase();
      if (address.isEmpty) {
        address = null;
      } else if (!_mac.hasMatch(address)) {
        throw const FormatException('invalid MAC address');
      }
    }

    final adminKey = _hexField(parsed, 'admin_key');
    if (adminKey.length != 16) {
      throw const FormatException('admin_key must be 16 bytes');
    }
    final password = normalizePassword(_hexField(parsed, 'password'));
    if (password.isEmpty) throw const FormatException('password is empty');

    return SharedLock(
      address: address,
      bleName: _optionalString(parsed['ble_name']),
      name: _optionalString(parsed['name']),
      adminKey: adminKey,
      password: password,
    );
  }

  static Uint8List _hexField(Map<String, Object?> o, String key) {
    final v = o[key];
    if (v is! String) throw FormatException('$key is missing');
    try {
      return hexDecodeLenient(v);
    } on FormatException {
      throw FormatException('$key is not valid hex');
    }
  }

  static String? _optionalString(Object? v) {
    if (v is! String) return null;
    final t = v.trim();
    if (t.isEmpty) return null;
    return t.length > 100 ? t.substring(0, 100) : t;
  }
}

/// Undoes an early storage bug: some builds saved the whole CBOR pairing-step-4
/// map (6 entries, first byte 0xA6) as the password. The real password is
/// its field 17. Anything else is returned unchanged.
Uint8List normalizePassword(Uint8List password) {
  if (password.length > 2 && password[0] == 0xa6) {
    try {
      final inner = Cbor.decodeMap(password)[17];
      if (inner is Uint8List && inner.isNotEmpty) return inner;
    } on FormatException {
      // Not a CBOR blob: a real password that happens to start with 0xA6.
    }
  }
  return password;
}
