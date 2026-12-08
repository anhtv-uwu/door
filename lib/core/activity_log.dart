import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha256.dart';

import 'cbor.dart';
import 'crypto/ccm.dart';
import 'crypto/engine.dart';
import 'hex.dart';
import 'protocol/lock_client.dart';

/// One decoded lock activity event. Field values are display-safe
/// strings; credential-like fields are redacted during extraction.
class ActivityLogEvent {
  const ActivityLogEvent({
    this.occurredAt,
    this.typeCode,
    required this.title,
    required this.category,
    this.operationId,
    this.keyId,
    this.fields = const {},
  });

  final DateTime? occurredAt;
  final int? typeCode;
  final String title;

  /// One of `access`, `security`, `settings`, `system`, `unknown`.
  final String category;
  final int? operationId;
  final int? keyId;
  final Map<String, String> fields;
}

enum ActivityLogDecodeStatus { decoded, decryptedUnparsed, unrecognized, empty }

class ActivityLogDiagnostics {
  ActivityLogDiagnostics(Uint8List data)
    : byteLength = data.length,
      entropyBitsPerByte = _entropy(data),
      sha256Hex = hexEncode(SHA256Digest().process(data));

  final int byteLength;
  final double entropyBitsPerByte;
  final String sha256Hex;

  static double _entropy(Uint8List data) {
    if (data.isEmpty) return 0;
    final counts = List<int>.filled(256, 0);
    for (final b in data) {
      counts[b]++;
    }
    var entropy = 0.0;
    for (final count in counts) {
      if (count == 0) continue;
      final p = count / data.length;
      entropy -= p * (log(p) / ln2);
    }
    return entropy;
  }
}

class ActivityLogDecodeResult {
  const ActivityLogDecodeResult({
    required this.status,
    required this.events,
    required this.diagnostics,
    this.method,
    this.plaintext,
  });

  final ActivityLogDecodeStatus status;
  final List<ActivityLogEvent> events;
  final ActivityLogDiagnostics diagnostics;

  /// Human-readable transform that produced [events] (or plaintext),
  /// e.g. `AES-CCM (admin key, nonce prefix)`.
  final String? method;

  /// Decrypted bytes when authentication succeeded but event parsing
  /// did not. Kept for diagnostics; the UI does not render it as text.
  final Uint8List? plaintext;

  bool get isDecoded => status == ActivityLogDecodeStatus.decoded;
}

/// Best-effort decoder for one raw activity-log page returned by the
/// lock. Plain CBOR/fixed records are parsed directly; otherwise a
/// small set of AES-CCM key/nonce layouts derived from the saved
/// [keys] is tried. CCM authentication makes a successful guess
/// unambiguous. Unknown containers are reported, never guessed into
/// fake events.
ActivityLogDecodeResult decodeActivityLogPage(
  Uint8List data, {
  LockKeys? keys,
  String? bleName,
  String? address,
}) {
  final diagnostics = ActivityLogDiagnostics(data);
  if (data.isEmpty) {
    return ActivityLogDecodeResult(
      status: ActivityLogDecodeStatus.empty,
      events: const [],
      diagnostics: diagnostics,
    );
  }

  final direct = _tryParsePlaintext(data);
  if (direct != null) {
    return ActivityLogDecodeResult(
      status: ActivityLogDecodeStatus.decoded,
      events: _sortedEvents(direct),
      diagnostics: diagnostics,
      method: 'plain protocol data',
      plaintext: data,
    );
  }

  if (keys != null) {
    for (final attempt in _decryptionAttempts(data, keys, bleName, address)) {
      final Uint8List plaintext;
      try {
        plaintext = AesCcm(
          attempt.key,
          tagLength: attempt.tagLength,
        ).decrypt(attempt.nonce, attempt.ciphertext);
      } on CryptoFailure {
        continue;
      } on ArgumentError {
        continue;
      }
      final events = _tryParsePlaintext(plaintext);
      if (events != null) {
        return ActivityLogDecodeResult(
          status: ActivityLogDecodeStatus.decoded,
          events: _sortedEvents(events),
          diagnostics: diagnostics,
          method: attempt.label,
          plaintext: plaintext,
        );
      }
      return ActivityLogDecodeResult(
        status: ActivityLogDecodeStatus.decryptedUnparsed,
        events: const [],
        diagnostics: diagnostics,
        method: attempt.label,
        plaintext: plaintext,
      );
    }
  }

  return ActivityLogDecodeResult(
    status: ActivityLogDecodeStatus.unrecognized,
    events: const [],
    diagnostics: diagnostics,
  );
}

