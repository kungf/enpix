import 'dart:math' as math;
import 'dart:typed_data';
import 'package:image/image.dart' as img;
import 'package:logging/logging.dart';
import '../crypto/crypto_service.dart';
import '../storage/s3_service.dart';
import '../../core/constants/app_constants.dart';
import '../../core/utils/retry.dart';
import 'media_formats.dart';

/// Total attempts for a single S3 PUT: 1 initial + 3 retries,
/// backing off 1s / 2s / 4s (±25% jitter) between attempts.
const int kUploadMaxAttempts = 4;

/// S3 multipart part size: 8MB. S3 requires every part except the last to
/// be ≥5MB — 8MB clears that and keeps a single part well under the 300s
/// receive timeout even on slow links.
const int kMultipartPartSize = 8 * 1024 * 1024;

/// Encrypted files larger than this use multipart upload; anything smaller
/// is a single PUT (a one-part multipart would only add overhead).
const int kMultipartThreshold = kMultipartPartSize;

/// Header key returned by [S3Service.headObject] for the wrapped file DEK.
const String _remoteMetaDek = 'x-amz-meta-dek';

/// Generates a JPEG thumbnail bounded by the configured max dimensions,
/// preserving the source aspect ratio.
///
/// Returns null when [plaintext] is not a decodable image (e.g. a video).
Uint8List? buildThumbnailJpeg(Uint8List plaintext) {
  final img.Image? decoded;
  try {
    decoded = img.decodeImage(plaintext);
  } on Object {
    // The image package throws non-Exception errors (e.g. RangeError) on
    // malformed input. A photo it cannot decode must not abort a backup.
    return null;
  }
  if (decoded == null) return null;

  // Fit inside the max box without upscaling or distorting.
  final scale = math.min(
    1.0,
    math.min(
      AppConstants.thumbnailMaxWidth / decoded.width,
      AppConstants.thumbnailMaxHeight / decoded.height,
    ),
  );
  final width = (decoded.width * scale).round();
  final height = (decoded.height * scale).round();

  final thumb = img.copyResize(
    decoded,
    width: width,
    height: height,
    interpolation: img.Interpolation.cubic,
  );
  return Uint8List.fromList(
    img.encodeJpg(thumb, quality: AppConstants.thumbnailQuality),
  );
}

class UploadService {
  final Logger _log = Logger('UploadService');
  final CryptoService _crypto;
  final S3Service _s3;

  UploadService(this._crypto, this._s3);

