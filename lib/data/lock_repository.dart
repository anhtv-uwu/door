import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/hex.dart';
import '../core/protocol/lock_client.dart';
import '../core/share_token.dart';
import '../platform/vault.dart';

/// One lock the user controls: identity, admin keys and the local card
/// list (the BLE protocol has no card-list command, so the app tracks
/// the cards it added itself).
class LockRecord {
  const LockRecord({
    required this.id,
    this.deviceId,
    this.address,
    this.bleName,
    required this.label,
    required this.keys,
    this.cards = const [],
    required this.addedAt,
  });

  /// Stable repository key: MAC when known, else BLE name, else the
  /// platform device id. Never changes for the life of the record.
  final String id;

  /// Last seen platform device id (MAC on Android, UUID on iOS). Used
  /// to connect; refreshed whenever the lock is scanned.
  final String? deviceId;
  final String? address;
  final String? bleName;
  final String label;
  final LockKeys keys;
  final List<String> cards;
  final DateTime addedAt;

  String get displayName =>
      label.isNotEmpty ? label : (bleName ?? address ?? 'Smart lock');

  SharedLock toShared() => SharedLock(
    address: address,
    bleName: bleName,
    name: label.isEmpty ? null : label,
    adminKey: keys.adminKey,
    password: keys.password,
  );

  LockRecord copyWith({
    String? deviceId,
    String? address,
    String? bleName,
    String? label,
    LockKeys? keys,
    List<String>? cards,
  }) => LockRecord(
    id: id,
    deviceId: deviceId ?? this.deviceId,
    address: address ?? this.address,
    bleName: bleName ?? this.bleName,
    label: label ?? this.label,
    keys: keys ?? this.keys,
    cards: cards ?? this.cards,
    addedAt: addedAt,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'deviceId': deviceId,
    'address': address,
    'bleName': bleName,
    'label': label,
    'adminKey': hexEncode(keys.adminKey),
    'password': hexEncode(keys.password),
    'cards': cards,
    'addedAt': addedAt.millisecondsSinceEpoch,
  };

  factory LockRecord.fromJson(Map<String, Object?> json) => LockRecord(
    id: json['id'] as String,
    deviceId: json['deviceId'] as String?,
    address: json['address'] as String?,
    bleName: json['bleName'] as String?,
    label: json['label'] as String? ?? '',
    keys: LockKeys(
      adminKey: hexDecode(json['adminKey'] as String),
      password: normalizePassword(hexDecode(json['password'] as String)),
    ),
    cards: [for (final c in (json['cards'] as List? ?? const [])) '$c'],
    addedAt: DateTime.fromMillisecondsSinceEpoch(
      (json['addedAt'] as num?)?.toInt() ?? 0,
    ),
  );

  /// Repository id for a lock described by whatever identity we have.
  static String idFor({String? address, String? bleName, String? deviceId}) {
    if (address != null && address.isNotEmpty) return address.toUpperCase();
    if (bleName != null && bleName.isNotEmpty) return 'name:$bleName';
    if (deviceId != null && deviceId.isNotEmpty) return 'dev:$deviceId';
    throw ArgumentError('a lock needs an address, BLE name or device id');
  }
}

/// One raw activity-log page retained in the vault, so a future
/// decoder can process it even after the lock has cleared its queue.
class StoredRawLogPage {
  const StoredRawLogPage({
    required this.downloadedAt,
    required this.data,
    this.source = 'lock',
    this.removeIdStart,
    this.removeIdEnd,
  });

  final DateTime downloadedAt;
  final Uint8List data;
  final String source;

  /// Entry-id range the lock reported for this page, when present.
  final int? removeIdStart;
  final int? removeIdEnd;

  Map<String, Object?> toJson() => {
    'downloadedAt': downloadedAt.millisecondsSinceEpoch,
    'data': base64.encode(data),
    'source': source,
    if (removeIdStart != null) 'removeIdStart': removeIdStart,
    if (removeIdEnd != null) 'removeIdEnd': removeIdEnd,
  };

