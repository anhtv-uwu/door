import 'dart:typed_data';

/// Length-prefixed GATT framing used by the door-lock protocol:
///
///  * every message gets a length prefix: one byte when shorter than 255,
///    otherwise `0xFF` followed by the length as two big-endian bytes;
///  * the framed bytes are written in chunks of [chunkSizeForMtu] bytes;
///  * notifications are reassembled by [FrameAssembler].

/// Largest message the 2-byte length prefix can describe.
const maxFramedMessageLength = 0xffff;

/// GATT payload per write for a negotiated ATT [mtu]: `mtu - 3`, at least 20.
int chunkSizeForMtu(int mtu) => mtu - 3 < 20 ? 20 : mtu - 3;

/// Prefixes [message] with its length.
Uint8List frameMessage(Uint8List message) {
  final n = message.length;
  if (n > maxFramedMessageLength) {
    throw ArgumentError.value(
      n,
      'message',
      'longer than $maxFramedMessageLength bytes',
    );
  }
  final b = BytesBuilder(copy: false);
  if (n < 255) {
    b.addByte(n);
  } else {
    b.add([0xff, n >> 8, n & 0xff]);
  }
  b.add(message);
  return b.toBytes();
}

/// Frames [message] and splits it into GATT writes of at most [chunkSize].
List<Uint8List> frameAndChunk(Uint8List message, {required int chunkSize}) {
  if (chunkSize < 1) throw ArgumentError.value(chunkSize, 'chunkSize');
  final all = frameMessage(message);
  return [
    for (var off = 0; off < all.length; off += chunkSize)
      Uint8List.sublistView(
        all,
        off,
        off + chunkSize < all.length ? off + chunkSize : all.length,
      ),
  ];
}

/// Reassembles whole messages from notification chunks for one
/// characteristic. Handles headers split across chunks and several
/// messages in one chunk.
///
/// With [resyncToFirstCborMap], stray leading bytes are dropped
/// until a plausible length-prefixed CBOR map is found. Transports
/// use this for the first lock message of a connection (a plaintext
/// handshake map), because some BLE stacks can replay a cached or
/// status notification that is not part of the framed stream. The
/// mode disables itself after the first complete frame, so later
/// encrypted frames are passed through byte-for-byte.
class FrameAssembler {
  FrameAssembler({bool resyncToFirstCborMap = false})
    : _resyncToFirstCborMap = resyncToFirstCborMap,
      _resyncPending = resyncToFirstCborMap;

  final bool _resyncToFirstCborMap;
  bool _resyncPending;
  int _droppedBytes = 0;
  final _buffer = BytesBuilder(copy: true);

  /// Length still expected for the message whose header was consumed;
  /// 0 means the next byte(s) are a header.
  int _want = 0;

  /// Bytes buffered but not yet delivered (header bytes included).
  int get pendingBytes => _buffer.length;

  /// Leading bytes discarded while resynchronising to the first frame.
  int get droppedBytes => _droppedBytes;

  /// Feeds one notification; returns the messages it completed, in order.
  List<Uint8List> feed(List<int> chunk) {
    _buffer.add(chunk);
    final b = _buffer.takeBytes();
    final out = <Uint8List>[];
    var off = 0;
    while (true) {
      if (_want == 0) {
        if (off >= b.length) break;
        if (_resyncPending) {
          final action = _firstFrameAction(b, off);
          if (action == _FirstFrameAction.wait) break;
          if (action == _FirstFrameAction.dropByte) {
            off++;
            _droppedBytes++;
            continue;
          }
        }
        final first = b[off];
        if (first < 255) {
          _want = first;
          off += 1;
        } else {
          if (b.length - off < 3) break;
          _want = (b[off + 1] << 8) | b[off + 2];
          off += 3;
        }
      }
      if (b.length - off < _want) break;
      out.add(Uint8List.fromList(Uint8List.sublistView(b, off, off + _want)));
      off += _want;
      _want = 0;
      _resyncPending = false;
    }
    if (off < b.length) _buffer.add(Uint8List.sublistView(b, off));
    return out;
  }

  /// Drops partial data, e.g. after a reconnect.
  void reset() {
    _buffer.clear();
    _want = 0;
    _resyncPending = _resyncToFirstCborMap;
    _droppedBytes = 0;
  }

  static bool _isCborMapStart(int byte) => byte >= 0xa0 && byte <= 0xbb;

  _FirstFrameAction _firstFrameAction(Uint8List b, int off) {
    final first = b[off];
    if (first == 0) return _FirstFrameAction.dropByte;
    if (first < 255) {
      if (first < 2) return _FirstFrameAction.dropByte;
      if (off + 1 >= b.length) return _FirstFrameAction.wait;
      return _isCborMapStart(b[off + 1])
          ? _FirstFrameAction.accept
          : _FirstFrameAction.dropByte;
    }
    if (b.length - off < 4) return _FirstFrameAction.wait;
    final length = (b[off + 1] << 8) | b[off + 2];
    if (length < 2 || !_isCborMapStart(b[off + 3])) {
      return _FirstFrameAction.dropByte;
    }
    return _FirstFrameAction.accept;
  }
}

enum _FirstFrameAction { accept, dropByte, wait }
