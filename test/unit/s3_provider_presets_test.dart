import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/storage/s3_provider_presets.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('S3ProviderCatalog', () {
    test('loads the five supported providers from the bundled asset', () async {
      final raw = await rootBundle.loadString(
        'assets/presets/s3_providers.json',
      );
      final catalog = S3ProviderCatalog.fromJsonString(raw);

      expect(
        catalog.providers.map((p) => p.id).toList(),
        ['minio', 'aws', 'aliyun', 'tencent', 'volcengine'],
      );
      expect(
        catalog.providers.map((p) => p.name),
        contains('火山引擎 TOS（火山云）'),
      );
    });

    test('preset templates resolve region and preserve path style', () {
      final catalog = S3ProviderCatalog.fromJsonString(
        '{"providers":['
        '{"id":"minio","name":"MinIO","endpoint_url":"http://localhost:9000",'
        '"region":"us-east-1","use_path_style":true,"description":"d"},'
        '{"id":"aliyun","name":"阿里云 OSS",'
        '"endpoint_url":"https://s3.oss-{region}.aliyuncs.com",'
        '"region":"cn-hangzhou","use_path_style":false,"description":"d",'
        '"setup_hint":"h"}'
        ']}',
      );
      final minio = catalog.providers[0];
      final aliyun = catalog.providers[1];

      expect(minio.usePathStyle, isTrue);
      expect(aliyun.usePathStyle, isFalse);
      expect(aliyun.setupHint, 'h');
      expect(
        aliyun.resolveEndpoint(),
        'https://s3.oss-cn-hangzhou.aliyuncs.com',
      );
      expect(
        aliyun.resolveEndpoint(region: 'cn-shanghai'),
        'https://s3.oss-cn-shanghai.aliyuncs.com',
      );
      expect(
        aliyun.resolveEndpoint(region: '  '),
        'https://s3.oss-cn-hangzhou.aliyuncs.com',
      );
      expect(
        minio.resolveEndpoint(region: 'eu-west-1'),
        'http://localhost:9000',
      );
    });

    test('matches saved endpoints back to a preset and region', () {
      final catalog = S3ProviderCatalog.fromJsonString(
        '{"providers":['
        '{"id":"minio","name":"MinIO","endpoint_url":"http://localhost:9000",'
        '"region":"us-east-1","use_path_style":true,"description":"d"},'
        '{"id":"aws","name":"AWS",'
        '"endpoint_url":"https://s3.{region}.amazonaws.com",'
        '"region":"us-east-1","use_path_style":false,"description":"d"},'
        '{"id":"aliyun","name":"OSS",'
        '"endpoint_url":"https://s3.oss-{region}.aliyuncs.com",'
        '"region":"cn-hangzhou","use_path_style":false,"description":"d"},'
        '{"id":"tencent","name":"COS",'
        '"endpoint_url":"https://cos.{region}.myqcloud.com",'
        '"region":"ap-guangzhou","use_path_style":false,"description":"d"},'
        '{"id":"volcengine","name":"TOS",'
        '"endpoint_url":"https://tos-s3-{region}.volces.com",'
        '"region":"cn-beijing","use_path_style":false,"description":"d"}'
        ']}',
      );

      final aws = catalog.matchEndpoint('https://s3.us-west-2.amazonaws.com/');
      expect(aws?.preset.id, 'aws');
      expect(aws?.region, 'us-west-2');

      final oss = catalog.matchEndpoint(
        'https://s3.oss-cn-shanghai.aliyuncs.com',
      );
      expect(oss?.preset.id, 'aliyun');
      expect(oss?.region, 'cn-shanghai');

      final cos =
          catalog.matchEndpoint('https://cos.ap-guangzhou.myqcloud.com');
      expect(cos?.preset.id, 'tencent');
      expect(cos?.region, 'ap-guangzhou');

      final tos = catalog.matchEndpoint('https://tos-s3-cn-beijing.volces.com');
      expect(tos?.preset.id, 'volcengine');
      expect(tos?.region, 'cn-beijing');

      final minio = catalog.matchEndpoint('http://localhost:9000/');
      expect(minio?.preset.id, 'minio');

      expect(catalog.matchEndpoint('https://saved.example.com'), isNull);
    });

    test('rejects malformed presets JSON', () {
      expect(
        () => S3ProviderCatalog.fromJsonString('{"providers":"nope"}'),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('validateS3Endpoint', () {
    test('accepts https and localhost http endpoints', () {
      expect(
        validateS3Endpoint('https://s3.oss-cn-hangzhou.aliyuncs.com'),
        isNull,
      );
      expect(validateS3Endpoint('http://localhost:9000'), isNull);
      expect(validateS3Endpoint('http://127.0.0.1:9000'), isNull);
    });

    test('rejects invalid, insecure, and unresolved template endpoints', () {
      expect(validateS3Endpoint('not a url'), 'Endpoint 格式不正确');
      expect(
        validateS3Endpoint('http://s3.example.com'),
        'Endpoint 必须使用 HTTPS（本地 MinIO 可使用 HTTP）',
      );
      final placeholder = validateS3Endpoint(
        'https://s3.oss-{region}.aliyuncs.com',
      );
      expect(placeholder, isNotNull);
      expect(placeholder, contains('占位符'));
    });

    test('rejects userinfo, query, fragment, and path components', () {
      expect(validateS3Endpoint('https://user:pass@s3.example.com'), isNotNull);
      expect(
        validateS3Endpoint('https://s3.example.com?x=1'),
        'Endpoint 格式不正确',
      );
      expect(
        validateS3Endpoint('https://s3.example.com#frag'),
        'Endpoint 格式不正确',
      );
      expect(
        validateS3Endpoint('https://s3.example.com/minio'),
        'Endpoint 格式不正确',
      );
      expect(validateS3Endpoint('http://[::1]:9000'), isNull);
      expect(validateS3Endpoint('https://not a url'), 'Endpoint 格式不正确');
    });
  });

  group('validateS3Region', () {
    test('accepts blank or alphanumeric hyphenated regions', () {
      expect(validateS3Region(''), isNull);
      expect(validateS3Region('  '), isNull);
      expect(validateS3Region('us-east-1'), isNull);
      expect(validateS3Region('cn-hangzhou'), isNull);
      expect(validateS3Region('ap-guangzhou'), isNull);
    });

    test('rejects regions with spaces or unexpected characters', () {
      expect(validateS3Region('us east 1'), isNotNull);
      expect(validateS3Region('us_east_1'), isNotNull);
      expect(validateS3Region('../region'), isNotNull);
    });
  });

  group('validateS3BucketForAddressing', () {
    test('allows path-style with dotted buckets and IPv6 endpoints', () {
      expect(
        validateS3BucketForAddressing(
          bucket: 'my.dotted.bucket',
          usePathStyle: true,
          endpoint: 'http://[::1]:9000',
        ),
        isNull,
      );
    });

    test('rejects dotted buckets with virtual-hosted style', () {
      final error = validateS3BucketForAddressing(
        bucket: 'my.dotted.bucket',
        usePathStyle: false,
        endpoint: 'https://s3.example.com',
      );
      expect(error, contains('Path-style'));
    });

    test('rejects IPv6 endpoints with virtual-hosted style', () {
      final error = validateS3BucketForAddressing(
        bucket: 'photos',
        usePathStyle: false,
        endpoint: 'http://[::1]:9000',
      );
      expect(error, contains('IPv6'));
      expect(
        validateS3BucketForAddressing(
          bucket: 'photos',
          usePathStyle: false,
          endpoint: 'https://s3.example.com',
        ),
        isNull,
      );
    });
  });
}