  factory StoredRawLogPage.fromJson(Map<String, Object?> json) {
    return StoredRawLogPage(
      downloadedAt: DateTime.fromMillisecondsSinceEpoch(
        (json['downloadedAt'] as num?)?.toInt() ?? 0,
      ),
      data: base64.decode(json['data'] as String? ?? ''),
      source: json['source'] as String? ?? 'lock',
      removeIdStart: (json['removeIdStart'] as num?)?.toInt(),
      removeIdEnd: (json['removeIdEnd'] as num?)?.toInt(),
    );
  }
}

/// Parses credentials typed or pasted by the user in hex form.
/// Separators are ignored. The admin key must be exactly 16 bytes;
/// the password is normalized for compatibility with older stored
/// pairing blobs and must not end up empty.
LockKeys parseManualCredentials({
  required String adminKeyHex,
  required String passwordHex,
}) {
  final Uint8List adminKey;
  try {
    adminKey = hexDecodeLenient(adminKeyHex);
  } on FormatException {
    throw const FormatException('Admin key must be valid hex.');
  }
  if (adminKey.length != 16) {
    throw const FormatException(
      'Admin key must be 32 hex characters (16 bytes).',
    );
  }

  final Uint8List passwordInput;
  try {
    passwordInput = hexDecodeLenient(passwordHex);
  } on FormatException {
    throw const FormatException('Password must be valid hex.');
  }
  final password = normalizePassword(passwordInput);
  if (password.isEmpty) {
    throw const FormatException('Password must not be empty.');
  }
  return LockKeys(
    adminKey: Uint8List.fromList(adminKey),
    password: Uint8List.fromList(password),
  );
}

/// All locks, persisted as one JSON document inside the platform vault
/// (AES-256-GCM Keystore on Android, device-only Keychain on iOS), so
/// admin keys are encrypted at rest and never leave the phone in a
/// backup.
class LockRepository extends ChangeNotifier {
  LockRepository(this._vault);

  final VaultStore _vault;
  static const _locksKey = 'locks.v1';

  final _locks = <String, LockRecord>{};
  bool _loaded = false;

  List<LockRecord> get locks =>
      _locks.values.toList()..sort((a, b) => a.addedAt.compareTo(b.addedAt));
  bool get loaded => _loaded;

  LockRecord? byId(String id) => _locks[id];

  /// The record a scanned device belongs to, if paired/imported
  /// before. Exact hardware/platform identifiers win over the
  /// advertised name, which is not guaranteed unique.
  LockRecord? match({String? deviceId, String? address, String? bleName}) {
    if (address != null && address.isNotEmpty) {
      final normalized = address.toUpperCase();
      for (final lock in _locks.values) {
        if (lock.address == normalized) return lock;
      }
    }
    if (deviceId != null && deviceId.isNotEmpty) {
      for (final lock in _locks.values) {
        if (lock.deviceId == deviceId) return lock;
      }
    }
    if (bleName != null && bleName.isNotEmpty) {
      for (final lock in _locks.values) {
        if (lock.bleName == bleName) return lock;
      }
    }
    return null;
  }

  /// Imported locks that could belong to a newly discovered device.
  ///
  /// Older version-1 share tokens may carry only a MAC address. That is
  /// enough on Android, but Web Bluetooth and iOS expose neither that
  /// MAC nor a way to connect by it. Such records have no BLE name yet,
  /// so the UI can offer to link one after the user deliberately picks
  /// the physical lock from discovery. An exact [match] always wins and
  /// yields no candidates.
  List<LockRecord> linkCandidates({
    required String deviceId,
    String? address,
    String? bleName,
  }) {
    if (match(deviceId: deviceId, address: address, bleName: bleName) != null) {
      return const [];
    }
    return locks
        .where(
          (lock) =>
              (lock.bleName == null || lock.bleName!.isEmpty) &&
              lock.deviceId != deviceId,
        )
        .toList(growable: false);
  }