/// Decodes and merges several downloaded pages. Successfully decoded
/// events are sorted newest first when they carry timestamps.
ActivityLogDecodeResult decodeActivityLogPages(
  Iterable<Uint8List> pages, {
  LockKeys? keys,
  String? bleName,
  String? address,
}) {
  final pageList = pages.where((p) => p.isNotEmpty).toList(growable: false);
  if (pageList.isEmpty) {
    return ActivityLogDecodeResult(
      status: ActivityLogDecodeStatus.empty,
      events: const [],
      diagnostics: ActivityLogDiagnostics(Uint8List(0)),
    );
  }
  final all = Uint8List.fromList([for (final page in pageList) ...page]);
  final combinedDiagnostics = ActivityLogDiagnostics(all);
  final events = <ActivityLogEvent>[];
  final methods = <String>{};
  var sawDecryptedUnparsed = false;

  for (final page in pageList) {
    final result = decodeActivityLogPage(
      page,
      keys: keys,
      bleName: bleName,
      address: address,
    );
    events.addAll(result.events);
    if (result.method != null) methods.add(result.method!);
    if (result.status == ActivityLogDecodeStatus.decryptedUnparsed) {
      sawDecryptedUnparsed = true;
    }
  }

  if (events.isNotEmpty) {
    final sorted = _sortedEvents(events);
    events
      ..clear()
      ..addAll(sorted);
    return ActivityLogDecodeResult(
      status: ActivityLogDecodeStatus.decoded,
      events: List.unmodifiable(events),
      diagnostics: combinedDiagnostics,
      method: methods.isEmpty ? null : methods.join(', '),
    );
  }
  return ActivityLogDecodeResult(
    status: sawDecryptedUnparsed
        ? ActivityLogDecodeStatus.decryptedUnparsed
        : ActivityLogDecodeStatus.unrecognized,
    events: const [],
    diagnostics: combinedDiagnostics,
    method: methods.isEmpty ? null : methods.join(', '),
  );
}

List<ActivityLogEvent> _sortedEvents(List<ActivityLogEvent> input) {
  final events = [...input];
  events.sort((a, b) {
    final at = a.occurredAt, bt = b.occurredAt;
    if (at == null || bt == null) return 0;
    return bt.compareTo(at);
  });
  return List.unmodifiable(events);
}

class _Attempt {
  const _Attempt(
    this.key,
    this.nonce,
    this.ciphertext,
    this.tagLength,
    this.label,
  );
  final Uint8List key;
  final Uint8List nonce;
  final Uint8List ciphertext;
  final int tagLength;
  final String label;
}

