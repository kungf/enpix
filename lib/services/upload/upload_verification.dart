import 'dart:async';
import 'dart:typed_data';

import 'package:logging/logging.dart';

import '../../core/constants/crypto_constants.dart';
import '../../core/utils/retry.dart';
import '../crypto/crypto_service.dart';
import '../crypto/media_key_envelope.dart';
import '../crypto/media_metadata.dart';
import '../storage/s3_service.dart';
import 'upload_result.dart';

/// Attempts for post-upload verification HEAD/GET requests.
const int kUploadVerifyMaxAttempts = 3;

/// Short backoff before retrying a transient verification HEAD/GET.
const Duration kUploadVerifyRetryDelay = Duration(milliseconds: 300);

/// Maximum silence between chunks while hashing an uploaded object back.
const Duration kUploadVerifyChunkTimeout = Duration(seconds: 15);

/// Header key returned by [S3Service.headObject] for the wrapped file DEK.
const String kRemoteMetaDek = 'x-amz-meta-dek';

/// Nonce + Poly1305 tag added by [CryptoService.encrypt].
const int _encryptionOverheadBytes = CryptoConstants.xchacha20NonceLength + 16;

/// Result of validating an existing remote original object.
class ExistingObjectValidation {
  const ExistingObjectValidation._(this.reason, this.canReplace);

  const ExistingObjectValidation.valid() : this._(null, false);
  const ExistingObjectValidation.corrupt(String reason) : this._(reason, true);
  const ExistingObjectValidation.unverifiable(String reason)
      : this._(reason, false);

  final String? reason;
  final bool canReplace;

  bool get isValid => reason == null;
}

/// One just-uploaded object plus the properties required to verify it.
class UploadedObject {
  const UploadedObject({
    required this.key,
    required this.expectedLength,
    required this.metadata,
    required this.expectedDigest,
  });

  final String key;
  final int expectedLength;

  /// Plain metadata (without the `x-amz-meta-` prefix) that must be echoed
  /// back by HEAD.
  final Map<String, String> metadata;

  /// BLAKE2b of the encrypted bytes, compared against a streamed readback.
  final Uint8List expectedDigest;
}

class UploadVerificationException implements Exception {
  const UploadVerificationException(this.key, this.message);
  final String key;
  final String message;
}

/// Verifies uploaded/derived S3 objects by checking size, metadata, and a
/// streamed readback digest, and cleans up objects that fail verification.
class UploadVerifier {
  UploadVerifier({required S3Service s3, required CryptoService crypto})
      : _s3 = s3,
        _crypto = crypto;

  final S3Service _s3;
  final CryptoService _crypto;
  final Logger _log = Logger('UploadVerifier');

  Future<S3ObjectHead> headObjectWithRetry(
    String key, {
    void Function()? checkCancelled,
  }) {
    return withRetry(
      () {
        checkCancelled?.call();
        return _s3.headObjectInfo(key);
      },
      isRetryable: S3Service.isRetryable,
      maxAttempts: kUploadVerifyMaxAttempts,
      initialDelay: kUploadVerifyRetryDelay,
      onRetry: (attempt, error, delay) => _log.warning(
        'HEAD verification attempt $attempt failed, '
        'retry in ${delay.inMilliseconds}ms: ${error.runtimeType}',
      ),
    );
  }

  Future<void> verifyUploaded(
    List<UploadedObject> uploaded, {
    required void Function() checkCancelled,
  }) async {
    for (final object in uploaded) {
      checkCancelled();
      await verifyObject(object, checkCancelled: checkCancelled);
    }
  }

