import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

/// A single scripted HTTP response returned by [FakeS3Adapter].
class ScriptedResponse {
  final int statusCode;
  final String body;
  final List<int>? bodyBytes;
  final Map<String, String> headers;

  const ScriptedResponse(
    this.statusCode, {
    this.body = '',
    this.bodyBytes,
    this.headers = const {},
  });
}

/// One HTTP request captured by [FakeS3Adapter].
class CapturedRequest {
  final String method;
  final Uri uri;
  final Map<String, dynamic> headers;
  final Uint8List body;

  const CapturedRequest({
    required this.method,
    required this.uri,
    required this.headers,
    required this.body,
  });
}

/// One object stored in the adapter's in-memory object map.
class FakeStoredObject {
  FakeStoredObject({
    required this.key,
    required this.bytes,
    required this.metadata,
  });

  final String key;
  Uint8List bytes;
  final Map<String, String> metadata;
}

class _PendingUpload {
  _PendingUpload({required this.path, required this.metadata});

  final String path;
  final Map<String, String> metadata;
  final Map<int, Uint8List> parts = {};
}

/// Fake Dio [HttpClientAdapter] that records every request and answers
/// from a scripted response queue — lets S3Service and UploadService tests
/// exercise the real signing/HTTP layer without a network.
///
/// Responses are consumed in order; a request beyond the script throws unless
/// [captureObjects] is enabled. In capture mode, successful PUT/initiate/
/// part/complete calls are stored in [objects], and HEAD/GET/DELETE/PUT
/// requests beyond the script are answered from that in-memory store. This
/// lets upload verification read back what was just uploaded without
/// duplicating every scripted response.
class FakeS3Adapter implements HttpClientAdapter {
  final List<ScriptedResponse> _responses;
  final requests = <CapturedRequest>[];
  final Map<String, FakeStoredObject> objects = {};
  final Map<String, _PendingUpload> _uploads = {};

  bool captureObjects = false;

  /// Omit `Content-Length` from dynamic HEAD responses (some proxies do).
  bool omitHeadContentLength = false;

  /// Emit one retryable stream error on the next dynamic GET body.
  bool failNextGetBodyOnce = false;

  /// Optional hook called after recording a request and before responding.
  /// Tests can mutate [objects] here to simulate a server that accepted a PUT
  /// but stored corrupt bytes or stripped metadata.
  void Function(CapturedRequest request, Map<String, FakeStoredObject> objects)?
      onRequest;

  FakeS3Adapter([Iterable<ScriptedResponse> responses = const []])
      : _responses = List.of(responses);

  /// Append a response to the end of the script queue.
  void queueResponse(ScriptedResponse response) => _responses.add(response);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final builder = BytesBuilder();
    if (requestStream != null) {
      await for (final chunk in requestStream) {
        builder.add(chunk);
      }
    }
    final request = CapturedRequest(
      method: options.method,
      uri: options.uri,
      headers: options.headers,
      body: Uint8List.fromList(builder.takeBytes()),
    );
    requests.add(request);
    onRequest?.call(request, objects);

    final ScriptedResponse response;
    if (_responses.isNotEmpty) {
      response = _responses.removeAt(0);
      if (captureObjects &&
          response.statusCode >= 200 &&
          response.statusCode < 300) {
        _captureSuccess(request, response);
      }
    } else if (captureObjects) {
      final dynamicResponse = _handleDynamic(request);
      if (dynamicResponse == null) {
        throw StateError(
          'No scripted response for ${options.method} ${options.uri}',
        );
      }
      response = dynamicResponse;
    } else {
      throw StateError(
        'No scripted response for ${options.method} ${options.uri}',
      );
    }