  /// Full upload pipeline: encrypt → upload to S3 with metadata.
  /// Also generates, encrypts, and uploads a thumbnail and optional preview.
  /// Returns [UploadResult] with the decrypted thumbnail JPEG for local caching.
  ///
  /// The original key is content-addressed, so an existing object's missing
  /// thumbnail/preview is repaired instead of skipped.
  ///
  /// [plaintext] is the raw photo bytes — callers must read the file before
  /// calling this method to avoid TOCTOU races on temporary photo-library paths.
  ///
  /// [isCancelled] is checked between major steps so a long upload can be
  /// aborted mid-flight rather than running to completion.
  Future<UploadResult> upload({
    required Uint8List plaintext,
    required String fileName,
    required String mimeType,
    required DateTime createdAt,
    required Uint8List masterKey,
    Uint8List? thumbnailBytes,
    Uint8List? previewBytes,
    bool isVideo = false,
    bool Function() isCancelled = _neverCancelled,
  }) async {
    _log.info('Uploading: $fileName (${plaintext.length} bytes)');

    // 1. Hash original → use as fileId (content-addressable key).
    final hash = await _crypto.hash(plaintext);
    final hashHex = CryptoService.b64Encode(hash);
    final key = _s3.makeKey(hashHex, createdAt);
    final thumbKey = _s3.makeThumbKey(hashHex, createdAt);
    final previewKey = _s3.makePreviewKey(hashHex, createdAt);
    final preview =
        previewBytes != null && previewBytes.isNotEmpty ? previewBytes : null;
    final needsPreview = requiresJpegPreview(
      plaintext,
      mimeType: mimeType,
      fileName: fileName,
      isVideo: isVideo,
    );

    // 2. Check remote existence.
    var remoteExists = false;
    try {
      remoteExists = await _s3.objectExists(key);
    } on Exception catch (e) {
      _log.warning('Remote check failed (non-fatal, will upload): $e');
    }
    if (isCancelled()) throw const UploadCancelledException();

    if (remoteExists) {
      _log.info('Remote exists, checking derived objects: $key');
      var meta = const <String, String>{};
      try {
        meta = await _s3.headObject(key);
      } on Exception catch (e) {
        _log.warning('HEAD existing object failed ($key): $e');
      }
      return _repairExisting(
        key: key,
        hashHex: hashHex,
        thumbKey: thumbKey,
        previewKey: previewKey,
        remoteMeta: meta,
        plaintext: plaintext,
        thumbnailBytes: thumbnailBytes,
        preview: preview,
        needsPreview: needsPreview,
        mimeType: mimeType,
        isVideo: isVideo,
        masterKey: masterKey,
        fileName: fileName,
        isCancelled: isCancelled,
      );
    }

    return _uploadFresh(
      key: key,
      thumbKey: thumbKey,
      previewKey: previewKey,
      hashHex: hashHex,
      plaintext: plaintext,
      thumbnailBytes: thumbnailBytes,
      preview: preview,
      needsPreview: needsPreview,
      mimeType: mimeType,
      isVideo: isVideo,
      masterKey: masterKey,
      fileName: fileName,
      isCancelled: isCancelled,
    );
  }

  Future<UploadResult> _uploadFresh({
    required String key,
    required String thumbKey,
    required String previewKey,
    required String hashHex,
    required Uint8List plaintext,
    required Uint8List? thumbnailBytes,
    required Uint8List? preview,
    required bool needsPreview,
    required String mimeType,
    required bool isVideo,
    required Uint8List masterKey,
    required String fileName,
    required bool Function() isCancelled,
  }) async {
    final thumbJpeg = _prepareThumbnail(plaintext, thumbnailBytes, isVideo);
    if (thumbJpeg == null) {
      return UploadResult.error('无法生成缩略图，暂未上传: $fileName');
    }
    if (needsPreview && preview == null) {
      return UploadResult.error('无法生成预览，暂未上传: $fileName');
    }
    if (isCancelled()) throw const UploadCancelledException();

    final dek = _crypto.generateDek();
    final nonce = _crypto.generateNonce();
    final Uint8List encrypted;
    Uint8List wrappedDek;
    Uint8List? encryptedPreview;
    String? previewHashHex;
    try {
      encrypted = await _crypto.encrypt(plaintext, dek, nonce);
      if (isCancelled()) throw const UploadCancelledException();
      wrappedDek = await _crypto.wrapKey(dek, masterKey);
      if (preview != null) {
        previewHashHex = CryptoService.b64Encode(await _crypto.hash(preview));
        final previewNonce = _crypto.generateNonce();
        encryptedPreview = await _crypto.encrypt(preview, dek, previewNonce);
      }
    } finally {
      _crypto.secureFree(dek);
    }

    // Upload the preview before the original so haspreview is only written
    // when the preview object actually exists.
    if (encryptedPreview != null && previewHashHex != null) {
      try {
        await _putPreview(previewKey, encryptedPreview, previewHashHex);
      } on Exception catch (e) {
        _log.severe('Preview upload failed: $e');
        return UploadResult.error('预览上传失败: $e');
      }
    }
    if (isCancelled()) throw const UploadCancelledException();

    try {
      await _putOriginal(
        key: key,
        encrypted: encrypted,
        wrappedDek: wrappedDek,
        nonce: nonce,
        hashHex: hashHex,
        fileName: fileName,
        mimeType: mimeType,
        isVideo: isVideo,
        hasPreview: preview != null,
        isCancelled: isCancelled,
      );
    } on UploadCancelledException {
      rethrow;
    } on Exception catch (e) {
      _log.severe('S3 upload failed: $e');
      return UploadResult.error('Upload failed: $e');
    }
    if (isCancelled()) throw const UploadCancelledException();

    try {
      await _putThumbnail(
        thumbKey,
        thumbJpeg,
        mimeType: mimeType,
        isVideo: isVideo,
        masterKey: masterKey,
      );
    } on Exception catch (e) {
      _log.severe('Thumbnail upload failed: $e');
      return UploadResult.error('缩略图上传失败: $e');
    }

    _log.info('Upload complete: $key');
    return UploadResult.success(
      key,
      hashHex,
      encrypted.length,
      thumbData: thumbJpeg,
    );
  }

