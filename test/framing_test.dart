import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ourlock/core/ble/framing.dart';

Uint8List msg(int n, [int seed = 0]) =>
    Uint8List.fromList(List.generate(n, (i) => (i * 31 + seed) & 0xff));

/// Straightforward reference parser for a complete byte stream.
List<Uint8List> parseAll(List<int> stream) {
  final out = <Uint8List>[];
  var off = 0;
  while (off < stream.length) {
    int n;
    if (stream[off] < 255) {
      n = stream[off];
      off += 1;
    } else {
      n = (stream[off + 1] << 8) | stream[off + 2];
      off += 3;
    }
    out.add(Uint8List.fromList(stream.sublist(off, off + n)));
    off += n;
  }
  return out;
}

void main() {
  test('length prefix: 1 byte below 255, else 0xFF + big-endian u16', () {
    expect(frameMessage(msg(0)), [0]);
    expect(frameMessage(msg(1)).sublist(0, 1), [1]);
    expect(frameMessage(msg(254)).sublist(0, 1), [254]);
    expect(frameMessage(msg(255)).sublist(0, 3), [0xff, 0x00, 0xff]);
    expect(frameMessage(msg(300)).sublist(0, 3), [0xff, 0x01, 0x2c]);
    expect(frameMessage(msg(1000)).sublist(0, 3), [0xff, 0x03, 0xe8]);
    expect(frameMessage(msg(65535)).sublist(0, 3), [0xff, 0xff, 0xff]);
    expect(frameMessage(msg(254)).length, 255);
    expect(frameMessage(msg(255)).length, 258);
    expect(() => frameMessage(msg(65536)), throwsArgumentError);
  });

  test('chunk size is MTU - 3, at least 20', () {
    expect(chunkSizeForMtu(23), 20);
    expect(chunkSizeForMtu(10), 20);
    expect(chunkSizeForMtu(185), 182);
    expect(chunkSizeForMtu(517), 514);
  });

  for (final chunk in [20, 182]) {
    for (final n in [0, 1, 19, 20, 21, 254, 255, 256, 300, 1000, 4000]) {
      test('round trip: $n bytes in $chunk-byte chunks', () {
        final m = msg(n, n);
        final parts = frameAndChunk(m, chunkSize: chunk);
        expect(parts.every((p) => p.isNotEmpty && p.length <= chunk), isTrue);
        expect(parts.expand((p) => p).toList(), frameMessage(m));
        final a = FrameAssembler();
        final got = [for (final p in parts) ...a.feed(p)];
        expect(got, [m]);
        expect(a.pendingBytes, 0);
      });
    }
  }

  test('headers split across chunks (byte-by-byte feeding)', () {
    for (final n in [0, 5, 254, 255, 300]) {
      final a = FrameAssembler();
      final framed = frameMessage(msg(n));
      final got = <Uint8List>[];
      for (var i = 0; i < framed.length; i++) {
        got.addAll(a.feed([framed[i]]));
        if (i < framed.length - 1) {
          expect(got, isEmpty, reason: 'n=$n delivered early at $i');
        }
      }
      expect(got, [msg(n)]);
    }
  });

  test('several messages in one chunk, including empty ones', () {
    final ms = [msg(3, 1), msg(0), msg(300, 2), msg(1, 3), msg(0), msg(254, 4)];
    final stream = [for (final m in ms) ...frameMessage(m)];
    expect(FrameAssembler().feed(stream), ms);
  });

  test('every split point of two back-to-back messages', () {
    for (final pair in [
      [msg(10, 1), msg(300, 2)],
      [msg(255, 3), msg(0)],
      [msg(0), msg(254, 4)],
    ]) {
      final stream = [...frameMessage(pair[0]), ...frameMessage(pair[1])];
      for (var cut = 0; cut <= stream.length; cut++) {
        final a = FrameAssembler();
        final got = [
          ...a.feed(stream.sublist(0, cut)),
          ...a.feed(stream.sublist(cut)),
        ];
        expect(got, pair, reason: 'cut at $cut');
      }
    }
  });

  test('random chunking agrees with a whole-stream parser', () {
    final r = Random(3);
    for (var round = 0; round < 50; round++) {
      final ms = [
        for (var i = 0; i < 1 + r.nextInt(8); i++)
          msg([0, 1, 254, 255, 256, 700][r.nextInt(6)], r.nextInt(255)),
      ];
      final stream = [for (final m in ms) ...frameMessage(m)];
      expect(parseAll(stream), ms);
      final a = FrameAssembler();
      final got = <Uint8List>[];
      var off = 0;
      while (off < stream.length) {
        final n = 1 + r.nextInt(40);
        final end = min(stream.length, off + n);
        got.addAll(a.feed(stream.sublist(off, end)));
        off = end;
      }
      expect(got, ms);
    }
  });

  test('resync mode drops stray bytes before the first CBOR map frame', () {
    final challenge = Uint8List.fromList([
      0xa2,
      0x00,
      0x06,
      0x0b,
      0x4c,
      for (var i = 0; i < 12; i++) i + 1,
    ]);
    final encrypted = Uint8List.fromList([0x00, 0x99, 0x42, 0x10]);
    final framedChallenge = frameMessage(challenge);
    final framedEncrypted = frameMessage(encrypted);

    for (final junk in <List<int>>[
      [0x00],
      [0x01],
      [0x00, 0x01, 0x55],
      [0xff, 0x12, 0x34],
    ]) {
      final a = FrameAssembler(resyncToFirstCborMap: true);
      final got = <Uint8List>[];
      // Feed byte-by-byte so a stray byte cannot be hidden inside one
      // notification that also contains the real frame.
      for (final byte in [...junk, ...framedChallenge, ...framedEncrypted]) {
        got.addAll(a.feed([byte]));
      }
      expect(got, [challenge, encrypted], reason: 'junk: $junk');
      expect(a.pendingBytes, 0, reason: 'junk: $junk');
    }
  });

  test('reset drops partial data', () {
    final a = FrameAssembler();
    expect(a.feed([0xff, 0x01]), isEmpty); // partial 3-byte header
    a.reset();
    expect(a.feed([2, 9, 9]), [
      [9, 9],
    ]);
    expect(a.feed([5, 1, 2]), isEmpty); // partial body
    a.reset();
    expect(a.pendingBytes, 0);
    expect(a.feed([1, 7]), [
      [7],
    ]);
  });
}
