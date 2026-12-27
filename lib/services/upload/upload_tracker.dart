import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:logging/logging.dart';

/// One upload record: when it was uploaded (ms since epoch) and its byte size.
///
/// Records migrated from the legacy List format (`["assetId", ...]`) have
/// `timestamp = 0` (unknown) - they are preserved for deduplication but
/// excluded from the activity chart and never pruned by age.
class _UploadRecord {
  final int timestamp;
  final int size;
  final String? fileId;

  /// True only when the upload passed post-upload HEAD/readback verification.
  /// Legacy records loaded without `v` stay false so they are never treated
  /// as safe to release.
  final bool verified;

  /// True while the cloud copy sits in the 30-day recycle bin. Trashed
  /// backups remain linked for timeline display but are never eligible for
  /// local release until restored.
  final bool trashed;

  const _UploadRecord(
    this.timestamp,
    this.size, {
    this.fileId,
    this.verified = false,
    this.trashed = false,
  });

  Map<String, dynamic> toJson() => {
        't': timestamp,
        's': size,
        if (fileId != null) 'f': fileId,
        if (verified) 'v': true,
        if (trashed) 'tr': true,
      };

  factory _UploadRecord.fromJson(Map<String, dynamic> json) => _UploadRecord(
        (json['t'] as num?)?.toInt() ?? 0,
        (json['s'] as num?)?.toInt() ?? 0,
        fileId: _fileId(json['f']),
        verified: json['v'] == true,
        trashed: json['tr'] == true,
      );

  static String? _fileId(Object? value) =>
      value is String && value.isNotEmpty ? value : null;
}

/// Tracks uploaded files by asset ID with upload timestamp + byte size.
///
/// Storage format (Keychain `upload_records`):
/// ```
/// { "assetId": {"t": 1700000000000, "s": 2048576, "f": "contentHash"}, ... }
/// ```
/// Migrates from the prior List format `["assetId", ...]` and the original
/// Map format `{assetId: timestamp}` on load.
///
/// Capacity: prunes plain records older than 180 days and caps total records
/// at [_maxRecords] (oldest dropped first) to bound Keychain size. Records
/// that carry a content file id stay for timeline dedupe until capped.
class UploadTracker {
  final Logger _log = Logger('UploadTracker');
  final FlutterSecureStorage _storage;
  static const _key = 'upload_records';
  static const _maxRecords = 10000;
  static const _pruneAge = Duration(days: 180);

  UploadTracker({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  Map<String, _UploadRecord> _records = {};
  bool _loaded = false;
  bool _dirty = false;
  Future<void>? _loadFuture;

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    if (_loadFuture != null) {
      await _loadFuture;
      return;
    }
    _loadFuture = _doLoad();
    await _loadFuture;
    _loadFuture = null;
  }

  Future<void> _doLoad() async {
    final json = await _storage.read(key: _key);
    if (json != null) {
      final decoded = jsonDecode(json);
      if (decoded is Map) {
        // Current format: {"assetId": {"t": ms, "s": bytes}}
        // Also handles legacy {"assetId": timestamp} (int) by treating the
        // value as the timestamp.
        _records = {
          for (final entry in decoded.entries)
            entry.key as String: _recordFromDynamic(entry.value),
        };
      } else if (decoded is List) {
        // Prior format: ["assetId1", "assetId2"] -> timestamp unknown (0).
        _records = {
          for (final id in decoded.cast<String>())
            id: const _UploadRecord(0, 0),
        };
        _dirty = true; // Re-save in current format.
        _log.info('Migrated ${_records.length} records from List format');
      }
    }
    final before = _records.length;
    _prune();
    if (_records.length != before) _dirty = true;
    _loaded = true;
    _log.info('Loaded ${_records.length} upload records from Keychain'
        ' (pruned ${before - _records.length})');
  }

  static _UploadRecord _recordFromDynamic(dynamic value) {
    if (value is Map) {
      return _UploadRecord.fromJson(Map<String, dynamic>.from(value));
    }
    if (value is num) {
      // Legacy {"assetId": timestamp} format.
      return _UploadRecord(value.toInt(), 0);
    }
    return const _UploadRecord(0, 0);
  }

  /// Drop plain records older than [_pruneAge] (excluding timestamp=0
  /// unknowns and records linked to a content file id) and cap total at
  /// [_maxRecords] by dropping the oldest remaining.
  void _prune() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cutoff = now - _pruneAge.inMilliseconds;
    _records.removeWhere(
      (_, r) => r.fileId == null && r.timestamp > 0 && r.timestamp < cutoff,
    );
    if (_records.length > _maxRecords) {
      final sorted = _records.entries.toList()
        ..sort((a, b) => a.value.timestamp.compareTo(b.value.timestamp));
      final excess = _records.length - _maxRecords;
      for (var i = 0; i < excess; i++) {
        _records.remove(sorted[i].key);
      }
    }
  }