Iterable<_Attempt> _decryptionAttempts(
  Uint8List data,
  LockKeys keys,
  String? bleName,
  String? address,
) sync* {
  final keyCandidates = <String, ({String label, Uint8List key})>{};
  void addKey(String label, Uint8List? candidate) {
    if (candidate == null) return;
    if (candidate.length != 16 &&
        candidate.length != 24 &&
        candidate.length != 32) {
      return;
    }
    keyCandidates.putIfAbsent(
      hexEncode(candidate),
      () => (label: label, key: Uint8List.fromList(candidate)),
    );
  }

  Uint8List sha256(List<int> input) =>
      SHA256Digest().process(Uint8List.fromList(input));

  addKey('admin key', keys.adminKey);
  addKey('password', keys.password);
  addKey('SHA-256(admin key)', sha256(keys.adminKey));
  addKey('SHA-256(password)', sha256(keys.password));
  addKey(
    'SHA-256(admin key + password)',
    sha256([...keys.adminKey, ...keys.password]),
  );
  addKey(
    'SHA-256(password + admin key)',
    sha256([...keys.password, ...keys.adminKey]),
  );
  if (keys.password.length == keys.adminKey.length) {
    addKey(
      'admin key XOR password',
      Uint8List.fromList([
        for (var i = 0; i < keys.adminKey.length; i++)
          keys.adminKey[i] ^ keys.password[i],
      ]),
    );
  }

  final nonceCandidates = <String, Uint8List>{};
  void addNonce(String label, Uint8List? candidate) {
    if (candidate == null || candidate.length != 12) return;
    nonceCandidates.putIfAbsent(
      '${hexEncode(candidate)}:$label',
      () => Uint8List.fromList(candidate),
    );
  }

  Uint8List first12(Uint8List bytes) =>
      bytes.length >= 12 ? Uint8List.sublistView(bytes, 0, 12) : Uint8List(0);
  addNonce('zero nonce', Uint8List(12));
  addNonce('admin-key nonce', first12(keys.adminKey));
  addNonce('password nonce', first12(keys.password));
  addNonce('hashed admin-key nonce', first12(sha256(keys.adminKey)));
  addNonce('hashed password nonce', first12(sha256(keys.password)));
  if (bleName != null && bleName.isNotEmpty) {
    final nameBytes = utf8.encode(bleName);
    addNonce(
      'BLE-name nonce',
      Uint8List.fromList([
        for (var i = 0; i < 12; i++) i < nameBytes.length ? nameBytes[i] : 0,
      ]),
    );
    addNonce('hashed BLE-name nonce', first12(sha256(nameBytes)));
  }
  if (address != null) {
    try {
      final mac = hexDecodeLenient(address);
      if (mac.length == 6) {
        addNonce('MAC nonce', Uint8List.fromList([...mac, ...mac]));
        addNonce(
          'MAC+zero nonce',
          Uint8List.fromList([...mac, 0, 0, 0, 0, 0, 0]),
        );
      }
    } on FormatException {
      // Identity hint is not a MAC on this platform.
    }
  }

  final seen = <String>{};
  Iterable<_Attempt> build(
    MapEntry<String, ({String label, Uint8List key})> keyEntry,
    String nonceLabel,
    Uint8List nonce,
    Uint8List ciphertext,
    String layout,
  ) sync* {
    for (final tagLength in const [8, 16]) {
      if (ciphertext.length <= tagLength) continue;
      final id =
          '${hexEncode(keyEntry.value.key)}|${hexEncode(nonce)}|$tagLength|${hexEncode(ciphertext)}';
      if (!seen.add(id)) continue;
      yield _Attempt(
        keyEntry.value.key,
        nonce,
        ciphertext,
        tagLength,
        'AES-CCM (${keyEntry.value.label}, $layout, '
        '$nonceLabel, ${tagLength * 8}-bit tag)',
      );
    }
  }

  for (final keyEntry in keyCandidates.entries) {
    if (data.length > 20) {
      yield* build(
        keyEntry,
        'nonce prefix',
        Uint8List.sublistView(data, 0, 12),
        Uint8List.sublistView(data, 12),
        'nonce prefix',
      );
      yield* build(
        keyEntry,
        'nonce suffix',
        Uint8List.sublistView(data, data.length - 12),
        Uint8List.sublistView(data, 0, data.length - 12),
        'nonce suffix',
      );
    }
    for (final nonceEntry in nonceCandidates.entries) {
      final label = nonceEntry.key.split(':').skip(1).join(':');
      yield* build(keyEntry, label, nonceEntry.value, data, 'whole page');
    }
  }
}

List<ActivityLogEvent>? _tryParsePlaintext(Uint8List data) {
  final fromCbor = _tryParseCbor(data);
  if (fromCbor != null) return fromCbor;
  final fromJson = _tryParseJson(data);
  if (fromJson != null) return fromJson;
  return _tryFixedRecords(data);
}

List<ActivityLogEvent>? _tryParseCbor(Uint8List data) {
  try {
    return _eventsFromValue(Cbor.decode(data));
  } catch (_) {
    return null;
  }
}

List<ActivityLogEvent>? _tryParseJson(Uint8List data) {
  try {
    return _eventsFromValue(jsonDecode(utf8.decode(data)));
  } catch (_) {
    return null;
  }
}

List<ActivityLogEvent>? _eventsFromValue(Object? value) {
  if (value is List) {
    if (value.isEmpty) return const [];
    final structured = value.where((v) => v is Map || v is List).toList();
    if (structured.length >= value.length / 2) {
      final events = structured
          .map(_eventFromValue)
          .whereType<ActivityLogEvent>()
          .toList(growable: false);
      return events.length >= structured.length / 2 ? events : null;
    }
    final single = _eventFromList(value);
    return single == null ? null : [single];
  }
  if (value is Map) {
    for (final nested in value.values) {
      if (nested is List && nested.any((v) => v is Map || v is List)) {
        final events = _eventsFromValue(nested);
        if (events != null && events.isNotEmpty) return events;
      }
    }
    final single = _eventFromMap(value);
    return single == null ? null : [single];
  }
  return null;
}

ActivityLogEvent? _eventFromValue(Object? value) {
  if (value is Map) return _eventFromMap(value);
  if (value is List) return _eventFromList(value);
  return null;
}

