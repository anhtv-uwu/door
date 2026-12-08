import 'dart:convert';
import 'dart:typed_data';

/// Minimal CBOR (RFC 8949) codec covering the subset used by the
/// BLE door-lock protocol:
///
///  * Encoding: shortest-form heads; `int` (up to 64-bit), [Uint8List] as a
///    byte string, [String], [List] as an array, [Map] with keys in ascending
///    order and null-valued entries skipped, `bool`, `null`.
///  * Decoding: the same types; map keys come back as `int` when they are
///    integers, maps keep wire order. Floats, tags and indefinite lengths are
///    rejected. Trailing bytes are rejected unless `allowTrailing` is set
///    (some observed handshake messages carry trailing bytes).
///
/// Every decoding failure throws [FormatException].
abstract final class Cbor {
  static const _maxDepth = 32;

  static Uint8List encode(Object? value) {
    final out = BytesBuilder(copy: false);
    _write(out, value);
    return out.toBytes();
  }

  static Object? decode(Uint8List data, {bool allowTrailing = false}) {
    final r = _Reader(data);
    final value = r.read(0);
    if (!allowTrailing && r.pos != data.length) {
      throw FormatException('trailing CBOR bytes', data, r.pos);
    }
    return value;
  }

  /// Decodes a CBOR map, throwing [FormatException] when [data] holds any
  /// other type.
  static Map<Object?, Object?> decodeMap(
    Uint8List data, {
    bool allowTrailing = false,
  }) {
    final v = decode(data, allowTrailing: allowTrailing);
    if (v is! Map<Object?, Object?>) {
      throw const FormatException('CBOR value is not a map');
    }
    return v;
  }

  static void _head(BytesBuilder out, int major, int v) {
    final m = major << 5;
    if (v < 24) {
      out.addByte(m | v);
    } else if (v < 0x100) {
      out
        ..addByte(m | 24)
        ..addByte(v);
    } else if (v < 0x10000) {
      out
        ..addByte(m | 25)
        ..addByte(v >> 8)
        ..addByte(v & 0xff);
    } else if (v < 0x100000000) {
      out.addByte(m | 26);
      for (var s = 24; s >= 0; s -= 8) {
        out.addByte((v >> s) & 0xff);
      }
    } else {
      out.addByte(m | 27);
      for (var s = 56; s >= 0; s -= 8) {
        out.addByte((v >> s) & 0xff);
      }
    }
  }

  static void _write(BytesBuilder out, Object? value) {
    switch (value) {
      case null:
        out.addByte(0xf6);
      case bool b:
        out.addByte(b ? 0xf5 : 0xf4);
      case int v:
        // -1 - v cannot overflow for negative v.
        if (v >= 0) {
          _head(out, 0, v);
        } else {
          _head(out, 1, -1 - v);
        }
      case Uint8List b:
        _head(out, 2, b.length);
        out.add(b);
      case String s:
        final b = utf8.encode(s);
        _head(out, 3, b.length);
        out.add(b);
      case List<Object?> list:
        _head(out, 4, list.length);
        for (final e in list) {
          _write(out, e);
        }
      case Map<Object?, Object?> map:
        final entries = map.entries.where((e) => e.value != null).toList()
          ..sort((a, b) => _compareKeys(a.key, b.key));
        _head(out, 5, entries.length);
        for (final e in entries) {
          _write(out, e.key);
          _write(out, e.value);
        }
      default:
        throw ArgumentError.value(
          value,
          'value',
          'type not supported by CBOR encoder',
        );
    }
  }

  /// Integer keys sort numerically; other keys
  /// sort after them by their encoding.
  static int _compareKeys(Object? a, Object? b) {
    if (a is int && b is int) return a.compareTo(b);
    if (a is int) return -1;
    if (b is int) return 1;
    final ea = encode(a), eb = encode(b);
    if (ea.length != eb.length) return ea.length - eb.length;
    for (var i = 0; i < ea.length; i++) {
      if (ea[i] != eb[i]) return ea[i] - eb[i];
    }
    return 0;
  }
}

class _Reader {
  _Reader(this.data);
  final Uint8List data;
  int pos = 0;

  int _byte() {
    if (pos >= data.length) throw FormatException('truncated CBOR', data, pos);
    return data[pos++];
  }

  int _uint(int info) {
    if (info < 24) return info;
    final n = switch (info) {
      24 => 1,
      25 => 2,
      26 => 4,
      27 => 8,
      _ => throw FormatException(
        'unsupported CBOR additional info $info',
        data,
        pos,
      ),
    };
    if (data.length - pos < n) {
      throw FormatException('truncated CBOR', data, pos);
    }
    if (n == 8 && data[pos] >= 0x80) {
      throw FormatException('CBOR integer too large', data, pos);
    }
    var v = 0;
    for (var i = 0; i < n; i++) {
      v = (v << 8) | data[pos++];
    }
    return v;
  }

  Uint8List _take(int n) {
    if (n > data.length - pos) {
      throw FormatException('truncated CBOR', data, pos);
    }
    final b = Uint8List.fromList(Uint8List.sublistView(data, pos, pos + n));
    pos += n;
    return b;
  }

  Object? read(int depth) {
    if (depth > Cbor._maxDepth) {
      throw FormatException('CBOR nested too deeply', data, pos);
    }
    final first = _byte();
    final major = first >> 5;
    final info = first & 0x1f;
    if (major == 7) {
      return switch (info) {
        20 => false,
        21 => true,
        22 => null,
        _ => throw FormatException(
          'unsupported CBOR simple value $info',
          data,
          pos - 1,
        ),
      };
    }
    final v = _uint(info);
    switch (major) {
      case 0:
        return v;
      case 1:
        return -1 - v;
      case 2:
        return _take(v);
      case 3:
        try {
          return utf8.decode(_take(v));
        } on FormatException {
          throw FormatException('invalid UTF-8 in CBOR text', data, pos);
        }
      case 4:
        // Every element takes at least one byte; bounds the allocation.
        if (v > data.length - pos) {
          throw FormatException('truncated CBOR', data, pos);
        }
        return [for (var i = 0; i < v; i++) read(depth + 1)];
      case 5:
        if (v > data.length - pos) {
          throw FormatException('truncated CBOR', data, pos);
        }
        final map = <Object?, Object?>{};
        for (var i = 0; i < v; i++) {
          final key = read(depth + 1);
          map[key] = read(depth + 1);
        }
        return map;
      default:
        throw FormatException(
          'unsupported CBOR major type $major',
          data,
          pos - 1,
        );
    }
  }
}