  /// Repairs missing thumbnail/preview objects for an existing original.
  Future<UploadResult> _repairExisting({
    required String key,
    required String hashHex,
    required String thumbKey,
    required String previewKey,
    required Map<String, String> remoteMeta,
    required Uint8List plaintext,
    required Uint8List? thumbnailBytes,
    required Uint8List? preview,
    required bool needsPreview,
    required String mimeType,
    required bool isVideo,
    required Uint8List masterKey,
    required String fileName,
    required bool Function() isCancelled,
  }) async {
    Uint8List? repairedThumb;
    try {
      final thumbExists = await _s3.objectExists(thumbKey);
      if (isCancelled()) throw const UploadCancelledException();
      if (!thumbExists) {
        final thumbJpeg = _prepareThumbnail(plaintext, thumbnailBytes, isVideo);
        if (thumbJpeg == null) {
          return UploadResult.error('缩略图缺失且无法重新生成: $fileName');
        }
        await _putThumbnail(
          thumbKey,
          thumbJpeg,
          mimeType: mimeType,
          isVideo: isVideo,
          masterKey: masterKey,
        );
        repairedThumb = thumbJpeg;
      }
    } on UploadCancelledException {
      rethrow;
    } on Exception catch (e) {
      _log.severe('Thumbnail repair failed: $e');
      return UploadResult.error('修复缩略图失败: $e');
    }

    if (preview != null) {
      try {
        final previewExists = await _s3.objectExists(previewKey);
        if (isCancelled()) throw const UploadCancelledException();
        if (!previewExists) {
          final wrappedDek = remoteMeta[_remoteMetaDek];
          if (wrappedDek == null) {
            _log.warning('Cannot repair preview without original DEK: $key');
          } else {
            await _repairPreview(
              previewKey: previewKey,
              preview: preview,
              wrappedDekB64: wrappedDek,
              masterKey: masterKey,
            );
          }
        }
      } on UploadCancelledException {
        rethrow;
      } on _PreviewUnwrapException catch (e) {
        _log.warning('Preview repair skipped: ${e.cause}');
      } on Exception catch (e) {
        _log.severe('Preview repair failed: $e');
        return UploadResult.error('修复预览失败: $e');
      }
    } else if (needsPreview) {
      try {
        final previewExists = await _s3.objectExists(previewKey);
        if (!previewExists) {
          return UploadResult.error('预览文件缺失且无法重新生成: $fileName');
        }
      } on Exception catch (e) {
        return UploadResult.error('检查预览文件失败: $e');
      }
    }

    return UploadResult.remoteExists(
      key,
      hashHex,
      thumbData: repairedThumb,
    );
  }

  Future<void> _repairPreview({
    required String previewKey,
    required Uint8List preview,
    required String wrappedDekB64,
    required Uint8List masterKey,
  }) async {
    final Uint8List dek;
    try {
      dek = await _crypto.unwrapKey(
        CryptoService.b64Decode(wrappedDekB64),
        masterKey,
      );
    } on Exception catch (e) {
      // A different vault's key cannot decrypt this object; leave it to the
      // viewer's original fallback rather than retrying forever.
      throw _PreviewUnwrapException(e);
    }
    try {
      final hashHex = CryptoService.b64Encode(await _crypto.hash(preview));
      final nonce = _crypto.generateNonce();
      final encrypted = await _crypto.encrypt(preview, dek, nonce);
      await _putPreview(previewKey, encrypted, hashHex);
    } finally {
      _crypto.secureFree(dek);
    }
  }

