import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:logging/logging.dart';

import 'package:enpix/core/constants/app_constants.dart';
import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/core/utils/format_bytes.dart';
import 'package:enpix/core/utils/retry.dart';
import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/cache/thumbnail_store.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/crypto/media_key_envelope.dart';
import 'package:enpix/services/crypto/media_metadata.dart';
import 'package:enpix/services/storage/s3_service.dart';
import 'package:enpix/services/upload/media_formats.dart';

/// S3 user-metadata header names (lowercased, as returned by
/// [S3Service.headObject]).
const String kMetadataDek = 'x-amz-meta-dek';
const String kMetadataHash = 'x-amz-meta-hash';
const String kMetadataFilename = 'x-amz-meta-filename';
const String kMetadataMimeType = 'x-amz-meta-mimetype';
const String kMetadataIsVideo = 'x-amz-meta-isvideo';
const String kMetadataHasPreview = 'x-amz-meta-haspreview';

/// Attempts per cloud operation: 1 initial + 2 retries for transient errors.
const int kCloudMaxAttempts = 3;

/// Encrypted thumbnails are bounded JPEGs; reject suspiciously large ones.
const int kMaxThumbnailBytes = 8 * 1024 * 1024;

/// AES-GCM / Poly1305 tag + nonce overhead on encrypted objects.
const int _encryptionOverheadBytes = 64;

/// Thrown when a cloud object cannot be listed, decrypted, or verified.
class CloudMediaException implements Exception {
  const CloudMediaException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => 'CloudMediaException: $message';
}

/// Decrypted original plus the integrity result.
class CloudMediaContent {
  const CloudMediaContent({
    required this.bytes,
    required this.fileName,
    required this.hashVerified,
    this.mimeType,
    this.isVideo = false,
  });

  final Uint8List bytes;

  /// Original file name from object metadata, when present.
  final String? fileName;

  /// True when the stored BLAKE2b hash matched the decrypted bytes.
  /// False for legacy objects uploaded without a hash.
  final bool hashVerified;

  /// Media type from object metadata when available.
  final String? mimeType;

  /// True when object metadata marks this item as a video.
  final bool isVideo;
}

class CloudDeleteFailure {
  const CloudDeleteFailure({required this.media, required this.error});

  final CloudMedia media;
  final Object error;
}

class CloudDeleteReport {
  const CloudDeleteReport({required this.deleted, required this.failures});

  final int deleted;
  final List<CloudDeleteFailure> failures;

  bool get hasFailures => failures.isNotEmpty;
}

/// Seam for the cloud gallery so its controller can be tested without S3,
/// crypto, or a photo library.
abstract interface class CloudMediaGateway {
  Future<List<CloudMedia>> listThumbnails();
  Future<List<CloudMedia>> listCachedThumbnails();
  Future<Uint8List> loadThumbnail(CloudMedia media);
  Future<CloudMediaContent> fetchOriginal(CloudMedia media);
  Future<CloudDeleteReport> deleteAll(Iterable<CloudMedia> items);
}

/// Reads and deletes cloud objects for the cloud gallery.
///
/// Keeps the S3/crypto mechanics out of the widget layer so the listing,
/// decryption, hash verification, and delete flows are unit-testable.
class CloudMediaRepository implements CloudMediaGateway {
  CloudMediaRepository({
    required S3Service s3,
    required CryptoService crypto,
    required Uint8List? Function() sessionMasterKey,
    ThumbnailStore? store,
    int maxAttempts = kCloudMaxAttempts,
    Future<void> Function(Duration delay) sleep = _defaultSleep,
  })  : _s3 = s3,
        _crypto = crypto,
        _metadataCodec = MediaMetadataCodec(crypto),
        _sessionMasterKey = sessionMasterKey,
        _store = store,
        _maxAttempts = maxAttempts,
        _sleep = sleep;

  final Logger _log = Logger('CloudMediaRepository');

