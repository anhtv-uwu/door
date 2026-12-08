import 'dart:typed_data';

const _digits = '0123456789abcdef';

/// Lowercase (or uppercase) hex without separators.
String hexEncode(List<int> bytes, {bool upperCase = false}) {
  final out = StringBuffer();
  for (final b in bytes) {
    out
      ..write(_digits[(b >> 4) & 0xf])
      ..write(_digits[b & 0xf]);
  }
  final s = out.toString();
  return upperCase ? s.toUpperCase() : s;
}

/// Strict hex decoding: even length, hex digits only (either case).
/// Throws [FormatException] otherwise.
Uint8List hexDecode(String hex) {
  if (hex.length.isOdd) {
    throw FormatException('odd-length hex', hex);
  }
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final hi = _nibble(hex.codeUnitAt(2 * i));
    final lo = _nibble(hex.codeUnitAt(2 * i + 1));
    if (hi < 0 || lo < 0) {
      throw FormatException('invalid hex digit', hex, 2 * i);
    }
    out[i] = (hi << 4) | lo;
  }
  return out;
}

/// Lenient hex decoding for user input: drops every non-hex character
/// (spaces, colons, dashes) first. Throws [FormatException] on odd length.
Uint8List hexDecodeLenient(String input) => hexDecode(stripNonHex(input));

String stripNonHex(String input) =>
    input.replaceAll(RegExp('[^0-9a-fA-F]'), '');

/// Parses a card UID typed by the user, following the protocol
/// `Protocol.parseHex`: separators are ignored and the UID must be
/// 4–10 bytes. Returns null when the input is not a valid UID.
Uint8List? parseCardUid(String input) {
  final s = stripNonHex(input);
  if (s.length < 8 || s.length > 20 || s.length.isOdd) return null;
  return hexDecode(s);
}

int _nibble(int c) {
  if (c >= 0x30 && c <= 0x39) return c - 0x30; // 0-9
  if (c >= 0x61 && c <= 0x66) return c - 0x61 + 10; // a-f
  if (c >= 0x41 && c <= 0x46) return c - 0x41 + 10; // A-F
  return -1;
}