  Uint8List? _prepareThumbnail(
    Uint8List plaintext,
    Uint8List? thumbnailBytes,
    bool isVideo,
  ) {
    if (thumbnailBytes != null && thumbnailBytes.isNotEmpty) {
      return thumbnailBytes;
    }
    if (isVideo) return null;
    try {
      final thumb = buildThumbnailJpeg(plaintext);
      if (thumb != null) {
        _log.fine('Thumbnail generated: ${thumb.length} bytes');
      }
      return thumb;
    } on Exception catch (e) {
      _log.warning('Thumbnail generation failed: $e');
      return null;
    }
  }

  Future<void> _putOriginal({
    required String key,
    required Uint8List encrypted,
    required Uint8List wrappedDek,
    required Uint8List nonce,
    required String hashHex,
    required String fileName,
    required String mimeType,
    required bool isVideo,
    required bool hasPreview,
    required bool Function() isCancelled,
  }) async {
    final metadata = {
      'dek': CryptoService.b64Encode(wrappedDek),
      'nonce': CryptoService.b64Encode(nonce),
      'hash': hashHex,
      'filename': fileName,
      'mimetype': mimeType,
      'isvideo': isVideo ? 'true' : 'false',
      if (hasPreview) 'haspreview': 'true',
    };
    if (encrypted.length > kMultipartThreshold) {
      await _uploadMultipart(
        key,
        encrypted,
        metadata: metadata,
        contentType: 'application/octet-stream',
        isCancelled: isCancelled,
      );
      return;
    }
    _log.info('PUT to S3: $key (${encrypted.length} bytes)');
    await withRetry(
      () => _s3.putObject(
        key,
        encrypted,
        metadata: metadata,
        contentType: 'application/octet-stream',
      ),
      isRetryable: S3Service.isRetryable,
      maxAttempts: kUploadMaxAttempts,
      onRetry: (attempt, error, delay) => _log.warning(
        'PUT $key attempt $attempt failed, '
        'retry in ${delay.inMilliseconds}ms: $error',
      ),
    );
  }

  Future<void> _putPreview(
    String previewKey,
    Uint8List encryptedPreview,
    String previewHashHex,
  ) {
    return withRetry(
      () => _s3.putObject(
        previewKey,
        encryptedPreview,
        metadata: {'hash': previewHashHex},
        contentType: 'application/octet-stream',
      ),
      isRetryable: S3Service.isRetryable,
      maxAttempts: kUploadMaxAttempts,
      onRetry: (attempt, error, delay) => _log.warning(
        'PUT preview $previewKey attempt $attempt failed, '
        'retry in ${delay.inMilliseconds}ms: $error',
      ),
    );
  }

  Future<void> _putThumbnail(
    String thumbKey,
    Uint8List thumbJpeg, {
    required String mimeType,
    required bool isVideo,
    required Uint8List masterKey,
  }) async {
    final thumbNonce = _crypto.generateNonce();
    final thumbDek = _crypto.generateDek();
    final Uint8List encryptedThumb;
    final Uint8List wrappedThumbDek;
    try {
      encryptedThumb = await _crypto.encrypt(thumbJpeg, thumbDek, thumbNonce);
      wrappedThumbDek = await _crypto.wrapKey(thumbDek, masterKey);
    } finally {
      _crypto.secureFree(thumbDek);
    }
    _log.info('PUT thumb to S3: $thumbKey (${encryptedThumb.length} bytes)');
    await withRetry(
      () => _s3.putObject(
        thumbKey,
        encryptedThumb,
        metadata: {
          'dek': CryptoService.b64Encode(wrappedThumbDek),
          'nonce': CryptoService.b64Encode(thumbNonce),
          'mimetype': mimeType,
          'isvideo': isVideo ? 'true' : 'false',
        },
        contentType: 'application/octet-stream',
      ),
      isRetryable: S3Service.isRetryable,
      maxAttempts: kUploadMaxAttempts,
      onRetry: (attempt, error, delay) => _log.warning(
        'PUT thumb $thumbKey attempt $attempt failed, '
        'retry in ${delay.inMilliseconds}ms: $error',
      ),
    );
  }