  final S3Service _s3;
  final CryptoService _crypto;
  final MediaMetadataCodec _metadataCodec;
  final Uint8List? Function() _sessionMasterKey;
  final ThumbnailStore? _store;
  final int _maxAttempts;
  final Future<void> Function(Duration delay) _sleep;

  /// Lists every backup thumbnail under `enpix/`, newest day first.
  ///
  /// Non-thumbnail objects and keys that do not match the layout are
  /// skipped rather than failing the whole listing.
  @override
  Future<List<CloudMedia>> listThumbnails() async {
    final objects = await _withRetry(() => _s3.listObjects('enpix/'));
    final cached = await _cachedRecordsByFileId();
    final items = <CloudMedia>[];
    for (final object in objects) {
      if (!object.key.contains('/$kThumbnailsSegment/')) continue;
      var media = CloudMedia.fromObject(object);
      if (media == null) continue;
      final record = cached[media.fileId];
      if (record != null && record.thumbnailKey == media.thumbnailKey) {
        media = media.copyWith(
          isVideo: record.isVideo || media.isVideo,
          mimeType: record.mimeType ?? media.mimeType,
        );
      }
      items.add(media);
    }
    _sortByNewest(items);
    _log.info('Listed ${items.length} cloud thumbnails');
    return List<CloudMedia>.unmodifiable(items);
  }

  Future<Map<String, ThumbnailRecord>> _cachedRecordsByFileId() async {
    final store = _store;
    if (store == null) return const <String, ThumbnailRecord>{};
    try {
      final records = await store.records();
      return {for (final record in records) record.fileId: record};
    } on Exception catch (e) {
      _log.warning('Reading cached thumbnail metadata failed: $e');
      return const <String, ThumbnailRecord>{};
    }
  }

  /// Lists every locally cached thumbnail from the metadata index, newest
  /// capture first — no S3 request needed.
  @override
  Future<List<CloudMedia>> listCachedThumbnails() async {
    final store = _store;
    if (store == null) return const <CloudMedia>[];
    final List<ThumbnailRecord> records;
    try {
      records = await store.records();
    } on Exception catch (e) {
      _log.warning('Reading cached thumbnail index failed: $e');
      return const <CloudMedia>[];
    }
    final items = <CloudMedia>[];
    for (final record in records) {
      final media = CloudMedia.fromRecord(record);
      if (media != null) items.add(media);
    }
    _sortByNewest(items);
    return List<CloudMedia>.unmodifiable(items);
  }

  static void _sortByNewest(List<CloudMedia> items) {
    items.sort((a, b) {
      final byDate = b.createdAt.compareTo(a.createdAt);
      return byDate != 0 ? byDate : b.fileId.compareTo(a.fileId);
    });
  }