  /// Persist to Keychain. Call after batch operations.
  Future<void> save() async {
    if (!_dirty) return;
    final encoded = jsonEncode({
      for (final entry in _records.entries) entry.key: entry.value.toJson(),
    });
    await _storage.write(key: _key, value: encoded);
    _dirty = false;
    _log.info('Saved ${_records.length} upload records');
  }

  /// Fast check by asset ID.
  Future<bool> isUploaded(String assetId) async {
    await _ensureLoaded();
    return _records.containsKey(assetId);
  }

  /// Mark asset as uploaded with optional byte size and content file id.
  /// Does NOT persist immediately - call [save] after a batch.
  ///
  /// [verified] defaults to false (fail-closed); callers must pass true only
  /// after post-upload verification succeeds.
  Future<void> markUploaded(
    String assetId, {
    int? sizeBytes,
    String? fileId,
    bool verified = false,
  }) async {
    await _ensureLoaded();
    final ts = DateTime.now().millisecondsSinceEpoch;
    final existing = _records[assetId];
    final size = sizeBytes ?? existing?.size ?? 0;
    final nextFileId =
        fileId != null && fileId.isNotEmpty ? fileId : existing?.fileId;
    _records[assetId] = _UploadRecord(
      ts,
      size,
      fileId: nextFileId,
      verified: verified,
    );
    _dirty = true;
  }

  /// Attaches a content file id to an existing upload record without changing
  /// its original timestamp (or creates a record when missing). Used when an
  /// upload is skipped because the object already exists remotely.
  ///
  /// [verified] defaults to false and always reflects the latest check.
  Future<void> markLinked(
    String assetId, {
    required String fileId,
    int? sizeBytes,
    bool verified = false,
  }) async {
    await _ensureLoaded();
    final existing = _records[assetId];
    final ts = existing?.timestamp ?? DateTime.now().millisecondsSinceEpoch;
    final size = sizeBytes ?? existing?.size ?? 0;
    final nextFileId = fileId.isNotEmpty ? fileId : existing?.fileId;
    _records[assetId] = _UploadRecord(
      ts,
      size,
      fileId: nextFileId,
      verified: verified,
    );
    _dirty = true;
  }

  Future<int> get uploadedCount async {
    await _ensureLoaded();
    return _records.length;
  }

  /// Active (non-trashed) uploaded asset ids, used for timeline status.
  Future<Set<String>> get uploadedAssetIds async {
    await _ensureLoaded();
    return {
      for (final entry in _records.entries)
        if (!entry.value.trashed) entry.key,
    };
  }

  /// Asset ids whose active backup passed post-upload verification. Only
  /// these are eligible for local-original release or automatic cleanup.
  Future<Set<String>> get verifiedAssetIds async {
    await _ensureLoaded();
    return {
      for (final entry in _records.entries)
        if (entry.value.verified && !entry.value.trashed) entry.key,
    };
  }

  /// Unverified active records that already have a content file id. Backup
  /// re-checks these remotely so pre-verification records can become
  /// verified without re-uploading.
  Future<Set<String>> get unverifiedAssetIdsWithFileId async {
    await _ensureLoaded();
    return {
      for (final entry in _records.entries)
        if (!entry.value.verified &&
            !entry.value.trashed &&
            entry.value.fileId != null)
          entry.key,
    };
  }

  /// Uploaded content file ids keyed by asset ID, for matching local photos
  /// with cloud thumbnails. Legacy and trashed records are omitted.
  Future<Map<String, String>> get uploadedFileIdsByAssetId async {
    await _ensureLoaded();
    final result = <String, String>{};
    for (final entry in _records.entries) {
      final fileId = entry.value.fileId;
      if (fileId != null && !entry.value.trashed) {
        result[entry.key] = fileId;
      }
    }
    return result;
  }

  /// Uploaded asset ids that still lack a content file id (legacy records).
  Future<Set<String>> get uploadedAssetIdsWithoutFileId async {
    await _ensureLoaded();
    return {
      for (final entry in _records.entries)
        if (entry.value.fileId == null && !entry.value.trashed) entry.key,
    };
  }