ActivityLogEvent? _eventFromMap(Map value) {
  final fields = <String, String>{};
  for (final entry in value.entries) {
    final key = '${entry.key}';
    fields[key] = _safeFieldValue(key, entry.value);
  }

  DateTime? occurredAt;
  for (final key in const [
    'entryDate',
    'timestamp',
    'time',
    'date',
    'createdAt',
    1,
    2,
    11,
    12,
  ]) {
    occurredAt = _asDateTime(value[key]);
    if (occurredAt != null) break;
  }
  occurredAt ??= value.values
      .map(_asDateTime)
      .whereType<DateTime>()
      .firstOrNull;

  int? typeCode;
  for (final key in const [
    'logType',
    'type',
    'eventType',
    'event',
    'code',
    0,
    1,
  ]) {
    final candidate = _asInt(value[key]);
    if (candidate != null && candidate >= 1 && candidate <= 100) {
      typeCode = candidate;
      break;
    }
  }
  typeCode ??= value.values
      .map(_asInt)
      .whereType<int>()
      .where((v) => v >= 1 && v <= 100)
      .firstOrNull;
  if (occurredAt == null && typeCode == null) return null;

  return ActivityLogEvent(
    occurredAt: occurredAt,
    typeCode: typeCode,
    title: activityLogTypeTitle(typeCode),
    category: activityLogCategory(typeCode),
    operationId: _asInt(value['operationId']) ?? _asInt(value['operation_id']),
    keyId: _asInt(value['keyId']) ?? _asInt(value['key_id']),
    fields: Map.unmodifiable(fields),
  );
}

ActivityLogEvent? _eventFromList(List value) {
  DateTime? occurredAt;
  var timestampIndex = -1;
  for (var i = 0; i < value.length; i++) {
    occurredAt = _asDateTime(value[i]);
    if (occurredAt != null) {
      timestampIndex = i;
      break;
    }
  }
  int? typeCode;
  var typeIndex = -1;
  for (var i = 0; i < value.length; i++) {
    if (i == timestampIndex) continue;
    final candidate = _asInt(value[i]);
    if (candidate != null && candidate >= 1 && candidate <= 100) {
      typeCode = candidate;
      typeIndex = i;
      break;
    }
  }
  if (occurredAt == null && typeCode == null) return null;

  final remainingInts = <int>[];
  final fields = <String, String>{};
  for (var i = 0; i < value.length; i++) {
    fields['#$i'] = _safeFieldValue('#$i', value[i]);
    if (i != timestampIndex && i != typeIndex) {
      final n = _asInt(value[i]);
      if (n != null) remainingInts.add(n);
    }
  }
  return ActivityLogEvent(
    occurredAt: occurredAt,
    typeCode: typeCode,
    title: activityLogTypeTitle(typeCode),
    category: activityLogCategory(typeCode),
    operationId: remainingInts.isEmpty ? null : remainingInts.first,
    keyId: remainingInts.length < 2 ? null : remainingInts[1],
    fields: Map.unmodifiable(fields),
  );
}

DateTime? _asDateTime(Object? value) {
  if (value is String) return DateTime.tryParse(value)?.toLocal();
  final n = _asInt(value);
  if (n == null) return null;
  if (n >= 1577836800 && n <= 2051222400) {
    return DateTime.fromMillisecondsSinceEpoch(n * 1000, isUtc: true).toLocal();
  }
  if (n >= 1577836800000 && n <= 2051222400000) {
    return DateTime.fromMillisecondsSinceEpoch(n, isUtc: true).toLocal();
  }
  return null;
}

int? _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

String _safeFieldValue(String key, Object? value) {
  final normalized = key.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  if (normalized == 'pin' ||
      normalized == 'newpin' ||
      normalized == 'password' ||
      normalized == 'adminkey' ||
      normalized == 'key' && value is Uint8List) {
    return '••••';
  }
  if (value is Uint8List) return hexEncode(value);
  if (value is List<int>) return hexEncode(Uint8List.fromList(value));
  final text = '$value';
  return text.length > 96 ? '${text.substring(0, 96)}…' : text;
}