  /// Returns a cached thumbnail when available, otherwise downloads and
  /// decrypts one, refreshing the local cache.
  @override
  Future<Uint8List> loadThumbnail(CloudMedia media) async {
    if (_sessionMasterKey() == null) {
      throw const CloudMediaException('会话已锁定，请先解锁');
    }

    Uint8List? cached;
    try {
      cached = await _store?.load(media.fileId);
    } on Exception catch (e) {
      _log.warning('Thumbnail cache read failed: ${media.fileId} — $e');
    }
    if (cached != null) {
      _log.fine('Thumbnail cache hit: ${media.fileId}');
      return cached;
    }

    final head = await _withRetry(() => _s3.headObjectInfo(media.thumbnailKey));
    final meta = head.metadata;
    final dekB64 = meta[kMetadataDek];
    if (dekB64 == null) {
      throw CloudMediaException('缩略图缺少解密元数据', cause: media.thumbnailKey);
    }
    final length = head.contentLength;
    if (length != null &&
        length > kMaxThumbnailBytes + _encryptionOverheadBytes) {
      throw CloudMediaException('缩略图文件异常过大', cause: media.thumbnailKey);
    }
    final encrypted = await _withRetry(() => _s3.getObject(media.thumbnailKey));
    final decoded = await _withUnwrappedDek(dekB64, (dek, isVersioned) async {
      final Uint8List plaintext;
      try {
        plaintext = await _crypto.decrypt(encrypted, dek);
      } on Exception catch (e) {
        throw CloudMediaException('解密失败', cause: e);
      }
      final encodedMeta = _nonEmpty(meta[kEncryptedMetadataHeader]);
      if (isVersioned && encodedMeta == null) {
        throw const CloudMediaException('缺少加密元数据');
      }
      final metadata = await _decodeEncryptedMetadata(meta, dek);
      return (plaintext: plaintext, metadata: metadata);
    });
    final plaintext = decoded.plaintext;
    final metadata = decoded.metadata;
    final mimeType = _nonEmpty(metadata?.mimeType) ??
        (metadata == null ? _nonEmpty(meta[kMetadataMimeType]) : null) ??
        _nonEmpty(media.mimeType);
    final isVideo = (metadata?.isVideo ?? false) ||
        (metadata == null && _isTruthy(meta[kMetadataIsVideo])) ||
        media.isVideo ||
        isVideoMimeType(mimeType);

    // Cache write failure must not hide a successful decrypt.
    try {
      await _store?.save(
        ThumbnailRecord(
          fileId: media.fileId,
          thumbnailKey: media.thumbnailKey,
          mimeType: mimeType ?? media.mimeType,
          isVideo: isVideo,
          createdAtMs: media.createdAt.millisecondsSinceEpoch,
          uploadedAtMs: media.uploadedAt?.millisecondsSinceEpoch,
          thumbnailSize: plaintext.length,
          cachedAtMs: 0,
          lastAccessedAtMs: 0,
        ),
        plaintext,
      );
    } on ArgumentError catch (e) {
      _log.warning('Thumbnail cache save rejected: ${media.fileId} — $e');
    } on Exception catch (e) {
      _log.warning('Thumbnail cache save failed: ${media.fileId} — $e');
    }
    return plaintext;
  }

  /// Downloads, decrypts, and integrity-checks the encrypted original.
  ///
  /// Throws [CloudMediaException] when the session is locked, metadata is
  /// missing, the object exceeds the in-memory download cap, or the BLAKE2b
  /// hash does not match the decrypted bytes.
  @override
  Future<CloudMediaContent> fetchOriginal(CloudMedia media) async {
    _requireSession();
    final head = await _withRetry(() => _s3.headObjectInfo(media.originalKey));
    return _downloadOriginal(media, head);
  }

  /// Downloads the best bytes for viewing.
  ///
  /// HEIC/RAW-looking originals with a JPEG preview return the smaller,
  /// universally-displayable preview instead of downloading the original.
  /// Preview failures are logged and fall back to the original.
  Future<CloudMediaContent> fetchViewerContent(CloudMedia media) async {
    _requireSession();
    final head = await _withRetry(() => _s3.headObjectInfo(media.originalKey));
    return _viewerContentFromHead(media, head);
  }

  Future<CloudMediaContent> _viewerContentFromHead(
    CloudMedia media,
    S3ObjectHead head,
  ) async {
    final meta = head.metadata;
    final resolved = await _resolveOriginalMetadata(media, head);
    final wrappedDek = meta[kMetadataDek];
    final expectsPreview = resolved.hasPreview ||
        mayNeedJpegPreview(
          mimeType: resolved.mimeType,
          fileName: resolved.fileName,
        );
    if (!resolved.isVideo && wrappedDek != null && expectsPreview) {
      try {
        final preview = await fetchPreview(media, wrappedDek);
        if (preview != null && preview.isNotEmpty) {
          return CloudMediaContent(
            bytes: preview,
            fileName: resolved.fileName,
            hashVerified: false,
            mimeType: 'image/jpeg',
            isVideo: false,
          );
        }
      } on CloudMediaException catch (e) {
        if (_sessionMasterKey() == null) rethrow;
        _log.warning('Preview unavailable, using original: $e');
      } on Exception catch (e) {
        _log.warning('Preview fetch failed, using original: $e');
      }
    }
    return _downloadOriginal(media, head, resolved: resolved);
  }

