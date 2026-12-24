import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants/app_constants.dart';
import 'thumbnail_record.dart';
import 'thumbnail_store.dart';

/// File-backed cache for decrypted cloud thumbnails.
///
/// Layout under `getApplicationCacheDirectory()/cloud_thumbnails/`:
/// - `<sha256(fileId)>.jpg` — plaintext JPEG
/// - `index.json` — metadata index, written atomically
///
/// The app cache directory (not temp, not app support) is deliberate: it
/// survives restarts, is excluded from iCloud backup on iOS, and is allowed
/// to be purged by the OS under storage pressure — every entry is rebuildable.
class FileThumbnailStore implements ThumbnailStore {
  FileThumbnailStore({
    Directory? root,
    DateTime Function()? now,
    int? maxBytes,
  })  : _injectedRoot = root,
        _now = now ?? DateTime.now,
        _maxBytes = maxBytes ?? _defaultMaxBytes;

  static final int _defaultMaxBytes =
      (AppConstants.defaultCacheMaxSizeGb * 1024 * 1024 * 1024).round();
  static const double _evictTargetRatio = 0.8;
  static const Duration _accessFlushInterval = Duration(seconds: 30);
  static const Duration _persistDelay = Duration(seconds: 2);
  static const String _indexFileName = 'index.json';
  static const int _indexVersion = 2;
  static final RegExp _validFileId = RegExp(r'^[A-Za-z0-9_=-]{1,200}$');

  final Logger _log = Logger('FileThumbnailStore');
  final Directory? _injectedRoot;
  final DateTime Function() _now;
  final int _maxBytes;

  Directory? _dir;
  final Map<String, ThumbnailRecord> _entries = {};
  int _totalBytes = 0;
  Future<void>? _loading;
  Future<void> _writeQueue = Future<void>.value();
  Future<void> _mutationTail = Future<void>.value();
  int _lastAccessFlushMs = 0;
  bool _legacyCleaned = false;
  Timer? _flushTimer;
  bool _dirty = false;

  /// Stable, filesystem-safe blob name. Hashing avoids case-insensitive
  /// filesystem collisions and any path traversal through a corrupt index.
  static String blobNameFor(String fileId) =>
      '${sha256.convert(utf8.encode(fileId))}.jpg';

  /// Metadata for [fileId], or null when it is not cached.
  Future<ThumbnailRecord?> metadata(String fileId) async {
    if (!_validFileId.hasMatch(fileId)) return null;
    await _ensureLoaded();
    return _entries[fileId];
  }

  /// Total size of cached JPEGs in bytes.
  @override
  Future<int> sizeInBytes() async {
    await _ensureLoaded();
    return _totalBytes;
  }

  /// Every cached record (read-only snapshot).
  @override
  Future<List<ThumbnailRecord>> records() async {
    await _ensureLoaded();
    return List<ThumbnailRecord>.unmodifiable(_entries.values);
  }