String activityLogTypeTitle(int? code) {
  return switch (code) {
    11 => 'Bluetooth unlock',
    13 => 'Bluetooth time set',
    14 => 'Silent mode turned on',
    15 => 'Silent mode turned off',
    16 => 'Wrong PIN entered',
    17 => 'PIN entry too long',
    18 => 'Unlock with master PIN',
    19 => 'Unlock with permanent PIN',
    20 => 'Unlock with duration PIN',
    21 => 'Unlock with one-time PIN',
    22 => 'Unlock with recurring PIN',
    23 => 'Unlock with custom PIN',
    24 => 'Unlock with algoPIN',
    25 => 'Unlock with 6/7-digit PIN',
    26 => 'Unlock with 4/5-digit PIN',
    27 => 'PIN key created',
    28 => 'Permanent PIN changed',
    29 => 'One-time PIN changed',
    30 => 'Permanent PIN deleted',
    31 => 'One-time PIN deleted',
    32 => 'Master PIN changed',
    33 => 'Auto-relock turned on',
    34 => 'Auto-relock turned off',
    35 => 'Lockout attempt limit set',
    36 => 'Lockout attempt limit removed',
    37 => 'Bluetooth lock',
    38 => 'Auto-unlock setting changed',
    39 => 'Access key blacklisted',
    40 => 'Access key blacklist removed',
    41 => 'Daylight-saving setting changed',
    42 => 'Card added',
    43 => 'Card unlock',
    44 => 'Card deleted',
    45 => 'LED brightness changed',
    46 => 'Relock alarm setting changed',
    47 => 'Auto relocked',
    48 => 'Auto relocked when unlocked',
    49 => 'Locked by keypad or button',
    50 => 'Unlocked by button',
    51 => 'Locked by key or thumbturn',
    52 => 'Unlocked by key or thumbturn',
    53 => 'Attempted break-in',
    54 => 'Fingerprint added',
    55 => 'Fingerprint deleted',
    56 => 'Fingerprint unlock',
    57 => 'Invalid card presented',
    null => 'Lock activity',
    _ => 'Lock event $code',
  };
}

String activityLogCategory(int? code) {
  if (code == null) return 'unknown';
  if (code == 16 || code == 17 || code == 53 || code == 57) return 'security';
  if (const {
    11,
    18,
    19,
    20,
    21,
    22,
    23,
    24,
    25,
    26,
    37,
    43,
    47,
    48,
    49,
    50,
    51,
    52,
    56,
  }.contains(code)) {
    return 'access';
  }
  if (code >= 13 && code <= 57) return 'settings';
  return 'system';
}

List<ActivityLogEvent>? _tryFixedRecords(Uint8List data) {
  final view = ByteData.sublistView(data);
  List<ActivityLogEvent>? best;
  var bestScore = -1.0;
  const lo = 1577836800; // 2020
  const hi = 2051222400; // 2035

  for (final header in const [0, 1, 2, 4, 8, 12, 16]) {
    if (data.length <= header + 14) continue;
    final body = data.length - header;
    for (var stride = 7; stride <= 32; stride++) {
      if (body % stride != 0) continue;
      final count = body ~/ stride;
      if (count < 2 || count > 500) continue;
      for (var tsOff = 0; tsOff + 4 <= stride; tsOff++) {
        for (final endian in [Endian.little, Endian.big]) {
          final times = <int>[];
          var plausible = 0;
          for (var r = 0; r < count; r++) {
            final value = view.getUint32(header + r * stride + tsOff, endian);
            times.add(value);
            if (value >= lo && value <= hi) plausible++;
          }
          if (plausible / count < 0.8) continue;
          var monotonic = 0;
          var reverse = 0;
          for (var i = 1; i < times.length; i++) {
            if (times[i] >= times[i - 1]) monotonic++;
            if (times[i] <= times[i - 1]) reverse++;
          }
          final orderedRatio = count < 2
              ? 1.0
              : (monotonic > reverse ? monotonic : reverse) / (count - 1);
          if (orderedRatio < 0.7) continue;

          int? bestTypeOff;
          var bestTypeRatio = 0.0;
          for (var off = 0; off < stride; off++) {
            if (off >= tsOff && off < tsOff + 4) continue;
            var good = 0;
            for (var r = 0; r < count; r++) {
              final v = data[header + r * stride + off];
              if (v >= 11 && v <= 57) good++;
            }
            final ratio = good / count;
            if (ratio > bestTypeRatio) {
              bestTypeRatio = ratio;
              bestTypeOff = off;
            }
          }
          if (bestTypeOff == null || bestTypeRatio < 0.8) continue;
          final typeOff = bestTypeOff;

          final score = plausible / count + orderedRatio + bestTypeRatio;
          if (score <= bestScore) continue;
          bestScore = score;
          best = [
            for (var r = 0; r < count; r++)
              () {
                final start = header + r * stride;
                final record = Uint8List.sublistView(
                  data,
                  start,
                  start + stride,
                );
                final type = data[start + typeOff];
                return ActivityLogEvent(
                  occurredAt: DateTime.fromMillisecondsSinceEpoch(
                    times[r] * 1000,
                    isUtc: true,
                  ).toLocal(),
                  typeCode: type,
                  title: activityLogTypeTitle(type),
                  category: activityLogCategory(type),
                  fields: {'record': hexEncode(record)},
                );
              }(),
          ];
        }
      }
    }
  }
  return best;
}