  /// Downloads and decrypts the JPEG preview object, or null when absent.
  ///
  /// The preview is encrypted with the original's per-file DEK; passing the
  /// original's wrapped DEK binds the preview to that file so a preview
  /// object cannot be swapped in from another photo.
  Future<Uint8List?> fetchPreview(
    CloudMedia media,
    String wrappedDekB64,
  ) async {
    _requireSession();
    final key = media.previewKey;
    if (key == null) return null;
    final S3ObjectHead head;
    try {
      head = await _withRetry(() => _s3.headObjectInfo(key));
    } on StorageException catch (e) {
      final status = _httpStatus(e.cause);
      if (status == 404 || status == 403) return null;
      rethrow;
    }
    final length = head.contentLength;
    if (length != null &&
        length > AppConstants.maxPreviewBytes + _encryptionOverheadBytes) {
      throw const CloudMediaException('预览文件异常过大');
    }
    final encrypted = await _withRetry(() => _s3.getObject(key));
    final plaintext = await _decrypt(encrypted, wrappedDekB64);
    await _verifyPreview(plaintext, head.metadata[kMetadataHash]);
    return plaintext;
  }

  Future<void> _verifyPreview(
    Uint8List plaintext,
    String? expectedHash,
  ) async {
    if (plaintext.length > AppConstants.maxPreviewBytes) {
      throw const CloudMediaException('预览文件异常过大');
    }
    if (!_isJpeg(plaintext)) {
      throw const CloudMediaException('预览格式异常');
    }
    if (expectedHash == null) return;
    final Uint8List expected;
    try {
      expected = CryptoService.b64Decode(expectedHash);
    } on Exception catch (e) {
      throw CloudMediaException('预览完整性校验失败', cause: e);
    }
    final actual = await _crypto.hash(plaintext);
    if (!_crypto.secureCompare(actual, expected)) {
      throw const CloudMediaException('预览完整性校验失败');
    }
  }

  bool _isJpeg(Uint8List bytes) =>
      bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF;

  void _requireSession() {
    if (_sessionMasterKey() == null) {
      throw const CloudMediaException('会话已锁定，请先解锁');
    }
  }

  Future<CloudMediaContent> _downloadOriginal(
    CloudMedia media,
    S3ObjectHead head, {
    _ResolvedObjectMetadata? resolved,
  }) async {
    final meta = head.metadata;
    final resolvedMeta =
        resolved ?? await _resolveOriginalMetadata(media, head);
    final dekB64 = meta[kMetadataDek];
    if (dekB64 == null) {
      throw CloudMediaException('云端原始文件缺少解密元数据', cause: media.originalKey);
    }
    final length = head.contentLength;
    if (length != null &&
        length >
            AppConstants.maxInMemoryDownloadBytes + _encryptionOverheadBytes) {
      throw CloudMediaException(
        '文件过大（超过 ${formatBytes(AppConstants.maxInMemoryDownloadBytes)}），暂不支持打开',
      );
    }

    final encrypted = await _withRetry(() => _s3.getObject(media.originalKey));
    final plaintext = await _decrypt(encrypted, dekB64);
    if (plaintext.length > AppConstants.maxInMemoryDownloadBytes) {
      throw CloudMediaException(
        '文件过大（超过 ${formatBytes(AppConstants.maxInMemoryDownloadBytes)}），暂不支持打开',
      );
    }

    final expectedHash = meta[kMetadataHash];
    if (expectedHash == null) {
      // Legacy objects predate hash metadata — accept but surface it.
      _log.warning('No hash metadata for ${media.originalKey}');
      return CloudMediaContent(
        bytes: plaintext,
        fileName: resolvedMeta.fileName,
        hashVerified: false,
        mimeType: resolvedMeta.mimeType,
        isVideo: resolvedMeta.isVideo,
      );
    }

    final actualHash = await _crypto.hash(plaintext);
    final matches = _crypto.secureCompare(
      actualHash,
      CryptoService.b64Decode(expectedHash),
    );
    if (!matches) {
      throw CloudMediaException(
        '完整性校验失败，文件可能已损坏',
        cause: media.originalKey,
      );
    }
    return CloudMediaContent(
      bytes: plaintext,
      fileName: resolvedMeta.fileName,
      hashVerified: true,
      mimeType: resolvedMeta.mimeType,
      isVideo: resolvedMeta.isVideo,
    );
  }