  Future<void> verifyObject(
    UploadedObject object, {
    required void Function() checkCancelled,
  }) async {
    final head = await headObjectWithRetry(
      object.key,
      checkCancelled: checkCancelled,
    );
    // A provider may omit Content-Length on HEAD; the readback length check
    // below still catches truncation or extra bytes.
    if (head.contentLength != null &&
        head.contentLength != object.expectedLength) {
      throw UploadVerificationException(
        object.key,
        '对象大小不一致（期望 ${object.expectedLength}，实际 ${head.contentLength}）',
      );
    }
    for (final entry in object.metadata.entries) {
      final header = 'x-amz-meta-${entry.key}';
      if (head.metadata[header] != entry.value) {
        throw UploadVerificationException(
          object.key,
          '对象元数据不完整（${entry.key}）',
        );
      }
    }
    final actualDigest = await withRetry(
      () async {
        checkCancelled();
        final stream = await _s3.openObjectStream(object.key);
        final limited = _limitStream(stream, object, checkCancelled);
        return _crypto.hashStream(limited);
      },
      isRetryable: S3Service.isRetryable,
      maxAttempts: kUploadVerifyMaxAttempts,
      initialDelay: kUploadVerifyRetryDelay,
      onRetry: (attempt, error, delay) => _log.warning(
        'GET verification attempt $attempt failed, '
        'retry in ${delay.inMilliseconds}ms: ${error.runtimeType}',
      ),
    );
    if (!_crypto.secureCompare(object.expectedDigest, actualDigest)) {
      throw UploadVerificationException(object.key, '对象内容与上传前不一致');
    }
  }

  /// Downloads [key] in bounded chunks (rejecting anything larger than
  /// [expectedLength]) so existing-object verification cannot be tricked
  /// into buffering an oversized body.
  Future<Uint8List> readObjectBounded({
    required String key,
    required int expectedLength,
    required void Function() checkCancelled,
  }) {
    return withRetry(
      () async {
        checkCancelled();
        final stream = await _s3.openObjectStream(key);
        final builder = BytesBuilder(copy: false);
        await for (final chunk in stream.timeout(kUploadVerifyChunkTimeout)) {
          checkCancelled();
          if (builder.length + chunk.length > expectedLength) {
            throw UploadVerificationException(key, '对象大小超过预期');
          }
          builder.add(chunk);
        }
        return builder.takeBytes();
      },
      isRetryable: S3Service.isRetryable,
      maxAttempts: kUploadVerifyMaxAttempts,
      initialDelay: kUploadVerifyRetryDelay,
      onRetry: (attempt, error, delay) => _log.warning(
        'GET validation attempt $attempt failed, '
        'retry in ${delay.inMilliseconds}ms: ${error.runtimeType}',
      ),
    );
  }

  Stream<List<int>> _limitStream(
    Stream<List<int>> source,
    UploadedObject object,
    void Function() checkCancelled,
  ) async* {
    var received = 0;
    await for (final chunk in source.timeout(kUploadVerifyChunkTimeout)) {
      checkCancelled();
      received += chunk.length;
      if (received > object.expectedLength) {
        throw UploadVerificationException(object.key, '对象大小超过预期');
      }
      yield chunk;
    }
    if (received != object.expectedLength) {
      throw UploadVerificationException(
        object.key,
        '对象大小不一致（期望 ${object.expectedLength}，实际 $received）',
      );
    }
  }

