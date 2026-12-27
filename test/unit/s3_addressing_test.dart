import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/services/crypto/keystore_sync.dart';
import 'package:enpix/services/storage/s3_service.dart';
import 'package:enpix/services/storage/s3_signer.dart';

import '../helpers/fake_s3_adapter.dart';

String? _header(CapturedRequest request, String name) {
  for (final entry in request.headers.entries) {
    if (entry.key.toLowerCase() == name.toLowerCase()) {
      return entry.value?.toString();
    }
  }
  return null;
}

void main() {
  const xmlHeaders = {'Content-Type': 'application/xml'};
  const xmlInitiate = '<InitiateMultipartUploadResult>'
      '<UploadId>uid-1</UploadId></InitiateMultipartUploadResult>';
  const listXml = '<ListBucketResult>'
      '<IsTruncated>false</IsTruncated>'
      '<Contents><Key>enpix/a.enc</Key><Size>4</Size>'
      '<LastModified>2026-01-01T00:00:00.000Z</LastModified></Contents>'
      '</ListBucketResult>';

  late FakeS3Adapter adapter;
  late S3Service s3;

  void configure({required bool usePathStyle}) {
    adapter = FakeS3Adapter();
    final dio = Dio(BaseOptions(baseUrl: 'https://s3.example.com'));
    dio.httpClientAdapter = adapter;
    s3 = S3Service(dio: dio);
    s3.configure(
      StorageConfig(
        endpointUrl: 'https://s3.example.com',
        bucketName: 'photos',
        region: 'us-east-1',
        accessKey: 'AK',
        secretKey: 'SK',
        usePathStyle: usePathStyle,
        updatedAt: 0,
      ),
    );
  }

  group('S3Service addressing', () {
    test('path-style puts bucket in path and signs endpoint host', () async {
      configure(usePathStyle: true);
      adapter.queueResponse(const ScriptedResponse(200));

      await s3.putObject('enpix/a.enc', Uint8List.fromList([1, 2, 3, 4]));

      final request = adapter.requests.single;
      expect(request.uri.host, 's3.example.com');
      expect(request.uri.path, '/photos/enpix/a.enc');
      expect(_header(request, 'host'), 's3.example.com');
      expect(
        _header(request, 'authorization'),
        contains('Credential=AK/'),
      );
    });

    test('virtual-hosted puts bucket in host and signs it', () async {
      configure(usePathStyle: false);
      adapter.queueResponse(const ScriptedResponse(200));

      await s3.putObject('enpix/a.enc', Uint8List.fromList([1, 2, 3, 4]));

      final request = adapter.requests.single;
      expect(request.uri.host, 'photos.s3.example.com');
      expect(request.uri.path, '/enpix/a.enc');
      expect(_header(request, 'host'), 'photos.s3.example.com');
      expect(
        _header(request, 'authorization'),
        contains('Credential=AK/'),
      );
    });

    test('virtual-hosted lists bucket at root with bucket host', () async {
      configure(usePathStyle: false);
      adapter.queueResponse(
        const ScriptedResponse(200, body: listXml, headers: xmlHeaders),
      );

      final objects = await s3.listObjects('enpix/');

      expect(objects.single.key, 'enpix/a.enc');
      final request = adapter.requests.single;
      expect(request.uri.host, 'photos.s3.example.com');
      expect(request.uri.path, '/');
      expect(request.uri.queryParameters['list-type'], '2');
      expect(request.uri.queryParameters['prefix'], 'enpix/');
      expect(_header(request, 'host'), 'photos.s3.example.com');
    });

    test('virtual-hosted HEAD uses object path without bucket', () async {
      configure(usePathStyle: false);
      adapter.queueResponse(
        const ScriptedResponse(
          200,
          headers: {
            'content-length': '4',
            'x-amz-meta-hash': 'h',
          },
        ),
      );

      final head = await s3.headObjectInfo('enpix/a.enc');

      expect(head.contentLength, 4);
      expect(head.metadata['x-amz-meta-hash'], 'h');
      final request = adapter.requests.single;
      expect(request.method, 'HEAD');
      expect(request.uri.host, 'photos.s3.example.com');
      expect(request.uri.path, '/enpix/a.enc');
    });

    test('virtual-hosted multipart uses bucket host for every request',
        () async {
      configure(usePathStyle: false);
      adapter.queueResponse(
        const ScriptedResponse(200, body: xmlInitiate, headers: xmlHeaders),
      );
      adapter.queueResponse(
        const ScriptedResponse(200, headers: {'etag': '"e1"'}),
      );
      adapter.queueResponse(const ScriptedResponse(200));
      adapter.queueResponse(const ScriptedResponse(204));

      final uploadId = await s3.initiateMultipartUpload('big.enc');
      await s3.uploadPart('big.enc', uploadId, 1, Uint8List(4));
      await s3.completeMultipartUpload(
        'big.enc',
        uploadId,
        const [S3Part(1, '"e1"')],
      );
      await s3.abortMultipartUpload('big.enc', uploadId);

      expect(adapter.requests, hasLength(4));
      for (final request in adapter.requests) {
        expect(request.uri.host, 'photos.s3.example.com');
        expect(request.uri.path, '/big.enc');
        expect(_header(request, 'host'), 'photos.s3.example.com');
      }
      expect(adapter.requests[0].method, 'POST');
      expect(adapter.requests[0].uri.queryParameters, {'uploads': ''});
      expect(adapter.requests[1].method, 'PUT');
      expect(
        adapter.requests[1].uri.queryParameters,
        {'partNumber': '1', 'uploadId': 'uid-1'},
      );
      expect(adapter.requests[3].method, 'DELETE');
      expect(adapter.requests[3].uri.queryParameters, {'uploadId': 'uid-1'});
    });

    test('virtual-hosted preserves explicit port in host header and URL',
        () async {
      adapter = FakeS3Adapter()..queueResponse(const ScriptedResponse(200));
      final dio = Dio(BaseOptions(baseUrl: 'http://localhost:9000'));
      dio.httpClientAdapter = adapter;
      s3 = S3Service(dio: dio);
      s3.configure(
        const StorageConfig(
          endpointUrl: 'http://localhost:9000',
          bucketName: 'photos',
          region: 'us-east-1',
          accessKey: 'AK',
          secretKey: 'SK',
          usePathStyle: false,
          updatedAt: 0,
        ),
      );

      await s3.putObject('a.enc', Uint8List(1));

      final request = adapter.requests.single;
      expect(request.uri.host, 'photos.localhost');
      expect(request.uri.port, 9000);
      expect(request.uri.path, '/a.enc');
      expect(_header(request, 'host'), 'photos.localhost:9000');
    });
  });

  group('copyObject', () {
    const copyOk = '<CopyObjectResult><ETag>"etag"</ETag></CopyObjectResult>';

    test('copies server-side preserving metadata headers', () async {
      configure(usePathStyle: true);
      adapter.queueResponse(
        const ScriptedResponse(200, body: copyOk, headers: xmlHeaders),
      );

      await s3.copyObject('enpix/a#b.enc', 'enpix/.trash/a#b.enc');

      final request = adapter.requests.single;
      expect(request.method, 'PUT');
      expect(
        request.uri.toString(),
        contains('/photos/enpix/.trash/a%23b.enc'),
      );
      expect(
        _header(request, 'x-amz-copy-source'),
        '/photos/enpix/a%23b.enc',
      );
      expect(_header(request, 'x-amz-metadata-directive'), 'COPY');
      expect(
        _header(request, 'authorization'),
        contains('x-amz-copy-source'),
      );
    });

    test('rejects a 200 response containing an embedded Error', () async {
      configure(usePathStyle: true);
      adapter.queueResponse(
        const ScriptedResponse(
          200,
          body:
              '<Error><Code>InternalError</Code><Message>copy failed</Message>'
              '</Error>',
          headers: xmlHeaders,
        ),
      );

      await expectLater(
        s3.copyObject('enpix/a.enc', 'enpix/.trash/a.enc'),
        throwsA(isA<StorageException>()),
      );
    });

    test('rejects a 200 response without CopyObjectResult', () async {
      configure(usePathStyle: true);
      adapter.queueResponse(
        const ScriptedResponse(200, body: '<Other/>', headers: xmlHeaders),
      );

      await expectLater(
        s3.copyObject('enpix/a.enc', 'enpix/.trash/a.enc'),
        throwsA(isA<StorageException>()),
      );
    });
  });

  group('putObjectIfAbsent', () {
    test('sends If-None-Match: * and returns true on success', () async {
      configure(usePathStyle: true);
      adapter.queueResponse(const ScriptedResponse(200));

      final written = await s3.putObjectIfAbsent(
        keystorePath,
        Uint8List.fromList([1, 2, 3]),
      );

      expect(written, isTrue);
      final request = adapter.requests.single;
      expect(request.method, 'PUT');
      expect(_header(request, 'if-none-match'), '*');
      expect(
        _header(request, 'authorization'),
        contains(
          'SignedHeaders=content-length;content-type;host;'
          'if-none-match;x-amz-content-sha256;x-amz-date',
        ),
      );
    });

    test('returns false on precondition failure 412/409', () async {
      configure(usePathStyle: true);
      adapter.queueResponse(const ScriptedResponse(412));
      adapter.queueResponse(const ScriptedResponse(409));

      expect(
        await s3.putObjectIfAbsent(keystorePath, Uint8List(1)),
        isFalse,
      );
      expect(
        await s3.putObjectIfAbsent(keystorePath, Uint8List(1)),
        isFalse,
      );
    });

    test('throws on other errors', () async {
      configure(usePathStyle: true);
      adapter.queueResponse(const ScriptedResponse(403));

      await expectLater(
        s3.putObjectIfAbsent(keystorePath, Uint8List(1)),
        throwsA(isA<StorageException>()),
      );
    });
  });

  group('S3Signer canonicalizeQuery', () {
    test('normalizes bare flags and sorts parameters', () {
      expect(S3Signer.canonicalizeQuery('uploads'), 'uploads=');
      expect(
        S3Signer.canonicalizeQuery('uploadId=abc&partNumber=1'),
        'partNumber=1&uploadId=abc',
      );
      expect(
        S3Signer.canonicalizeQuery('prefix=enpix/a b&list-type=2'),
        'list-type=2&prefix=enpix%2Fa%20b',
      );
    });

    test('encodes reserved RFC3986 characters and opaque tokens', () {
      expect(
        S3Signer.canonicalizeQueryParams({
          'uploadId': 'abc+def/ghi==',
          'partNumber': '1',
        }),
        'partNumber=1&uploadId=abc%2Bdef%2Fghi%3D%3D',
      );
      expect(
        S3Signer.uriEncode("!'()*~-_.+ "),
        '%21%27%28%29%2A~-_.%2B%20',
      );
    });
  });

  group('reserved characters and IPv6', () {
    test('encodes reserved key characters in path and signature', () async {
      configure(usePathStyle: true);
      adapter.queueResponse(const ScriptedResponse(200));

      await s3.putObject(
        'enpix/a#b?c+d e.enc',
        Uint8List.fromList([1]),
      );

      final request = adapter.requests.single;
      expect(
        request.uri.toString(),
        contains('/photos/enpix/a%23b%3Fc%2Bd%20e.enc'),
      );
      expect(request.uri.fragment, isEmpty);
    });

    test('encodes opaque uploadId in URL and query', () async {
      configure(usePathStyle: true);
      adapter.queueResponse(
        const ScriptedResponse(200, headers: {'etag': '"e1"'}),
      );

      await s3.uploadPart(
        'enpix/a.enc',
        'abc+def/ghi==',
        1,
        Uint8List(1),
      );

      final request = adapter.requests.single;
      final uri = request.uri.toString();
      expect(uri, contains('partNumber=1'));
      expect(uri, contains('uploadId=abc%2Bdef%2Fghi%3D%3D'));
      expect(
        request.uri.queryParameters['uploadId'],
        'abc+def/ghi==',
      );
    });

    test('encodes continuation token round-trip across pages', () async {
      configure(usePathStyle: true);
      const firstPage = '<ListBucketResult>'
          '<IsTruncated>true</IsTruncated>'
          '<NextContinuationToken>tok+en/==</NextContinuationToken>'
          '<Contents><Key>enpix/a.enc</Key><Size>1</Size>'
          '<LastModified>2026-01-01T00:00:00.000Z</LastModified></Contents>'
          '</ListBucketResult>';
      const secondPage = '<ListBucketResult>'
          '<IsTruncated>false</IsTruncated>'
          '<Contents><Key>enpix/b.enc</Key><Size>1</Size>'
          '<LastModified>2026-01-01T00:00:00.000Z</LastModified></Contents>'
          '</ListBucketResult>';
      adapter.queueResponse(
        const ScriptedResponse(200, body: firstPage, headers: xmlHeaders),
      );
      adapter.queueResponse(
        const ScriptedResponse(200, body: secondPage, headers: xmlHeaders),
      );

      final objects = await s3.listObjects('enpix/a+b');

      expect(objects.map((o) => o.key), ['enpix/a.enc', 'enpix/b.enc']);
      expect(
        adapter.requests.first.uri.toString(),
        contains('prefix=enpix%2Fa%2Bb'),
      );
      expect(
        adapter.requests.first.uri.queryParameters['prefix'],
        'enpix/a+b',
      );
      expect(
        adapter.requests[1].uri.toString(),
        contains('continuation-token=tok%2Ben%2F%3D%3D'),
      );
      expect(
        adapter.requests[1].uri.queryParameters['continuation-token'],
        'tok+en/==',
      );
    });

    test('brackets IPv6 hosts for path-style requests', () async {
      adapter = FakeS3Adapter()..queueResponse(const ScriptedResponse(200));
      final dio = Dio(BaseOptions(baseUrl: 'http://[::1]:9000'));
      dio.httpClientAdapter = adapter;
      s3 = S3Service(dio: dio);
      s3.configure(
        const StorageConfig(
          endpointUrl: 'http://[::1]:9000',
          bucketName: 'photos',
          region: 'us-east-1',
          accessKey: 'AK',
          secretKey: 'SK',
          usePathStyle: true,
          updatedAt: 0,
        ),
      );

      await s3.putObject('a.enc', Uint8List(1));

      final request = adapter.requests.single;
      expect(
        request.uri.toString(),
        startsWith('http://[::1]:9000/photos/a.enc'),
      );
      expect(_header(request, 'host'), '[::1]:9000');
    });
  });
}
