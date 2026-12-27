import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:logging/logging.dart';
import 'package:xml/xml.dart';
import '../../core/errors/storage_exception.dart';
import '../../domain/entities/storage_config.dart';
import 's3_key_layout.dart';

class S3Service {
  final Logger _log = Logger('S3Service');
  final Dio _dio;

  /// [dio] is an injection seam for tests; production callers omit it and
  /// get a tuned default client.
  S3Service({Dio? dio})
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 30),
                receiveTimeout: const Duration(seconds: 300),
              ),
            ) {
    // Reuse TCP connections — avoids handshake per request during bulk
    // upload. Skipped for injected clients — tests own the transport.
    if (dio == null) {
      (_dio.httpClientAdapter as IOHttpClientAdapter).createHttpClient = () {
        final client = HttpClient();
        client.idleTimeout = const Duration(seconds: 30);
        return client;
      };
    }
    // autoUncompress must be true (the default) so that S3/MinIO gzip-compressed
    // XML responses (LIST results > threshold) are auto-decompressed by the
    // HTTP transport. S3 only compresses text/xml, never binary content.
  }
  StorageConfig? _config;
  String? _pathPrefix;
  String? _deviceId;
  List<String> _legacyDeviceIds = const <String>[];

  void configure(
    StorageConfig config, {
    String? kekFingerprint,
    String? deviceId,
  }) {
    _log.info('Configuring S3: ${config.endpointUrl} / ${config.bucketName}');
    _config = config;
    _pathPrefix = kekFingerprint;
    _deviceId = deviceId;
    _legacyDeviceIds = const <String>[];
    _dio.options.baseUrl = config.endpointUrl;
  }

  /// Update only the deviceId (used by BackupManager before uploading).
  void setDeviceId(String deviceId) {
    _deviceId = deviceId;
  }

  /// Historical device path prefixes (e.g. legacy `{name}-{model}`) that
  /// still contain objects uploaded before the random UUID migration.
  void setLegacyDeviceIds(Iterable<String> ids) {
    _legacyDeviceIds = List<String>.unmodifiable(ids);
  }

  bool get isConfigured => _config != null;

  /// Clear the in-memory configuration. Used to roll back a failed
  /// connection test without touching saved Keychain settings.
  void reset() {
    _config = null;
    _pathPrefix = null;
    _deviceId = null;
    _legacyDeviceIds = const <String>[];
  }

  /// Whether an error from an S3 HTTP call is worth retrying.
  ///
  /// Retryable: network-level failures with no response (DNS, TCP,
  /// timeouts) and transient server responses (429, 5xx).
  /// Not retryable: 4xx (auth, signature, bad request) which would fail
  /// identically on retry, and non-HTTP errors (crypto, config).
  static bool isRetryable(Object error) {
    Object? e = error;
    if (e is DioException) {
      final status = e.response?.statusCode;
      if (status == null) return true; // no response — network-level failure
      return status == 429 || status >= 500;
    }
    if (e is StorageException) e = e.cause;
    if (e is IOException || e is TimeoutException) return true;
    if (e is! DioException) return false;
    final status = e.response?.statusCode;
    if (status == null) return true; // no response — network-level failure
    return status == 429 || status >= 500;
  }

  // ── Path helpers ──

  /// Build the base S3 key prefix: enpix/{prefix}{deviceId}
  /// - prefix: user-configured subfolder, empty by default
  /// - deviceId: random opaque UUID v4 (legacy name-model prefixes still list)
  /// - If prefix is non-empty and doesn't end with "/", a "/" is inserted.
  static String _keyBase(String prefix, String? deviceId) {
    final prefixSeg =
        prefix.isEmpty ? '' : (prefix.endsWith('/') ? prefix : '$prefix/');
    final device = deviceId ?? 'unknown-device';
    return '$kEnpixRoot/$prefixSeg$device';
  }

  static String generateKey(
    String prefix,
    String fileId,
    DateTime createdAt, {
    String? deviceId,
  }) {
    final base = _keyBase(prefix, deviceId);
    final date =
        '${createdAt.year}${createdAt.month.toString().padLeft(2, '0')}${createdAt.day.toString().padLeft(2, '0')}';
    return '$base/$kOriginalsSegment/$date/$fileId$kEncryptedSuffix';
  }

  String makeKey(String fileId, DateTime createdAt) {
    return generateKey(
      _pathPrefix ?? '',
      fileId,
      createdAt,
      deviceId: _deviceId,
    );
  }

  /// Generate S3 key for a thumbnail.
  static String generateThumbKey(
    String prefix,
    String fileId,
    DateTime createdAt, {
    String? deviceId,
  }) {
    final base = _keyBase(prefix, deviceId);
    final date =
        '${createdAt.year}${createdAt.month.toString().padLeft(2, '0')}${createdAt.day.toString().padLeft(2, '0')}';
    return '$base/$kThumbnailsSegment/$date/$fileId$kThumbnailSuffix';
  }

  String makeThumbKey(String fileId, DateTime createdAt) {
    return generateThumbKey(
      _pathPrefix ?? '',
      fileId,
      createdAt,
      deviceId: _deviceId,
    );
  }

  /// Generate S3 key for a JPEG viewing preview of a non-web-safe original
  /// (HEIC/HEIF/RAW/TIFF).
  static String generatePreviewKey(
    String prefix,
    String fileId,
    DateTime createdAt, {
    String? deviceId,
  }) {
    final base = _keyBase(prefix, deviceId);
    final date =
        '${createdAt.year}${createdAt.month.toString().padLeft(2, '0')}${createdAt.day.toString().padLeft(2, '0')}';
    return '$base/$kPreviewsSegment/$date/$fileId$kPreviewSuffix';
  }

  String makePreviewKey(String fileId, DateTime createdAt) {
    return generatePreviewKey(
      _pathPrefix ?? '',
      fileId,
      createdAt,
      deviceId: _deviceId,
    );
  }

  /// All key sets for one file: current device prefix first, followed by
  /// legacy device prefixes that may still hold the same object.
  List<S3KeySet> keySetsFor(String fileId, DateTime createdAt) {
    final prefix = _pathPrefix ?? '';
    final seen = <String?>{};
    final sets = <S3KeySet>[];
    for (final id in <String?>[_deviceId, ..._legacyDeviceIds]) {
      if (!seen.add(id)) continue;
      sets.add(
        S3KeySet(
          deviceId: id,
          originalKey: generateKey(prefix, fileId, createdAt, deviceId: id),
          thumbnailKey:
              generateThumbKey(prefix, fileId, createdAt, deviceId: id),
          previewKey:
              generatePreviewKey(prefix, fileId, createdAt, deviceId: id),
        ),
      );
    }
    return sets;
  }

  /// Generate S3 key for debug/diagnostic files.
  static String generateDebugKey(
    String prefix,
    String fileName, {
    String? deviceId,
  }) {
    final base = _keyBase(prefix, deviceId);
    return '$base/$kDebugSegment/$fileName';
  }

  String makeDebugKey(String fileName) {
    return generateDebugKey(
      _pathPrefix ?? '',
      fileName,
      deviceId: _deviceId,
    );
  }

  // ── HTTP operations ──

  /// Test S3 connection and required permissions (HEAD, LIST, PUT, GET).
  /// Returns a message describing the result. Throws on failure.
  Future<String> testConnection() async {
    _ensureConfigured();
    final bucket = _config!.bucketName;
    const testKey = '.enpix-connection-test';
    final testData = Uint8List.fromList([1, 2, 3, 4]);

    // 1. HEAD bucket — test connectivity.
    try {
      await _dio.head('/$bucket', options: _signedOptions('HEAD', '/$bucket'));
    } on Exception catch (e) {
      throw StorageException(message: '无法连接: $e', cause: e);
    }

    // 2. LIST — test list permission.
    try {
      final listPath = '/$bucket?list-type=2&max-keys=1';
      await _dio.get(listPath, options: _signedOptions('GET', listPath));
    } on Exception catch (e) {
      throw StorageException(message: '无 LIST 权限: $e', cause: e);
    }

    // 3. PUT — test write permission.
    try {
      final sha = sha256.convert(testData).toString();
      final objPath = '/$bucket/$testKey';
      await _dio.put(
        objPath,
        data: Stream.value(testData),
        options: _signedOptions(
          'PUT',
          objPath,
          headers: {
            'Content-Type': 'application/octet-stream',
            'Content-Length': testData.length.toString(),
            'x-amz-content-sha256': sha,
          },
          payloadHash: sha,
        ),
      );
    } on Exception catch (e) {
      throw StorageException(message: '无写入权限: $e', cause: e);
    }

    // 4. HEAD object — test head permission.
    try {
      final objPath = '/$bucket/$testKey';
      await _dio.head(objPath, options: _signedOptions('HEAD', objPath));
    } on Exception catch (e) {
      throw StorageException(message: '无 HEAD 权限: $e', cause: e);
    }

    // 5. GET — test read permission.
    try {
      final objPath = '/$bucket/$testKey';
      await _dio.get(objPath, options: _signedOptions('GET', objPath));
    } on Exception catch (e) {
      throw StorageException(message: '无读取权限: $e', cause: e);
    }

    // 6. Cleanup.
    try {
      final objPath = '/$bucket/$testKey';
      await _dio.delete(objPath, options: _signedOptions('DELETE', objPath));
    } catch (_) {}

    return '连接成功，权限正常';
  }

  Future<void> putObject(
    String key,
    Uint8List data, {
    Map<String, String>? metadata,
    String? contentType,
  }) async {
    _ensureConfigured();
    _log.info('PUT $key (${data.length} bytes)');
    try {
      final body = data;
      final sha = sha256.convert(body).toString();
      final extraHeaders = <String, String>{
        'Content-Type': contentType ?? 'application/octet-stream',
        'Content-Length': body.length.toString(),
        'x-amz-content-sha256': sha,
      };
      if (metadata != null) {
        for (final e in metadata.entries) {
          extraHeaders['x-amz-meta-${e.key}'] = e.value;
        }
      }
      await _dio.put(
        '/${_config!.bucketName}/$key',
        data: Stream.value(body),
        options: _signedOptions(
          'PUT',
          '/${_config!.bucketName}/$key',
          headers: extraHeaders,
          payloadHash: sha,
        ),
      );
    } catch (e) {
      throw StorageException(message: 'PUT failed: $key — $e', cause: e);
    }
  }

  Future<Uint8List> getObject(String key) async {
    _ensureConfigured();
    try {
      final path = '/${_config!.bucketName}/$key';
      final signed = _signedOptions('GET', path);
      signed.responseType = ResponseType.bytes;
      final r = await _dio.get(path, options: signed);
      return Uint8List.fromList(r.data is List<int> ? r.data as List<int> : []);
    } catch (e) {
      throw StorageException(message: 'GET failed: $key — $e', cause: e);
    }
  }

  /// Opens a streaming GET response for [key].
  ///
  /// Callers consume the stream once; used to hash large objects during
  /// upload verification without buffering the whole body in memory.
  Future<Stream<List<int>>> openObjectStream(String key) async {
    _ensureConfigured();
    try {
      final path = '/${_config!.bucketName}/$key';
      final signed = _signedOptions('GET', path);
      signed.responseType = ResponseType.stream;
      final r = await _dio.get<ResponseBody>(path, options: signed);
      final body = r.data;
      if (body == null) return const Stream<List<int>>.empty();
      return body.stream.handleError((Object error, StackTrace stackTrace) {
        throw StorageException(
          message: 'GET stream failed: $key',
          cause: error,
        );
      });
    } catch (e) {
      throw StorageException(message: 'GET failed: $key — $e', cause: e);
    }
  }

  Future<Map<String, String>> headObject(String key) async {
    final head = await headObjectInfo(key);
    return head.metadata;
  }

  /// HEADs an object and returns both user metadata and `Content-Length`.
  /// Callers use the length to bound downloads before issuing a GET.
  Future<S3ObjectHead> headObjectInfo(String key) async {
    _ensureConfigured();
    try {
      final path = '/${_config!.bucketName}/$key';
      final r = await _dio.head(path, options: _signedOptions('HEAD', path));
      final meta = <String, String>{};
      r.headers.forEach((n, v) {
        if (n.startsWith('x-amz-meta-')) meta[n] = v.join(',');
      });
      final lengthRaw = r.headers.value('content-length');
      final contentLength = int.tryParse(lengthRaw ?? '');
      return S3ObjectHead(metadata: meta, contentLength: contentLength);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) {
        throw StorageException(message: 'Object not found: $key', cause: e);
      }
      throw StorageException(message: 'HEAD failed: $key — $e', cause: e);
    } catch (e) {
      throw StorageException(message: 'HEAD failed: $key — $e', cause: e);
    }
  }

  /// Check if an object exists in S3.
  /// Returns `true` on 200, `false` on 404/403 (some S3 servers return 403
  /// instead of 404 to avoid leaking object existence), throws on other errors.
  Future<bool> objectExists(String key) async {
    _ensureConfigured();
    try {
      final path = '/${_config!.bucketName}/$key';
      await _dio.head(path, options: _signedOptions('HEAD', path));
      return true;
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 404 || status == 403) return false;
      throw StorageException(message: 'HEAD failed: $key — $e', cause: e);
    }
  }

  /// Like [objectExists], but only a 404 means "not found". A 403 (unknown
  /// whether the object exists) or other failure throws, so callers that must
  /// not overwrite existing data can refuse instead of guessing.
  Future<bool> objectExistsStrict(String key) async {
    _ensureConfigured();
    try {
      final path = '/${_config!.bucketName}/$key';
      await _dio.head(path, options: _signedOptions('HEAD', path));
      return true;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return false;
      throw StorageException(message: 'HEAD failed: $key — $e', cause: e);
    } on Exception catch (e) {
      throw StorageException(message: 'HEAD failed: $key — $e', cause: e);
    }
  }

  Future<void> deleteObject(String key) async {
    _ensureConfigured();
    try {
      final path = '/${_config!.bucketName}/$key';
      await _dio.delete(path, options: _signedOptions('DELETE', path));
      _log.info('DELETED: $key');
    } catch (e) {
      throw StorageException(message: 'DELETE failed: $key — $e', cause: e);
    }
  }

  // ── Multipart upload ──

  /// Initiate a multipart upload. Returns the new uploadId.
  ///
  /// All object metadata (x-amz-meta-*) must be supplied here — part
  /// requests cannot carry it.
  Future<String> initiateMultipartUpload(
    String key, {
    Map<String, String>? metadata,
    String? contentType,
  }) async {
    _ensureConfigured();
    _log.info('MULTIPART INIT: $key');
    try {
      final path = '/${_config!.bucketName}/$key?uploads';
      final empty = Uint8List(0);
      final sha = sha256.convert(empty).toString();
      final extraHeaders = <String, String>{
        'Content-Type': contentType ?? 'application/octet-stream',
        'Content-Length': '0',
        'x-amz-content-sha256': sha,
      };
      if (metadata != null) {
        for (final e in metadata.entries) {
          extraHeaders['x-amz-meta-${e.key}'] = e.value;
        }
      }
      final r = await _dio.post(
        path,
        data: Stream.value(empty),
        options: _signedOptions(
          'POST',
          path,
          headers: extraHeaders,
          payloadHash: sha,
        ),
      );
      final body = r.data is String ? r.data as String : r.data.toString();
      final uploadId = XmlDocument.parse(body)
          .getElement('InitiateMultipartUploadResult')
          ?.getElement('UploadId')
          ?.innerText;
      if (uploadId == null || uploadId.isEmpty) {
        throw const FormatException('Missing UploadId in initiate response');
      }
      return uploadId;
    } on Exception catch (e) {
      throw StorageException(
        message: 'Initiate multipart failed: $key — $e',
        cause: e,
      );
    }
  }

  /// Upload one part of a multipart upload. Returns the part's ETag
  /// (quotes included) for [completeMultipartUpload].
  Future<String> uploadPart(
    String key,
    String uploadId,
    int partNumber,
    Uint8List data,
  ) async {
    _ensureConfigured();
    try {
      final path =
          '/${_config!.bucketName}/$key?partNumber=$partNumber&uploadId=$uploadId';
      final sha = sha256.convert(data).toString();
      final r = await _dio.put(
        path,
        data: Stream.value(data),
        options: _signedOptions(
          'PUT',
          path,
          headers: {
            'Content-Length': data.length.toString(),
            'x-amz-content-sha256': sha,
          },
          payloadHash: sha,
        ),
      );
      final etag = r.headers.value('etag');
      if (etag == null || etag.isEmpty) {
        throw const FormatException('Missing ETag in UploadPart response');
      }
      return etag;
    } on Exception catch (e) {
      throw StorageException(
        message: 'UploadPart failed: $key#$partNumber — $e',
        cause: e,
      );
    }
  }

  /// Complete a multipart upload, committing all uploaded parts into the
  /// final object. [parts] must list every part number with the ETag the
  /// server returned for it, in ascending part order.
  Future<void> completeMultipartUpload(
    String key,
    String uploadId,
    List<S3Part> parts,
  ) async {
    _ensureConfigured();
    try {
      final path = '/${_config!.bucketName}/$key?uploadId=$uploadId';
      final builder = XmlBuilder();
      builder.element(
        'CompleteMultipartUpload',
        nest: () {
          for (final p in parts) {
            builder.element(
              'Part',
              nest: () {
                builder.element('PartNumber', nest: p.partNumber);
                builder.element('ETag', nest: p.etag);
              },
            );
          }
        },
      );
      final body = Uint8List.fromList(
        utf8.encode(builder.buildDocument().toString()),
      );
      final sha = sha256.convert(body).toString();
      await _dio.post(
        path,
        data: Stream.value(body),
        options: _signedOptions(
          'POST',
          path,
          headers: {
            'Content-Type': 'application/xml',
            'Content-Length': body.length.toString(),
            'x-amz-content-sha256': sha,
          },
          payloadHash: sha,
        ),
      );
      _log.info('MULTIPART COMPLETE: $key (${parts.length} parts)');
    } on Exception catch (e) {
      throw StorageException(
        message: 'Complete multipart failed: $key — $e',
        cause: e,
      );
    }
  }

  /// Abort a multipart upload, discarding uploaded parts.
  ///
  /// Call on any failure or cancellation so orphaned parts don't linger in
  /// the bucket. If the abort itself fails, a bucket lifecycle rule
  /// (AbortIncompleteMultipartUpload) is the safety net.
  Future<void> abortMultipartUpload(String key, String uploadId) async {
    _ensureConfigured();
    try {
      final path = '/${_config!.bucketName}/$key?uploadId=$uploadId';
      await _dio.delete(path, options: _signedOptions('DELETE', path));
      _log.info('MULTIPART ABORT: $key');
    } on Exception catch (e) {
      throw StorageException(
        message: 'Abort multipart failed: $key — $e',
        cause: e,
      );
    }
  }

  /// List objects under [prefix]. Returns all matching objects (paginated internally).
  Future<List<S3Object>> listObjects(String prefix) async {
    _ensureConfigured();
    final results = <S3Object>[];
    String? continuationToken;

    do {
      final queryParts = <String>[
        'list-type=2',
        'prefix=$prefix',
        'max-keys=1000',
      ];
      if (continuationToken != null) {
        queryParts.add('continuation-token=$continuationToken');
      }
      // Sort for consistent signing.
      queryParts.sort();
      final query = queryParts.join('&');
      final path = '/${_config!.bucketName}?$query';

      try {
        final r = await _dio.get(path, options: _signedOptions('GET', path));
        final body = r.data is String ? r.data as String : r.data.toString();
        final doc = XmlDocument.parse(body);

        final listBucketResult = doc.getElement('ListBucketResult');
        if (listBucketResult == null) break;

        final isTruncated =
            listBucketResult.getElement('IsTruncated')?.innerText == 'true';
        continuationToken = isTruncated
            ? listBucketResult.getElement('NextContinuationToken')?.innerText
            : null;

        for (final contents in listBucketResult.findAllElements('Contents')) {
          final key = contents.getElement('Key')?.innerText ?? '';
          final size =
              int.tryParse(contents.getElement('Size')?.innerText ?? '0') ?? 0;
          final lastModified =
              contents.getElement('LastModified')?.innerText ?? '';
          if (key.endsWith('/')) continue; // skip folder markers
          results
              .add(S3Object(key: key, size: size, lastModified: lastModified));
        }
      } on DioException catch (e) {
        throw StorageException(
          message:
              'LIST failed: prefix=$prefix — HTTP ${e.response?.statusCode}: ${e.response?.data}',
          cause: e,
        );
      } on Exception catch (e) {
        throw StorageException(
          message: 'LIST failed: prefix=$prefix — $e',
          cause: e,
        );
      }
    } while (continuationToken != null);

    _log.info('LISTED ${results.length} objects under $prefix');
    return results;
  }

  // ── AWS Signature V4 ──

  Options _signedOptions(
    String method,
    String path, {
    Map<String, String>? headers,
    String? payloadHash,
  }) {
    final cfg = _config!;
    final host = Uri.parse(cfg.endpointUrl).host;
    final port = Uri.parse(cfg.endpointUrl).hasPort
        ? ':${Uri.parse(cfg.endpointUrl).port}'
        : '';
    final now = DateTime.now().toUtc();
    final amzDate = _fmt(now);
    final dateStamp =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}';
    const service = 's3';
    final region = cfg.region.isNotEmpty ? cfg.region : 'default';
    final contentSha256 = payloadHash ?? 'UNSIGNED-PAYLOAD';

    // Canonical headers (sorted alphabetically)
    final signedHdrs = <String, String>{'host': '$host$port'};
    if (headers != null) signedHdrs.addAll(headers);
    signedHdrs['x-amz-content-sha256'] = contentSha256;
    signedHdrs['x-amz-date'] = amzDate;

    final sortedKeys = signedHdrs.keys.toList()..sort();
    final canonicalHeaders = sortedKeys
        .map((k) => '${k.toLowerCase()}:${signedHdrs[k]!.trim()}')
        .join('\n');
    final signedHeadersStr = sortedKeys.map((k) => k.toLowerCase()).join(';');

    // Canonical request — split path and query string.
    // Encode query values to match Dio's URL encoding behavior.
    final parts = path.split('?');
    final canonicalPath = _uriEncodePath(parts[0]);
    var canonicalQuery = '';
    if (parts.length > 1) {
      final params = parts[1].split('&').map((p) {
        final eqIdx = p.indexOf('=');
        if (eqIdx >= 0) {
          final key = p.substring(0, eqIdx);
          final val = p.substring(eqIdx + 1);
          return '$key=${Uri.encodeComponent(val)}';
        }
        return p;
      }).toList()
        ..sort();
      canonicalQuery = params.join('&');
    }

    final canonicalRequest = [
      method,
      canonicalPath,
      canonicalQuery,
      '$canonicalHeaders\n',
      signedHeadersStr,
      contentSha256,
    ].join('\n');

    // String to sign
    const algorithm = 'AWS4-HMAC-SHA256';
    final credentialScope = '$dateStamp/$region/$service/aws4_request';
    final stringToSign = [
      algorithm,
      amzDate,
      credentialScope,
      sha256.convert(utf8.encode(canonicalRequest)).toString(),
    ].join('\n');

    // Signing key
    final kDate = Hmac(sha256, utf8.encode('AWS4${cfg.secretKey}'))
        .convert(utf8.encode(dateStamp))
        .bytes;
    final kRegion = Hmac(sha256, kDate).convert(utf8.encode(region)).bytes;
    final kService = Hmac(sha256, kRegion).convert(utf8.encode(service)).bytes;
    final signingKey =
        Hmac(sha256, kService).convert(utf8.encode('aws4_request')).bytes;

    // Signature
    final signature =
        Hmac(sha256, signingKey).convert(utf8.encode(stringToSign)).toString();

    // Authorization header
    final authHeader =
        '$algorithm Credential=${cfg.accessKey}/$credentialScope, SignedHeaders=$signedHeadersStr, Signature=$signature';

    return Options(
      method: method,
      headers: {
        ...signedHdrs,
        'Authorization': authHeader,
        'Content-Type': headers?['Content-Type'] ?? 'application/octet-stream',
      },
    );
  }

  String _uriEncodePath(String path) {
    return path
        .split('/')
        .map((seg) => seg.isEmpty ? '' : Uri.encodeComponent(seg))
        .join('/');
  }

  String _fmt(DateTime dt) {
    return '${dt.year}${dt.month.toString().padLeft(2, '0')}${dt.day.toString().padLeft(2, '0')}'
        'T${dt.hour.toString().padLeft(2, '0')}${dt.minute.toString().padLeft(2, '0')}${dt.second.toString().padLeft(2, '0')}Z';
  }

  void _ensureConfigured() {
    if (_config == null) throw const StorageNotConfiguredException();
  }
}

/// Result of a HEAD request: user metadata plus size when the server
/// provided `Content-Length`.
class S3ObjectHead {
  const S3ObjectHead({required this.metadata, this.contentLength});

  final Map<String, String> metadata;
  final int? contentLength;
}

/// Minimal representation of an S3 object from ListObjects.
class S3Object {
  final String key;
  final int size;
  final String lastModified;

  const S3Object({
    required this.key,
    required this.size,
    required this.lastModified,
  });
}

/// One uploaded part of a multipart upload: its 1-based number and the
/// ETag the server returned when it was stored.
class S3Part {
  final int partNumber;
  final String etag;

  const S3Part(this.partNumber, this.etag);
}

/// Correlated object keys for one device prefix and one file id.
class S3KeySet {
  const S3KeySet({
    required this.deviceId,
    required this.originalKey,
    required this.thumbnailKey,
    required this.previewKey,
  });

  final String? deviceId;
  final String originalKey;
  final String thumbnailKey;
  final String previewKey;
}