  /// Upload [encrypted] via S3 multipart in 8MB parts, retrying each part
  /// independently — a flaky link re-sends one part, not the whole file.
  /// Aborts the upload on failure or cancellation so orphaned parts don't
  /// linger in the bucket.
  Future<void> _uploadMultipart(
    String key,
    Uint8List encrypted, {
    required Map<String, String> metadata,
    required String contentType,
    required bool Function() isCancelled,
  }) async {
    final uploadId = await _s3.initiateMultipartUpload(
      key,
      metadata: metadata,
      contentType: contentType,
    );
    final totalParts = (encrypted.length / kMultipartPartSize).ceil();
    _log.info(
      'MULTIPART PUT: $key (${encrypted.length} bytes, $totalParts parts)',
    );
    try {
      final parts = <S3Part>[];
      for (var partNumber = 1; partNumber <= totalParts; partNumber++) {
        if (isCancelled()) throw const UploadCancelledException();
        final start = (partNumber - 1) * kMultipartPartSize;
        final end = math.min(partNumber * kMultipartPartSize, encrypted.length);
        // Zero-copy view — the source buffer is never mutated.
        final chunk = Uint8List.sublistView(encrypted, start, end);
        final etag = await withRetry(
          () => _s3.uploadPart(key, uploadId, partNumber, chunk),
          isRetryable: S3Service.isRetryable,
          maxAttempts: kUploadMaxAttempts,
          onRetry: (attempt, error, delay) => _log.warning(
            'PUT part $key#$partNumber attempt $attempt failed, '
            'retry in ${delay.inMilliseconds}ms: $error',
          ),
        );
        parts.add(S3Part(partNumber, etag));
      }
      await _s3.completeMultipartUpload(key, uploadId, parts);
    } on Exception {
      // Abort so parts already stored don't linger; a failed abort is left
      // to bucket lifecycle rules (AbortIncompleteMultipartUpload).
      try {
        await _s3.abortMultipartUpload(key, uploadId);
      } on Exception catch (abortError) {
        _log.warning('Abort multipart failed ($key): $abortError');
      }
      rethrow;
    }
  }

  static bool _neverCancelled() => false;
}

/// Internal marker: the remote object's wrapped DEK cannot be opened with
/// the current master key, so preview repair is not possible.
class _PreviewUnwrapException implements Exception {
  const _PreviewUnwrapException(this.cause);
  final Object cause;
}

class UploadResult {
  final bool success;
  final String? s3Key;
  final String? fileHash;
  final int? size;
  final Uint8List? thumbData;
  final String? error;
  final bool remoteExists;

  UploadResult._({
    required this.success,
    this.s3Key,
    this.fileHash,
    this.size,
    this.thumbData,
    this.error,
    this.remoteExists = false,
  });

  factory UploadResult.success(
    String key,
    String hash,
    int size, {
    Uint8List? thumbData,
  }) =>
      UploadResult._(
        success: true,
        s3Key: key,
        fileHash: hash,
        size: size,
        thumbData: thumbData,
      );

  factory UploadResult.remoteExists(
    String key,
    String hash, {
    Uint8List? thumbData,
  }) =>
      UploadResult._(
        success: true,
        s3Key: key,
        fileHash: hash,
        thumbData: thumbData,
        remoteExists: true,
      );

  factory UploadResult.error(String msg) =>
      UploadResult._(success: false, error: msg);
}

/// Thrown by [UploadService.upload] when the caller's [isCancelled] callback
/// returns true.  Catch this in backup loops to abort the current upload
/// without marking it as failed.
class UploadCancelledException implements Exception {
  const UploadCancelledException();
}