  /// Waits for pending index writes to finish.
  @override
  Future<void> flush() async {
    await _ensureLoaded();
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_dirty) {
      await _persist();
    } else {
      await _writeQueue;
    }
  }

  @override
  Future<Uint8List?> load(String fileId) async {
    if (!_validFileId.hasMatch(fileId)) return null;
    await _ensureLoaded();

    final entry = _entries[fileId];
    if (entry == null) return null;

    final dir = await _ensureDir();
    final blob = File(_blobPath(dir, fileId));
    final Uint8List bytes;
    try {
      bytes = await blob.readAsBytes();
    } on FileSystemException catch (e) {
      _log.warning('Cached thumbnail unreadable ($fileId): $e');
      await _removeEntry(fileId);
      await _persist();
      return null;
    }

    if (!_isJpeg(bytes)) {
      _log.warning('Cached thumbnail is not a JPEG ($fileId) — evicting');
      await _removeEntry(fileId);
      await _persist();
      return null;
    }

    final nowMs = _now().millisecondsSinceEpoch;
    final current = _entries[fileId];
    if (current != null) {
      _entries[fileId] = current.copyWith(lastAccessedAtMs: nowMs);
      if (nowMs - _lastAccessFlushMs >= _accessFlushInterval.inMilliseconds) {
        _lastAccessFlushMs = nowMs;
        _schedulePersist();
      }
    }
    return bytes;
  }

  @override
  Future<void> save(ThumbnailRecord record, Uint8List jpeg) {
    _validateFileId(record.fileId);
    if (!_isJpeg(jpeg)) {
      throw ArgumentError.value(record.fileId, 'jpeg', 'Not a JPEG');
    }
    return _runMutation(() async {
      await _ensureLoaded();
      final dir = await _ensureDir();
      final blob = File(_blobPath(dir, record.fileId));
      final temp = File('${blob.path}.part');
      await temp.writeAsBytes(jpeg, flush: true);
      await temp.rename(blob.path);

      final nowMs = _now().millisecondsSinceEpoch;
      final existing = _entries[record.fileId];
      final merged = (existing ?? record).mergedWith(record).copyWith(
            thumbnailSize: jpeg.length,
            cachedAtMs: nowMs,
            lastAccessedAtMs: nowMs,
          );
      _totalBytes += jpeg.length - (existing?.thumbnailSize ?? 0);
      _entries[record.fileId] = merged;
      await _evictIfNeeded(keep: record.fileId);
      _schedulePersist();
    });
  }

  @override
  Future<void> delete(String fileId) {
    if (!_validFileId.hasMatch(fileId)) return Future<void>.value();
    return _runMutation(() async {
      await _ensureLoaded();
      final existed = _entries.containsKey(fileId);
      await _removeEntry(fileId);
      if (existed) await _persist();
    });
  }

  @override
  Future<void> clear() {
    return _runMutation(() async {
      await _ensureLoaded();
      final dir = await _ensureDir();
      await _wipeDir(dir);
      await _persist();
    });
  }

  Future<Directory> _ensureDir() async {
    final cached = _dir;
    if (cached != null) return cached;

    final Directory base;
    final injected = _injectedRoot;
    if (injected != null) {
      base = injected;
    } else {
      final appCache = await getApplicationCacheDirectory();
      base = Directory(p.join(appCache.path, 'cloud_thumbnails'));
      await _cleanLegacyTempCache();
    }
    if (!base.existsSync()) {
      await base.create(recursive: true);
    }
    _dir = base;
    return base;
  }

  Future<void> _cleanLegacyTempCache() async {
    if (_legacyCleaned) return;
    _legacyCleaned = true;

    Future<void> removeLegacy(Directory base) async {
      final legacy = Directory(p.join(base.path, 'thumbnails'));
      if (!legacy.existsSync()) return;
      await legacy.delete(recursive: true);
      _log.info('Removed legacy thumbnail cache: ${legacy.path}');
    }

    try {
      await removeLegacy(await getTemporaryDirectory());
    } on Exception catch (e) {
      _log.warning('Legacy temp thumbnail cache cleanup failed: $e');
    }
    try {
      await removeLegacy(await getApplicationCacheDirectory());
    } on Exception catch (e) {
      _log.warning('Legacy cache thumbnail cleanup failed: $e');
    }
  }

  Future<void> _ensureLoaded() => _loading ??= _loadIndex();

  Future<void> _loadIndex() async {
    final dir = await _ensureDir();
    final indexFile = File(p.join(dir.path, _indexFileName));
    if (!indexFile.existsSync()) {
      await _pruneOrphans(dir);
      return;
    }

    try {
      final decoded = jsonDecode(await indexFile.readAsString());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('index root is not an object');
      }
      final rawEntries = decoded['entries'];
      if (rawEntries is! Map<String, dynamic>) {
        throw const FormatException('entries is not an object');
      }

      final loaded = <String, ThumbnailRecord>{};
      for (final entry in rawEntries.entries) {
        final value = entry.value;
        if (value is! Map<String, dynamic>) continue;
        final record = ThumbnailRecord.fromJson(value);
        if (record == null || record.fileId != entry.key) continue;
        if (!_validFileId.hasMatch(record.fileId)) continue;
        if (!File(_blobPath(dir, record.fileId)).existsSync()) continue;
        loaded[record.fileId] = record;
      }

      _entries
        ..clear()
        ..addAll(loaded);
      _totalBytes = loaded.values.fold<int>(
        0,
        (sum, record) => sum + record.thumbnailSize,
      );
      await _pruneOrphans(dir);
    } on FormatException catch (e) {
      _log.warning('Thumbnail index corrupt ($e) — rebuilding');
      await _wipeDir(dir);
    } on FileSystemException catch (e) {
      _log.warning('Thumbnail index unreadable ($e) — rebuilding');
      await _wipeDir(dir);
    }
  }

  Future<void> _pruneOrphans(Directory dir) async {
    final referenced = _entries.keys.map(blobNameFor).toSet();
    try {
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (name == _indexFileName) continue;
        final isBlob = name.endsWith('.jpg');
        final isTemp = name.endsWith('.tmp') || name.endsWith('.part');
        if (!isBlob && !isTemp) continue;
        if (isBlob && referenced.contains(name)) continue;
        try {
          await entity.delete();
        } on FileSystemException catch (e) {
          _log.warning('Orphan cleanup failed for ${entity.path}: $e');
        }
      }
    } on FileSystemException catch (e) {
      _log.warning('Thumbnail cache scan failed: $e');
    }
  }

  Future<void> _wipeDir(Directory dir) async {
    _entries.clear();
    _totalBytes = 0;
    try {
      if (dir.existsSync()) await dir.delete(recursive: true);
      await dir.create(recursive: true);
    } on FileSystemException catch (e) {
      _log.warning('Thumbnail cache wipe failed: $e');
    }
  }

  Future<void> _evictIfNeeded({required String keep}) async {
    if (_totalBytes <= _maxBytes) return;

    final target = (_maxBytes * _evictTargetRatio).round();
    final candidates =
        _entries.values.where((record) => record.fileId != keep).toList()
          ..sort((a, b) {
            final byAccess = a.lastAccessedAtMs.compareTo(b.lastAccessedAtMs);
            if (byAccess != 0) return byAccess;
            final byCached = a.cachedAtMs.compareTo(b.cachedAtMs);
            if (byCached != 0) return byCached;
            return a.fileId.compareTo(b.fileId);
          });

    var evicted = 0;
    for (final record in candidates) {
      if (_totalBytes <= target) break;
      await _removeEntry(record.fileId);
      evicted++;
    }
    if (evicted > 0) {
      _log.info('Evicted $evicted thumbnails (${_totalBytes}B remaining)');
    }
  }

  Future<void> _removeEntry(String fileId) async {
    final removed = _entries.remove(fileId);
    if (removed != null) {
      _totalBytes -= removed.thumbnailSize;
      if (_totalBytes < 0) _totalBytes = 0;
    }

    final dir = _dir;
    if (dir == null) return;
    final blob = File(_blobPath(dir, fileId));
    if (!blob.existsSync()) return;
    try {
      await blob.delete();
    } on FileSystemException catch (e) {
      _log.warning('Failed to delete cached thumbnail $fileId: $e');
    }
  }

  Future<void> _persist() {
    _flushTimer?.cancel();
    _flushTimer = null;
    final next = _writeQueue.then((_) => _writeIndex());
    _writeQueue = next.onError((Object e, StackTrace st) {
      _dirty = true;
      _log.warning('Thumbnail index write failed: $e', e, st);
    });
    return _writeQueue;
  }

  void _schedulePersist() {
    _dirty = true;
    if (_flushTimer != null) return;
    _flushTimer = Timer(_persistDelay, () {
      _flushTimer = null;
      unawaited(_persist());
    });
  }

  Future<void> _writeIndex() async {
    final dir = await _ensureDir();
    _dirty = false;
    final payload = jsonEncode({
      'version': _indexVersion,
      'totalBytes': _totalBytes,
      'entries': {
        for (final entry in _entries.entries) entry.key: entry.value.toJson(),
      },
    });
    final temp = File(p.join(dir.path, '$_indexFileName.tmp'));
    await temp.writeAsString(payload, flush: true);
    await temp.rename(p.join(dir.path, _indexFileName));
    if (_dirty) _schedulePersist();
  }

  Future<void> _runMutation(Future<void> Function() action) {
    final completer = Completer<void>();
    _mutationTail = _mutationTail.then((_) async {
      try {
        await action();
        if (!completer.isCompleted) completer.complete();
      } catch (e, st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  /// Cancels any pending debounce timer.
  void dispose() {
    _flushTimer?.cancel();
    _flushTimer = null;
  }

  void _validateFileId(String fileId) {
    if (!_validFileId.hasMatch(fileId)) {
      throw ArgumentError.value(
        fileId,
        'fileId',
        'Invalid thumbnail cache key',
      );
    }
  }

  String _blobPath(Directory dir, String fileId) =>
      p.join(dir.path, blobNameFor(fileId));

  static bool _isJpeg(Uint8List bytes) =>
      bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF;
}
