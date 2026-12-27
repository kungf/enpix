import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/services/storage/s3_service.dart';

import '../helpers/fake_s3_adapter.dart';

void main() {
  const xmlHeaders = {'Content-Type': 'application/xml'};
  const xmlInitiate = '<InitiateMultipartUploadResult>'
      '<UploadId>uid-1</UploadId></InitiateMultipartUploadResult>';

  late FakeS3Adapter adapter;
  late S3Service s3;

  setUp(() {
    adapter = FakeS3Adapter();
    final dio = Dio(BaseOptions(baseUrl: 'https://s3.example.com'));
    dio.httpClientAdapter = adapter;
    s3 = S3Service(dio: dio);
    s3.configure(
      const StorageConfig(
        endpointUrl: 'https://s3.example.com',
        bucketName: 'photos',
        region: 'us-east-1',
        accessKey: 'AK',
        secretKey: 'SK',
        updatedAt: 0,
      ),
    );
  });

  void queueHealthyChecks({bool failMultipartInit = false}) {
    adapter.queueResponse(const ScriptedResponse(200)); // HEAD bucket
    adapter.queueResponse(const ScriptedResponse(200)); // LIST
    adapter.queueResponse(const ScriptedResponse(200)); // PUT test object
    adapter.queueResponse(
      const ScriptedResponse(200, headers: {'content-length': '4'}),
    ); // HEAD object
    adapter.queueResponse(
      ScriptedResponse(200, bodyBytes: Uint8List.fromList([1, 2, 3, 4])),
    ); // GET object
    adapter.queueResponse(const ScriptedResponse(204)); // DELETE object
    adapter.queueResponse(
      ScriptedResponse(
        failMultipartInit ? 403 : 200,
        body: failMultipartInit ? '' : xmlInitiate,
        headers: xmlHeaders,
      ),
    ); // initiate multipart
    if (!failMultipartInit) {
      adapter.queueResponse(
        const ScriptedResponse(200, headers: {'etag': '"e1"'}),
      ); // upload part
      adapter.queueResponse(const ScriptedResponse(204)); // abort
    }
  }

  group('S3ConnectionDiagnostics', () {
    test('reports every permission check individually when healthy', () async {
      queueHealthyChecks();

      final report = await s3.diagnoseConnection();

      expect(
        report.checks.map((c) => c.id).toList(),
        [
          'head_bucket',
          'list',
          'put',
          'head_object',
          'get',
          'delete',
          'multipart',
        ],
      );
      expect(report.allOk, isTrue);
      expect(report.checks.every((c) => c.state == S3CheckState.passed), true);
      expect(report.failedChecks, isEmpty);
      expect(adapter.requests, hasLength(9));
      expect(adapter.requests[0].method, 'HEAD');
      expect(adapter.requests[0].uri.path, '/photos');
      expect(adapter.requests[1].method, 'GET');
      expect(adapter.requests[1].uri.queryParameters['list-type'], '2');
      expect(adapter.requests[1].uri.queryParameters['prefix'], 'enpix/');
      expect(adapter.requests[1].uri.queryParameters['max-keys'], '1');
      expect(
        adapter.requests[2].uri.path,
        matches(
          RegExp(r'^/photos/enpix/\.sys/\.connection-test-\d+-\d+$'),
        ),
      );
      expect(adapter.requests.last.method, 'DELETE');
      expect(adapter.requests.last.uri.queryParameters['uploadId'], 'uid-1');
    });

    test('testConnection succeeds with a summary when all checks pass',
        () async {
      queueHealthyChecks();

      final message = await s3.testConnection();

      expect(message, '连接成功，权限正常');
    });

    test('keeps running after LIST fails and reports that check as failed',
        () async {
      adapter.queueResponse(const ScriptedResponse(200)); // HEAD bucket
      adapter.queueResponse(const ScriptedResponse(403)); // LIST
      adapter.queueResponse(const ScriptedResponse(200)); // PUT
      adapter.queueResponse(
        const ScriptedResponse(200, headers: {'content-length': '4'}),
      ); // HEAD object
      adapter.queueResponse(
        ScriptedResponse(200, bodyBytes: Uint8List.fromList([1, 2, 3, 4])),
      ); // GET
      adapter.queueResponse(const ScriptedResponse(204)); // DELETE
      adapter.queueResponse(
        const ScriptedResponse(200, body: xmlInitiate, headers: xmlHeaders),
      );
      adapter.queueResponse(
        const ScriptedResponse(200, headers: {'etag': '"e1"'}),
      );
      adapter.queueResponse(const ScriptedResponse(204));

      final report = await s3.diagnoseConnection();

      expect(report.allOk, isFalse);
      expect(report.failedChecks.map((c) => c.id), ['list']);
      expect(report.failedChecks.single.detail, contains('403'));
      expect(
        report.checks.where((c) => c.id != 'list').every(
              (c) => c.state == S3CheckState.passed,
            ),
        isTrue,
      );
      expect(report.failureSummary, contains('LIST'));
    });

    test('skips dependent checks when the bucket connection fails', () async {
      adapter.queueResponse(const ScriptedResponse(403));

      final report = await s3.diagnoseConnection();

      expect(adapter.requests, hasLength(1));
      expect(report.allOk, isFalse);
      expect(report.checks.first.id, 'head_bucket');
      expect(report.checks.first.state, S3CheckState.failed);
      expect(
        report.checks.skip(1).every((c) => c.state == S3CheckState.skipped),
        isTrue,
      );
    });

    test('testConnection throws StorageException when any check fails',
        () async {
      adapter.queueResponse(const ScriptedResponse(403));

      await expectLater(
        s3.testConnection(),
        throwsA(
          isA<StorageException>().having(
            (e) => e.message,
            'message',
            contains('HEAD Bucket'),
          ),
        ),
      );
    });

    test('reports a multipart failure after object checks pass', () async {
      queueHealthyChecks(failMultipartInit: true);

      final report = await s3.diagnoseConnection();

      expect(report.allOk, isFalse);
      expect(report.failedChecks.map((c) => c.id), ['multipart']);
      expect(report.failedChecks.single.detail, contains('403'));
    });

    test('aborts the multipart upload when uploadPart fails', () async {
      adapter.queueResponse(const ScriptedResponse(200)); // HEAD bucket
      adapter.queueResponse(const ScriptedResponse(200)); // LIST
      adapter.queueResponse(const ScriptedResponse(200)); // PUT
      adapter.queueResponse(
        const ScriptedResponse(200, headers: {'content-length': '4'}),
      ); // HEAD object
      adapter.queueResponse(
        ScriptedResponse(200, bodyBytes: Uint8List.fromList([1, 2, 3, 4])),
      ); // GET
      adapter.queueResponse(const ScriptedResponse(204)); // DELETE
      adapter.queueResponse(
        const ScriptedResponse(200, body: xmlInitiate, headers: xmlHeaders),
      ); // initiate
      adapter.queueResponse(const ScriptedResponse(403)); // uploadPart fails
      adapter.queueResponse(const ScriptedResponse(204)); // abort

      final report = await s3.diagnoseConnection();

      expect(report.failedChecks.map((c) => c.id), ['multipart']);
      expect(report.failedChecks.single.detail, contains('403'));
      expect(adapter.requests, hasLength(9));
      expect(adapter.requests.last.method, 'DELETE');
      expect(adapter.requests.last.uri.queryParameters['uploadId'], 'uid-1');
    });

    test('fails HEAD check when object size does not match', () async {
      adapter.queueResponse(const ScriptedResponse(200)); // HEAD bucket
      adapter.queueResponse(const ScriptedResponse(200)); // LIST
      adapter.queueResponse(const ScriptedResponse(200)); // PUT
      adapter.queueResponse(
        const ScriptedResponse(200, headers: {'content-length': '5'}),
      ); // HEAD object mismatch
      adapter.queueResponse(
        ScriptedResponse(200, bodyBytes: Uint8List.fromList([1, 2, 3, 4])),
      ); // GET
      adapter.queueResponse(const ScriptedResponse(204)); // DELETE
      adapter.queueResponse(
        const ScriptedResponse(200, body: xmlInitiate, headers: xmlHeaders),
      );
      adapter.queueResponse(
        const ScriptedResponse(200, headers: {'etag': '"e1"'}),
      );
      adapter.queueResponse(const ScriptedResponse(204));

      final report = await s3.diagnoseConnection();

      expect(report.allOk, isFalse);
      expect(report.failedChecks.map((c) => c.id), ['head_object']);
      expect(report.failedChecks.single.detail, '对象大小不一致');
    });

    test('fails GET check when downloaded bytes do not match', () async {
      adapter.queueResponse(const ScriptedResponse(200)); // HEAD bucket
      adapter.queueResponse(const ScriptedResponse(200)); // LIST
      adapter.queueResponse(const ScriptedResponse(200)); // PUT
      adapter.queueResponse(
        const ScriptedResponse(200, headers: {'content-length': '4'}),
      ); // HEAD object
      adapter.queueResponse(
        ScriptedResponse(200, bodyBytes: Uint8List.fromList([1, 2, 3, 5])),
      ); // GET mismatch
      adapter.queueResponse(const ScriptedResponse(204)); // DELETE
      adapter.queueResponse(
        const ScriptedResponse(200, body: xmlInitiate, headers: xmlHeaders),
      );
      adapter.queueResponse(
        const ScriptedResponse(200, headers: {'etag': '"e1"'}),
      );
      adapter.queueResponse(const ScriptedResponse(204));

      final report = await s3.diagnoseConnection();

      expect(report.allOk, isFalse);
      expect(report.failedChecks.map((c) => c.id), ['get']);
      expect(report.failedChecks.single.detail, '读取内容与写入不一致');
    });
  });
}