  Future<_ResolvedObjectMetadata> _resolveOriginalMetadata(
    CloudMedia media,
    S3ObjectHead head,
  ) async {
    final meta = head.metadata;
    final wrappedDek = meta[kMetadataDek];
    if (wrappedDek == null) {
      throw CloudMediaException(
        '云端原始文件缺少解密元数据',
        cause: media.originalKey,
      );
    }
    final encrypted = await _withUnwrappedDek(
      wrappedDek,
      (dek, isVersioned) async {
        final encodedMeta = _nonEmpty(meta[kEncryptedMetadataHeader]);
        if (isVersioned && encodedMeta == null) {
          throw const CloudMediaException('缺少加密元数据');
        }
        if (encodedMeta == null) return null;
        return _decodeEncryptedMetadata(meta, dek);
      },
    );
    return _resolveMetadata(meta, encrypted, media);
  }

  _ResolvedObjectMetadata _resolveMetadata(
    Map<String, String> meta,
    MediaMetadata? encrypted,
    CloudMedia media,
  ) {
    final fileName = encrypted != null
        ? _nonEmpty(encrypted.fileName)
        : _nonEmpty(meta[kMetadataFilename]);
    final rawMime = encrypted != null
        ? _nonEmpty(encrypted.mimeType)
        : _nonEmpty(meta[kMetadataMimeType]);
    final declaredIsVideo = encrypted != null
        ? encrypted.isVideo
        : _isTruthy(meta[kMetadataIsVideo]);
    var mimeType =
        rawMime?.toLowerCase() ?? _nonEmpty(media.mimeType)?.toLowerCase();
    if (mimeType == null && fileName != null) {
      mimeType = resolveMimeType(
        isVideo: isVideoFileName(fileName),
        fileName: fileName,
      );
    }
    final isVideo = declaredIsVideo ||
        isVideoMimeType(mimeType) ||
        media.isVideo ||
        isVideoFileName(fileName);
    final hasPreview = encrypted != null
        ? encrypted.hasPreview
        : _isTruthy(meta[kMetadataHasPreview]);
    return _ResolvedObjectMetadata(
      fileName: fileName,
      mimeType: mimeType,
      isVideo: isVideo,
      hasPreview: hasPreview,
    );
  }

  Future<MediaMetadata?> _decodeEncryptedMetadata(
    Map<String, String> meta,
    Uint8List dek,
  ) async {
    final encoded = _nonEmpty(meta[kEncryptedMetadataHeader]);
    if (encoded == null) return null;
    try {
      return await _metadataCodec.decryptFromBase64(encoded, dek);
    } on Exception catch (e) {
      throw CloudMediaException('元数据解密失败', cause: e);
    }
  }

  static bool _isTruthy(String? value) {
    final v = value?.trim().toLowerCase();
    return v == 'true' || v == '1' || v == 'yes';
  }

  static String? _nonEmpty(String? value) {
    final v = value?.trim();
    return v == null || v.isEmpty ? null : v;
  }

