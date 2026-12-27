/// On-device E2E for T4 S3 connection diagnostics: runs every permission
/// probe (HEAD/LIST/PUT/HEAD object/GET/DELETE/multipart) against a real
/// S3-compatible endpoint from the iOS Simulator.
///
/// Run:
///   flutter test integration_test/s3_diagnostics_device_test.dart \
///     -d `<device-id>` \
///     --dart-define=S3_ACCESS_KEY=minioadmin \
///     --dart-define=S3_SECRET_KEY=minioadmin
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/services/storage/s3_service.dart';

const String _endpoint = String.fromEnvironment(
  'S3_ENDPOINT',
  defaultValue: 'http://localhost:9000',
);
const String _bucket = String.fromEnvironment(
  'S3_BUCKET',
  defaultValue: 'enpix-test',
);
const String _accessKey = String.fromEnvironment('S3_ACCESS_KEY');
const String _secretKey = String.fromEnvironment('S3_SECRET_KEY');
const String _region = String.fromEnvironment(
  'S3_REGION',
  defaultValue: 'us-east-1',
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('connection diagnostics pass all permission checks',
      (tester) async {
    expect(_accessKey, isNotEmpty, reason: 'pass --dart-define=S3_ACCESS_KEY');
    expect(_secretKey, isNotEmpty, reason: 'pass --dart-define=S3_SECRET_KEY');

    final s3 = S3Service()
      ..configure(
        StorageConfig(
          endpointUrl: _endpoint,
          bucketName: _bucket,
          region: _region,
          accessKey: _accessKey,
          secretKey: _secretKey,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );

    final report = await s3.diagnoseConnection();

    expect(
      report.checks.map((check) => check.id).toList(),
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
    expect(
      report.failedChecks.map((c) => '${c.label}: ${c.detail}').join('; '),
      isEmpty,
      reason: 'all S3 permissions should pass',
    );
    expect(report.allOk, isTrue);
  });
}
