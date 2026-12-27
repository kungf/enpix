import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';

import 'package:enpix/services/upload/media_formats.dart';

/// Dedicated app-cache subdirectory for decrypted temporary media.
const String kDecryptedTempDirName = 'enpix_decrypted';

/// Owns plaintext temp files written for video playback or photo-library
/// saving, so every caller shares one cleanup path.
///
/// Files live in a dedicated subdirectory with random names and are deleted
/// after use. [purgeAll] sweeps leftovers from crashes or force-kills and is
/// called on startup and whenever the encryption session is cleared.
class DecryptedMediaTempStore {
  DecryptedMediaTempStore({
    Future<Directory> Function()? rootProvider,
    Random? random,
    DateTime Function()? now,
  })  : _rootProvider = rootProvider ?? getTemporaryDirectory,
        _random = random ?? Random.secure(),
        _now = now ?? DateTime.now;

  static final Logger _log = Logger('DecryptedMediaTempStore');
  static final RegExp _legacyTempName =
      RegExp(r'^enpix_(view_)?\d+\.[A-Za-z0-9]{1,5}$');

  final Future<Directory> Function() _rootProvider;
  final Random _random;
  final DateTime Function() _now;

  /// Writes [bytes] to a new random file with a sanitized media extension.
  Future<File> write(
    Uint8List bytes, {
    String? fileName,
    String? mimeType,
    bool isVideo = false,
  }) async {
    final dir = await _directory();
    final ext = extensionForMedia(
      fileName: fileName,
      mimeType: mimeType,
      isVideo: isVideo,
    );
    final file = File('${dir.path}/${_randomHex(16)}.$ext');
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  /// Best-effort delete of a previously written temp file.
  Future<void> delete(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on Exception catch (e) {
      _log.warning('Temp media delete failed: ${file.path} — $e');
    }
  }

  /// Removes every leftover decrypted temp file (startup / session clear).
  Future<int> purgeAll() async {
    var removed = await _purgeFiles((_) => true);
    try {
      final root = await _rootProvider();
      removed += await _purgeLegacyFiles(root);
    } on Exception catch (e) {
      _log.fine('Legacy temp purge skipped: $e');
    }
    return removed;
  }

  /// Removes only temp files last modified before [maxAge] ago.
  Future<int> purgeOlderThan(Duration maxAge) {
    final cutoff = _now().subtract(maxAge);
    return _purgeFiles((modified) => modified.isBefore(cutoff));
  }

  Future<Directory> _directory() async {
    final root = await _rootProvider();
    final dir = Directory('${root.path}/$kDecryptedTempDirName');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<int> _purgeFiles(bool Function(DateTime modified) shouldDelete) async {
    final Directory dir;
    try {
      dir = await _directory();
    } on Exception catch (e) {
      _log.fine('Temp media directory unavailable: $e');
      return 0;
    }
    var removed = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        try {
          final stat = await entity.stat();
          if (!shouldDelete(stat.modified)) continue;
          await entity.delete();
          removed++;
        } on Exception catch (e) {
          _log.warning('Temp media purge failed: ${entity.path} — $e');
        }
      }
    } on Exception catch (e) {
      _log.warning('Temp media purge failed: $e');
    }
    return removed;
  }

  Future<int> _purgeLegacyFiles(Directory root) async {
    var removed = 0;
    try {
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (!_legacyTempName.hasMatch(name)) continue;
        try {
          await entity.delete();
          removed++;
        } on Exception catch (e) {
          _log.warning('Legacy temp purge failed: ${entity.path} — $e');
        }
      }
    } on Exception catch (e) {
      _log.fine('Legacy temp sweep skipped: $e');
    }
    return removed;
  }

  String _randomHex(int bytes) {
    final buffer = StringBuffer();
    for (var i = 0; i < bytes; i++) {
      buffer.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }
}