  /// Validates an existing original end-to-end: size/metadata, wrapped DEK,
  /// encrypted metadata authentication, nonce binding, ciphertext decryption,
  /// and plaintext hash equality with the local file.
  ///
  /// Corrupt objects are replaceable; objects whose DEK cannot be unwrapped
  /// or whose body cannot be fetched are left untouched and reported.
  Future<ExistingObjectValidation> validateExistingOriginal({
    required String key,
    required S3ObjectHead head,
    required Uint8List expectedHash,
    required String hashHex,
    required int plaintextLength,
    required Uint8List masterKey,
    required MediaMetadataCodec metadataCodec,
    required void Function() checkCancelled,
  }) async {
    final expectedLength = plaintextLength + _encryptionOverheadBytes;
    if (head.contentLength != null && head.contentLength != expectedLength) {
      return const ExistingObjectValidation.corrupt('对象大小不一致');
    }
    final meta = head.metadata;
    if (meta['x-amz-meta-hash'] != hashHex) {
      return const ExistingObjectValidation.corrupt('对象内容哈希元数据不一致');
    }
    final nonceB64 = meta['x-amz-meta-nonce'];
    if (nonceB64 == null || nonceB64.isEmpty) {
      return const ExistingObjectValidation.corrupt('缺少随机数元数据');
    }
    final Uint8List nonce;
    try {
      nonce = CryptoService.b64Decode(nonceB64);
    } on FormatException {
      return const ExistingObjectValidation.corrupt('随机数元数据无效');
    }
    if (nonce.length != CryptoConstants.xchacha20NonceLength) {
      return const ExistingObjectValidation.corrupt('随机数元数据无效');
    }
    final dekB64 = meta[kRemoteMetaDek];
    if (dekB64 == null || dekB64.isEmpty) {
      return const ExistingObjectValidation.corrupt('缺少密钥元数据');
    }
    final UnwrappedMediaKey unwrapped;
    try {
      unwrapped = await unwrapMediaDekFromBase64(
        _crypto,
        dekB64,
        masterKey,
      );
    } on Exception {
      return const ExistingObjectValidation.unverifiable('密钥元数据无效');
    }
    try {
      final dek = unwrapped.dek;
      final encodedMeta = meta[kEncryptedMetadataHeader];
      if (unwrapped.isVersioned) {
        if (encodedMeta == null || encodedMeta.isEmpty) {
          return const ExistingObjectValidation.corrupt('缺少加密元数据');
        }
        try {
          await metadataCodec.decryptFromBase64(encodedMeta, dek);
        } on Exception {
          return const ExistingObjectValidation.corrupt('加密元数据无效');
        }
      } else if (encodedMeta != null && encodedMeta.isNotEmpty) {
        try {
          await metadataCodec.decryptFromBase64(encodedMeta, dek);
        } on Exception {
          return const ExistingObjectValidation.corrupt('加密元数据无效');
        }
      }

      final Uint8List encrypted;
      try {
        encrypted = await readObjectBounded(
          key: key,
          expectedLength: expectedLength,
          checkCancelled: checkCancelled,
        );
      } on UploadCancelledException {
        rethrow;
      } on UploadVerificationException {
        return const ExistingObjectValidation.corrupt('对象大小不一致');
      } on Exception {
        return const ExistingObjectValidation.unverifiable('无法读取远端对象');
      }
      if (encrypted.length != expectedLength) {
        return const ExistingObjectValidation.corrupt('对象大小不一致');
      }
      final embeddedNonce =
          Uint8List.fromList(encrypted.sublist(0, nonce.length));
      if (!_crypto.secureCompare(nonce, embeddedNonce)) {
        return const ExistingObjectValidation.corrupt('随机数元数据不一致');
      }

      final Uint8List remotePlain;
      try {
        remotePlain = await _crypto.decrypt(encrypted, dek);
      } on Exception {
        return const ExistingObjectValidation.corrupt('对象内容无法解密');
      }
      try {
        final actualHash = await _crypto.hash(remotePlain);
        if (!_crypto.secureCompare(actualHash, expectedHash)) {
          return const ExistingObjectValidation.corrupt('对象内容与本地文件不一致');
        }
      } finally {
        _crypto.secureFree(remotePlain);
      }
      return const ExistingObjectValidation.valid();
    } finally {
      _crypto.secureFree(unwrapped.dek);
    }
  }

  /// Deletes [keys] with retries, logging failures without failing uploads.
  Future<void> deleteObjectsBestEffort(Iterable<String> keys) async {
    for (final key in keys.toSet()) {
      try {
        await withRetry(
          () => _s3.deleteObject(key),
          isRetryable: S3Service.isRetryable,
          maxAttempts: kUploadVerifyMaxAttempts,
          initialDelay: kUploadVerifyRetryDelay,
          onRetry: (attempt, error, delay) => _log.warning(
            'DELETE cleanup attempt $attempt failed, '
            'retry in ${delay.inMilliseconds}ms: ${error.runtimeType}',
          ),
        );
      } on Exception catch (e) {
        _log.warning('Failed to clean up uploaded object: ${e.runtimeType}');
      }
    }
  }
}
