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
import 's3_connection_diagnostics.dart';
import 's3_key_layout.dart';
import 's3_models.dart';
import 's3_signer.dart';

export 's3_connection_diagnostics.dart';
export 's3_models.dart';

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
  DateTime? _lastServerTime;

  /// Server `Date` header observed on the most recent LIST response, in UTC.
  /// Callers use it instead of the device clock for retention decisions.
  DateTime? get lastServerTime => _lastServerTime;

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

  /// Test S3 connection and required permissions. Returns a summary string
  /// on success; throws [StorageException] when any check fails.
  Future<String> testConnection() async {
    final report = await diagnoseConnection();
    if (!report.allOk) {
      throw StorageException(message: report.failureSummary);
    }
    return '连接成功，权限正常';
  }

  /// Runs all permission probes and returns a per-check report.
  Future<S3ConnectionReport> diagnoseConnection() {
    _ensureConfigured();
    return S3ConnectionDiagnostics(this).run();
  }

  Future<void> headBucket() async {
    _ensureConfigured();
    final path = _bucketPath();
    try {
      await _dio.head(_requestUrl(path), options: _signedOptions('HEAD', path));
    } on Exception catch (e) {
      throw StorageException(message: 'HEAD bucket failed: $e', cause: e);
    }
  }

  Future<void> listBucketProbe() async {
    _ensureConfigured();
    final path = _bucketPath();
    const query = {
      'list-type': '2',
      'prefix': 'enpix/',
      'max-keys': '1',
    };
    try {
      await _dio.get(
        _requestUrl(path, query),
        options: _signedOptions('GET', path, query: query),
      );
    } on Exception catch (e) {
      throw StorageException(message: 'LIST failed: $e', cause: e);
    }
  }

  Future<void> putObject(
    String key,
    Uint8List data, {
    Map<String, String>? metadata,
    String? contentType,
  }) async {
    await _putObject(
      key,
      data,
      metadata: metadata,
      contentType: contentType,
    );
  }

  /// PUT only if the object does not already exist via `If-None-Match: *`.
  /// Returns false when the server reports a precondition failure (412/409).
  Future<bool> putObjectIfAbsent(
    String key,
    Uint8List data, {
    String? contentType,
  }) async {
    try {
      await _putObject(
        key,
        data,
        contentType: contentType,
        ifNoneMatch: '*',
      );
      return true;
    } on StorageException catch (e) {
      final cause = e.cause;
      if (cause is DioException) {
        final status = cause.response?.statusCode;
        if (status == 412 || status == 409) return false;
      }
      rethrow;
    }
  }

  Future<void> _putObject(
    String key,
    Uint8List data, {
    Map<String, String>? metadata,
    String? contentType,
    String? ifNoneMatch,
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
        if (ifNoneMatch != null) 'If-None-Match': ifNoneMatch,
      };
      if (metadata != null) {
        for (final e in metadata.entries) {
          extraHeaders['x-amz-meta-${e.key}'] = e.value;
        }
      }
      final path = _objectPath(key);
      await _dio.put(
        _requestUrl(path),
        data: Stream.value(body),
        options: _signedOptions(
          'PUT',
          path,
          headers: extraHeaders,
          payloadHash: sha,
        ),
      );
    } catch (e) {
      throw StorageException(message: 'PUT failed: $key — $e', cause: e);
    }
  }

  /// Server-side copy of [sourceKey] to [destinationKey], preserving metadata
  /// (including encrypted metadata and DEK headers).
  Future<void> copyObject(String sourceKey, String destinationKey) async {
    _ensureConfigured();
    _log.info('COPY $sourceKey -> $destinationKey');
    try {
      final path = _objectPath(destinationKey);
      final empty = Uint8List(0);
      final sha = sha256.convert(empty).toString();
      final encodedBucket = S3Signer.uriEncode(_config!.bucketName);
      final encodedSourceKey =
          sourceKey.split('/').map(S3Signer.uriEncode).join('/');
      final headers = <String, String>{
        'x-amz-copy-source': '/$encodedBucket/$encodedSourceKey',
        'x-amz-metadata-directive': 'COPY',
        'Content-Length': '0',
        'x-amz-content-sha256': sha,
      };
      final response = await _dio.put(
        _requestUrl(path),
        data: Stream.value(empty),
        options: _signedOptions(
          'PUT',
          path,
          headers: headers,
          payloadHash: sha,
        ),
      );
      _verifyCopyResponse(response.data);
    } on StorageException {
      rethrow;
    } catch (e) {
      throw StorageException(
        message: 'COPY failed: $sourceKey -> $destinationKey — $e',
        cause: e,
      );
    }
  }

  /// CopyObject may return HTTP 200 with an embedded `<Error>` document for
  /// failures that happen after the response starts. A success response must
  /// contain `<CopyObjectResult>`.
  static void _verifyCopyResponse(Object? data) {
    final body = data is String ? data : (data?.toString() ?? '');
    if (body.trim().isEmpty) {
      throw const StorageException(message: 'COPY failed: empty response body');
    }
    final XmlDocument doc;
    try {
      doc = XmlDocument.parse(body);
    } on XmlParserException catch (e) {
      throw StorageException(
        message: 'COPY failed: malformed XML response',
        cause: e,
      );
    }
    final error = doc.getElement('Error');
    if (error != null) {
      final code = error.getElement('Code')?.innerText ?? 'Error';
      final message = error.getElement('Message')?.innerText ?? '';
      throw StorageException(
        message: 'COPY failed: $code${message.isEmpty ? '' : ' — $message'}',
      );
    }
    if (doc.getElement('CopyObjectResult') == null) {
      throw const StorageException(
        message: 'COPY failed: missing CopyObjectResult',
      );
    }
  }

  Future<Uint8List> getObject(String key) async {
    _ensureConfigured();
    try {
      final path = _objectPath(key);
      final signed = _signedOptions('GET', path);
      signed.responseType = ResponseType.bytes;
      final r = await _dio.get(_requestUrl(path), options: signed);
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
      final path = _objectPath(key);
      final signed = _signedOptions('GET', path);
      signed.responseType = ResponseType.stream;
      final r = await _dio.get<ResponseBody>(
        _requestUrl(path),
        options: signed,
      );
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
      final path = _objectPath(key);
      final r = await _dio.head(
        _requestUrl(path),
        options: _signedOptions('HEAD', path),
      );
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
      final path = _objectPath(key);
      await _dio.head(
        _requestUrl(path),
        options: _signedOptions('HEAD', path),
      );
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
      final path = _objectPath(key);
      await _dio.head(
        _requestUrl(path),
        options: _signedOptions('HEAD', path),
      );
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
      final path = _objectPath(key);
      await _dio.delete(
        _requestUrl(path),
        options: _signedOptions('DELETE', path),
      );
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
      final path = _objectPath(key);
      const query = {'uploads': ''};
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
        _requestUrl(path, query),
        data: Stream.value(empty),
        options: _signedOptions(
          'POST',
          path,
          query: query,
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
      final path = _objectPath(key);
      final query = {
        'partNumber': '$partNumber',
        'uploadId': uploadId,
      };
      final sha = sha256.convert(data).toString();
      final r = await _dio.put(
        _requestUrl(path, query),
        data: Stream.value(data),
        options: _signedOptions(
          'PUT',
          path,
          query: query,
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
      final path = _objectPath(key);
      final query = {'uploadId': uploadId};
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
        _requestUrl(path, query),
        data: Stream.value(body),
        options: _signedOptions(
          'POST',
          path,
          query: query,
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
      final path = _objectPath(key);
      final query = {'uploadId': uploadId};
      await _dio.delete(
        _requestUrl(path, query),
        options: _signedOptions('DELETE', path, query: query),
      );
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
      final query = <String, String>{
        'list-type': '2',
        'prefix': prefix,
        'max-keys': '1000',
        if (continuationToken != null) 'continuation-token': continuationToken,
      };
      final path = _bucketPath();

      try {
        final r = await _dio.get(
          _requestUrl(path, query),
          options: _signedOptions('GET', path, query: query),
        );
        final dateHeader = r.headers.value('date');
        if (dateHeader != null) {
          try {
            _lastServerTime = HttpDate.parse(dateHeader).toUtc();
          } on HttpException {
            // Ignore malformed server Date; retention falls back to local time.
          }
        }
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

  // ── Addressing & signing ──

  String _addressingHost(Uri endpoint) {
    if (_config!.usePathStyle) return endpoint.host;
    return '${_config!.bucketName}.${endpoint.host}';
  }

  String _requestUrl(String logicalPath, [Map<String, String>? query]) {
    final endpoint = Uri.parse(_config!.endpointUrl);
    final host = _formatHost(_addressingHost(endpoint));
    final port = endpoint.hasPort ? ':${endpoint.port}' : '';
    final encodedPath = S3Signer.encodePath(logicalPath);
    final canonicalQuery = S3Signer.canonicalizeQueryParams(query ?? const {});
    final suffix = canonicalQuery.isEmpty ? '' : '?$canonicalQuery';
    return '${endpoint.scheme}://$host$port$encodedPath$suffix';
  }

  String _signedHost() {
    final endpoint = Uri.parse(_config!.endpointUrl);
    final host = _formatHost(_addressingHost(endpoint));
    return endpoint.hasPort ? '$host:${endpoint.port}' : host;
  }

  static String _formatHost(String host) {
    if (host.contains(':') && !host.startsWith('[')) return '[$host]';
    return host;
  }

  /// Release the underlying HTTP client. Useful for short-lived probe clients.
  void close() {
    _dio.close(force: true);
  }

  String _objectPath(String key) {
    if (_config!.usePathStyle) {
      return '/${_config!.bucketName}/$key';
    }
    return '/$key';
  }

  String _bucketPath() {
    return _config!.usePathStyle ? '/${_config!.bucketName}' : '/';
  }

  Options _signedOptions(
    String method,
    String logicalPath, {
    Map<String, String>? query,
    Map<String, String>? headers,
    String? payloadHash,
  }) {
    return S3Signer.sign(
      config: _config!,
      method: method,
      encodedPath: S3Signer.encodePath(logicalPath),
      canonicalQuery: S3Signer.canonicalizeQueryParams(query ?? const {}),
      host: _signedHost(),
      headers: headers,
      payloadHash: payloadHash,
    );
  }

  void _ensureConfigured() {
    if (_config == null) throw const StorageNotConfiguredException();
  }
}