  /// Binds an imported record to the physical device the user just
  /// discovered/picked, learning its current platform connect ID and
  /// advertised BLE name without changing the stable record id, saved
  /// address, keys, label or local card list.
  Future<LockRecord> linkDiscoveredLock({
    required String lockId,
    required String deviceId,
    required String bleName,
    String? address,
  }) async {
    if (deviceId.isEmpty) {
      throw ArgumentError.value(deviceId, 'deviceId', 'must not be empty');
    }
    final record = byId(lockId);
    if (record == null) {
      throw StateError('lock record not found: $lockId');
    }
    final linked = record.copyWith(
      deviceId: deviceId,
      bleName: bleName.isEmpty ? record.bleName : bleName,
      address: address?.toUpperCase() ?? record.address,
    );
    await upsert(linked);
    return linked;
  }

  Future<void> load() async {
    final raw = await _vault.read(_locksKey);
    if (raw != null && raw.isNotEmpty) {
      final list = jsonDecode(raw) as List;
      for (final e in list) {
        final record = LockRecord.fromJson((e as Map).cast<String, Object?>());
        _locks[record.id] = record;
      }
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> upsert(LockRecord record) async {
    _locks[record.id] = record;
    await _persist();
    notifyListeners();
  }

  Future<void> remove(String id) async {
    _locks.remove(id);
    await _persist();
    await _vault.delete(_rawLogKey(id));
    notifyListeners();
  }

  static String _rawLogKey(String lockId) => 'activity-logs.v1.$lockId';

  Future<List<StoredRawLogPage>> loadRawLogPages(String lockId) async {
    final raw = await _vault.read(_rawLogKey(lockId));
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return List.unmodifiable([
        for (final item in decoded)
          if (item is Map)
            StoredRawLogPage.fromJson(item.cast<String, Object?>()),
      ]);
    } on FormatException {
      return const [];
    }
  }

  /// Appends non-empty pages, de-duplicated by exact bytes, keeping
  /// at most the newest 100 archived pages for this lock.
  Future<List<StoredRawLogPage>> appendRawLogPages(
    String lockId,
    Iterable<Uint8List> pages, {
    String source = 'lock',
    DateTime? downloadedAt,
  }) => appendDownloadedLogPages(
    lockId,
    [
      for (final page in pages)
        (data: page, removeIdStart: null, removeIdEnd: null),
    ],
    source: source,
    downloadedAt: downloadedAt,
  );

  /// Like [appendRawLogPages], but keeps each page's entry-id range.
  /// When identical bytes were archived earlier without a range, the
  /// range learned now is filled in instead of keeping a duplicate.
  Future<List<StoredRawLogPage>> appendDownloadedLogPages(
    String lockId,
    Iterable<({Uint8List data, int? removeIdStart, int? removeIdEnd})> pages, {
    String source = 'lock',
    DateTime? downloadedAt,
  }) async {
    final existing = await loadRawLogPages(lockId);
    final merged = [...existing];
    final indexByBytes = {
      for (var i = 0; i < merged.length; i++)
        base64.encode(merged[i].data): i,
    };
    final stamp = downloadedAt ?? DateTime.now();
    for (final page in pages) {
      if (page.data.isEmpty) continue;
      final key = base64.encode(page.data);
      final knownIndex = indexByBytes[key];
      if (knownIndex != null) {
        final old = merged[knownIndex];
        if (old.removeIdStart == null && page.removeIdStart != null) {
          merged[knownIndex] = StoredRawLogPage(
            downloadedAt: old.downloadedAt,
            data: old.data,
            source: old.source,
            removeIdStart: page.removeIdStart,
            removeIdEnd: page.removeIdEnd,
          );
        }
        continue;
      }
      indexByBytes[key] = merged.length;
      merged.add(
        StoredRawLogPage(
          downloadedAt: stamp,
          data: Uint8List.fromList(page.data),
          source: source,
          removeIdStart: page.removeIdStart,
          removeIdEnd: page.removeIdEnd,
        ),
      );
    }
    final trimmed = merged.length > 100
        ? merged.sublist(merged.length - 100)
        : merged;
    await _vault.write(
      _rawLogKey(lockId),
      jsonEncode([for (final page in trimmed) page.toJson()]),
    );
    return List.unmodifiable(trimmed);
  }

  Future<void> clearRawLogPages(String lockId) =>
      _vault.delete(_rawLogKey(lockId));

  /// Existing record that [importShared] would overwrite with
  /// different credentials, or null when the import is new or carries
  /// exactly the same admin key and normalized password.
  LockRecord? conflictingImport(SharedLock shared) {
    final existing = match(address: shared.address, bleName: shared.bleName);
    if (existing == null) return null;
    final sameKey = listEquals(existing.keys.adminKey, shared.adminKey);
    final samePassword = listEquals(
      normalizePassword(existing.keys.password),
      normalizePassword(shared.password),
    );
    return sameKey && samePassword ? null : existing;
  }

  /// Imports decrypted/shared keys as a new (or refreshed) record.
  Future<LockRecord> importShared(SharedLock shared) async {
    final existing = match(address: shared.address, bleName: shared.bleName);
    final record = LockRecord(
      id:
          existing?.id ??
          LockRecord.idFor(address: shared.address, bleName: shared.bleName),
      deviceId: existing?.deviceId ?? shared.address,
      address: shared.address?.toUpperCase() ?? existing?.address,
      bleName: shared.bleName ?? existing?.bleName,
      label: shared.name ?? existing?.label ?? '',
      keys: LockKeys(
        adminKey: Uint8List.fromList(shared.adminKey),
        password: Uint8List.fromList(shared.password),
      ),
      cards: existing?.cards ?? const [],
      addedAt: existing?.addedAt ?? DateTime.now(),
    );
    await upsert(record);
    return record;
  }

  /// Saves credentials entered manually for a lock the user selected,
  /// or replaces the keys of [lockId] when editing an existing record.
  /// Missing identity fields keep the values already saved.
  Future<LockRecord> saveManualCredentials({
    required LockKeys keys,
    String? lockId,
    String? deviceId,
    String? address,
    String? bleName,
    String? label,
  }) async {
    if (keys.adminKey.length != 16) {
      throw ArgumentError.value(keys.adminKey.length, 'adminKey');
    }
    final password = normalizePassword(keys.password);
    if (password.isEmpty) {
      throw ArgumentError.value('<hidden>', 'password', 'empty');
    }

    final existing = lockId != null
        ? byId(lockId)
        : match(deviceId: deviceId, address: address, bleName: bleName);
    if (lockId != null && existing == null) {
      throw StateError('lock record not found: $lockId');
    }

    final normalizedAddress = address?.toUpperCase() ?? existing?.address;
    final effectiveBleName = (bleName != null && bleName.isNotEmpty)
        ? bleName
        : existing?.bleName;
    final record = LockRecord(
      id:
          existing?.id ??
          LockRecord.idFor(
            address: normalizedAddress,
            bleName: effectiveBleName,
            deviceId: deviceId,
          ),
      deviceId: deviceId ?? existing?.deviceId,
      address: normalizedAddress,
      bleName: effectiveBleName,
      label: (label != null && label.isNotEmpty)
          ? label
          : (existing?.label ?? ''),
      keys: LockKeys(
        adminKey: Uint8List.fromList(keys.adminKey),
        password: Uint8List.fromList(password),
      ),
      cards: existing?.cards ?? const [],
      addedAt: existing?.addedAt ?? DateTime.now(),
    );
    await upsert(record);
    return record;
  }

  Future<void> _persist() => _vault.write(
    _locksKey,
    jsonEncode([for (final lock in locks) lock.toJson()]),
  );
}