  /// Permanently deletes the original, thumbnail, and derived preview.
  ///
  /// Derived objects are removed best-effort first so a missing preview
  /// (some S3 providers answer 403) cannot make a successful original delete
  /// look failed. A missing original counts as deleted; other original
  /// failures are collected so one bad item does not block the rest.
  @override
  Future<CloudDeleteReport> deleteAll(Iterable<CloudMedia> items) async {
    var deleted = 0;
    final failures = <CloudDeleteFailure>[];
    for (final item in items) {
      final derivedKeys = <String>[
        item.thumbnailKey,
        if (_shouldDeletePreview(item)) item.previewKey!,
      ];
      for (final key in derivedKeys) {
        try {
          await _deleteObject(key);
        } on Exception catch (e) {
          _log.warning('Derived object delete failed (orphaned): $key — $e');
        }
      }
      try {
        await _deleteObject(item.originalKey);
      } on Exception catch (e) {
        _log.warning('Delete failed: ${item.originalKey} — $e');
        failures.add(CloudDeleteFailure(media: item, error: e));
        continue;
      }

      deleted++;
      try {
        await _store?.delete(item.fileId);
      } on Exception catch (e) {
        // The cloud objects are gone; a local cache purge failure must not
        // turn a successful delete into a failure.
        _log.warning('Thumbnail cache purge failed: ${item.fileId} — $e');
      }
    }
    _log.info('Deleted $deleted cloud items, ${failures.length} failed');
    return CloudDeleteReport(
      deleted: deleted,
      failures: List<CloudDeleteFailure>.unmodifiable(failures),
    );
  }

  static bool _shouldDeletePreview(CloudMedia item) {
    if (item.previewKey == null || item.isVideo) return false;
    final mime = item.mimeType;
    if (mime == null) return true;
    return mayNeedJpegPreview(mimeType: mime);
  }

  Future<void> _deleteObject(String key) async {
    try {
      await _withRetry(() => _s3.deleteObject(key));
    } on StorageException catch (e) {
      // Some S3-compatible servers report 404/403 for an already-missing key.
      final status = _httpStatus(e.cause);
      if (status == 404 || status == 403) return;
      rethrow;
    }
  }

  Future<Uint8List> _decrypt(Uint8List encrypted, String wrappedDekB64) {
    return _withUnwrappedDek(wrappedDekB64, (dek, _) async {
      try {
        return await _crypto.decrypt(encrypted, dek);
      } on Exception catch (e) {
        throw CloudMediaException('解密失败', cause: e);
      }
    });
  }

  Future<T> _withUnwrappedDek<T>(
    String wrappedDekB64,
    Future<T> Function(Uint8List dek, bool isVersioned) action,
  ) async {
    final sessionKey = _sessionMasterKey();
    if (sessionKey == null) {
      throw const CloudMediaException('会话已锁定，请先解锁');
    }
    // Snapshot the live session key so ending the session mid-decrypt cannot
    // mutate the buffer while async crypto is using it; zero our copy after.
    final masterKey = Uint8List.fromList(sessionKey);
    try {
      final Uint8List wrappedDek;
      try {
        wrappedDek = CryptoService.b64Decode(wrappedDekB64);
      } on Exception catch (e) {
        throw CloudMediaException('解密失败', cause: e);
      }
      final UnwrappedMediaKey unwrapped;
      try {
        unwrapped = await unwrapMediaDek(_crypto, wrappedDek, masterKey);
      } on Exception catch (e) {
        throw CloudMediaException('解密失败', cause: e);
      }
      try {
        return await action(unwrapped.dek, unwrapped.isVersioned);
      } finally {
        _crypto.secureFree(unwrapped.dek);
      }
    } finally {
      _crypto.secureFree(masterKey);
    }
  }

  Future<T> _withRetry<T>(Future<T> Function() operation) => withRetry(
        operation,
        isRetryable: S3Service.isRetryable,
        maxAttempts: _maxAttempts,
        sleep: _sleep,
      );

  static int? _httpStatus(Object? error) {
    if (error is DioException) return error.response?.statusCode;
    if (error is StorageException) return _httpStatus(error.cause);
    return null;
  }

  static Future<void> _defaultSleep(Duration delay) =>
      Future<void>.delayed(delay);
}

class _ResolvedObjectMetadata {
  const _ResolvedObjectMetadata({
    this.fileName,
    this.mimeType,
    this.isVideo = false,
    this.hasPreview = false,
  });

  final String? fileName;
  final String? mimeType;
  final bool isVideo;
  final bool hasPreview;
}