  /// Backfills content file ids on existing records that lack one, without
  /// changing their upload timestamps or sizes. Existing file ids are never
  /// overwritten because thumbnail records can be stale. Returns true when
  /// anything changed.
  Future<bool> attachFileIds(Map<String, String> fileIdsByAssetId) async {
    await _ensureLoaded();
    var changed = false;
    for (final entry in fileIdsByAssetId.entries) {
      final fileId = entry.value;
      if (fileId.isEmpty) continue;
      final existing = _records[entry.key];
      if (existing == null || existing.fileId != null) continue;
      _records[entry.key] = _UploadRecord(
        existing.timestamp,
        existing.size,
        fileId: fileId,
        verified: existing.verified,
        trashed: existing.trashed,
      );
      _dirty = true;
      changed = true;
    }
    if (changed) await save();
    return changed;
  }

  /// Marks records matching [fileIds] as trashed: their cloud copy is in the
  /// recycle bin, so they stop counting as verified/active backups while
  /// remaining linked for timeline display.
  Future<int> markTrashedByFileIds(Iterable<String> fileIds) async {
    await _ensureLoaded();
    final targets = fileIds.where((id) => id.isNotEmpty).toSet();
    if (targets.isEmpty) return 0;
    var changed = 0;
    for (final entry in _records.entries.toList()) {
      final record = entry.value;
      if (record.fileId == null || !targets.contains(record.fileId)) continue;
      if (record.trashed && !record.verified) continue;
      _records[entry.key] = _UploadRecord(
        record.timestamp,
        record.size,
        fileId: record.fileId,
        verified: false,
        trashed: true,
      );
      _dirty = true;
      changed++;
    }
    if (changed > 0) await save();
    return changed;
  }

  /// Clears verified flags after switching to a different S3 target so old
  /// backup proof cannot authorize local deletion in the new bucket.
  Future<int> downgradeAllVerified() async {
    await _ensureLoaded();
    var changed = 0;
    for (final entry in _records.entries.toList()) {
      final record = entry.value;
      if (!record.verified) continue;
      _records[entry.key] = _UploadRecord(
        record.timestamp,
        record.size,
        fileId: record.fileId,
        trashed: record.trashed,
      );
      _dirty = true;
      changed++;
    }
    if (changed > 0) await save();
    return changed;
  }

  /// Restores records matching [fileIds] after they leave the recycle bin.
  Future<int> markRestoredByFileIds(Iterable<String> fileIds) async {
    await _ensureLoaded();
    final targets = fileIds.where((id) => id.isNotEmpty).toSet();
    if (targets.isEmpty) return 0;
    var changed = 0;
    for (final entry in _records.entries.toList()) {
      final record = entry.value;
      if (record.fileId == null || !targets.contains(record.fileId)) continue;
      if (!record.trashed) continue;
      _records[entry.key] = _UploadRecord(
        record.timestamp,
        record.size,
        fileId: record.fileId,
        verified: true,
      );
      _dirty = true;
      changed++;
    }
    if (changed > 0) await save();
    return changed;
  }

  /// Removes records whose content file id was deleted from the cloud, so
  /// the local photo returns to 仅本地 and is picked up by the next backup.
  Future<int> removeByFileIds(Iterable<String> fileIds) async {
    await _ensureLoaded();
    final targets = fileIds.where((id) => id.isNotEmpty).toSet();
    if (targets.isEmpty) return 0;
    final assetIds = <String>[
      for (final entry in _records.entries)
        if (targets.contains(entry.value.fileId)) entry.key,
    ];
    if (assetIds.isEmpty) return 0;
    for (final assetId in assetIds) {
      _records.remove(assetId);
    }
    _dirty = true;
    await save();
    return assetIds.length;
  }

  /// Total bytes across all tracked uploads (0 for migrated records without size).
  Future<int> get totalBytes async {
    await _ensureLoaded();
    var sum = 0;
    for (final r in _records.values) {
      sum += r.size;
    }
    return sum;
  }

  /// Upload counts per day for the last [days] days.
  ///
  /// Returns a list of length [days] where index 0 is the oldest day
  /// (`today - days + 1`) and the last index is today. Records with an
  /// unknown timestamp (migrated, `t = 0`) are excluded from the chart.
  Future<List<int>> countsPerDay(int days) async {
    await _ensureLoaded();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final counts = List<int>.filled(days, 0);
    for (final r in _records.values) {
      if (r.timestamp <= 0) continue;
      final date = DateTime.fromMillisecondsSinceEpoch(r.timestamp);
      final day = DateTime(date.year, date.month, date.day);
      final diff = today.difference(day).inDays;
      if (diff >= 0 && diff < days) {
        counts[days - 1 - diff]++;
      }
    }
    return counts;
  }

  Future<void> remove(String assetId) async {
    await _ensureLoaded();
    _records.remove(assetId);
    await save();
  }

  /// Clear all upload records - triggers full re-upload on next backup.
  Future<void> clear() async {
    _records = {};
    _dirty = true;
    await save();
    _log.info('Upload records cleared');
  }
}