    final bytes = response.bodyBytes != null
        ? Uint8List.fromList(response.bodyBytes!)
        : Uint8List.fromList(utf8.encode(response.body));
    final responseHeaders = response.headers.map((k, v) => MapEntry(k, [v]));
    if (captureObjects &&
        request.method == 'GET' &&
        response.statusCode == 200 &&
        failNextGetBodyOnce) {
      failNextGetBodyOnce = false;
      return ResponseBody(
        Stream<Uint8List>.error(const HttpException('connection reset')),
        response.statusCode,
        headers: responseHeaders,
      );
    }
    return ResponseBody(
      Stream.value(bytes),
      response.statusCode,
      headers: responseHeaders,
    );
  }

  ScriptedResponse? _handleDynamic(CapturedRequest request) {
    switch (request.method) {
      case 'HEAD':
        final object = objects[_objectPath(request)];
        if (object == null) return const ScriptedResponse(404);
        return ScriptedResponse(
          200,
          headers: {
            ...object.metadata,
            if (!omitHeadContentLength)
              'content-length': '${object.bytes.length}',
          },
        );
      case 'GET':
        final object = objects[_objectPath(request)];
        if (object == null) return const ScriptedResponse(404);
        return ScriptedResponse(
          200,
          bodyBytes: object.bytes,
          headers: {
            ...object.metadata,
            'content-length': '${object.bytes.length}',
          },
        );
      case 'PUT':
        if (request.uri.queryParameters.containsKey('uploadId') ||
            request.uri.queryParameters.containsKey('partNumber')) {
          return null;
        }
        _storeObject(_objectPath(request), request.body, request.headers);
        return const ScriptedResponse(200);
      case 'DELETE':
        final uploadId = request.uri.queryParameters['uploadId'];
        if (uploadId != null) {
          _uploads.remove(uploadId);
        } else {
          objects.remove(_objectPath(request));
        }
        return const ScriptedResponse(204);
    }
    return null;
  }

  void _captureSuccess(CapturedRequest request, ScriptedResponse response) {
    final method = request.method.toUpperCase();
    final query = request.uri.queryParameters;
    if (method == 'PUT') {
      final uploadId = query['uploadId'];
      final partNumber = int.tryParse(query['partNumber'] ?? '');
      if (uploadId != null && partNumber != null) {
        _uploads[uploadId]?.parts[partNumber] =
            Uint8List.fromList(request.body);
        return;
      }
      _storeObject(_objectPath(request), request.body, request.headers);
      return;
    }
    if (method == 'POST') {
      if (query.containsKey('uploads')) {
        final match =
            RegExp(r'<UploadId>(.*?)</UploadId>').firstMatch(response.body);
        final uploadId = match?.group(1);
        if (uploadId == null || uploadId.isEmpty) return;
        _uploads[uploadId] = _PendingUpload(
          path: _objectPath(request),
          metadata: _metadataFromHeaders(request.headers),
        );
        return;
      }
      final uploadId = query['uploadId'];
      if (uploadId != null) {
        final upload = _uploads.remove(uploadId);
        if (upload == null) return;
        final parts = upload.parts.entries.toList()
          ..sort((a, b) => a.key.compareTo(b.key));
        final combined = BytesBuilder();
        for (final part in parts) {
          combined.add(part.value);
        }
        objects[upload.path] = FakeStoredObject(
          key: upload.path,
          bytes: combined.takeBytes(),
          metadata: Map<String, String>.of(upload.metadata),
        );
      }
      return;
    }
    if (method == 'DELETE') {
      final uploadId = query['uploadId'];
      if (uploadId != null) {
        _uploads.remove(uploadId);
      } else {
        objects.remove(_objectPath(request));
      }
    }
  }

  /// S3 keys are stored decoded so requests with percent-encoded reserved
  /// characters resolve to the same logical object.
  String _objectPath(CapturedRequest request) =>
      Uri.decodeFull(request.uri.path);

  void _storeObject(
    String path,
    Uint8List bytes,
    Map<String, dynamic> headers,
  ) {
    objects[path] = FakeStoredObject(
      key: path,
      bytes: Uint8List.fromList(bytes),
      metadata: _metadataFromHeaders(headers),
    );
  }

  Map<String, String> _metadataFromHeaders(Map<String, dynamic> headers) {
    final result = <String, String>{};
    headers.forEach((key, value) {
      final lower = key.toLowerCase();
      if (!lower.startsWith('x-amz-meta-')) return;
      result[lower] = value is List ? value.join(',') : value.toString();
    });
    return result;
  }

  @override
  void close({bool force = false}) {}
}
