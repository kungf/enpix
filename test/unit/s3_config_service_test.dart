import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/device_service.dart';
import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/services/storage/s3_service.dart';

class _MockCredentialService extends Mock implements CredentialService {}

class _MockS3Service extends Mock implements S3Service {}

class _MockDeviceService extends Mock implements DeviceService {}

void main() {
  setUpAll(() {
    registerFallbackValue(
      const StorageConfig(
        endpointUrl: '',
        bucketName: '',
        region: '',
        accessKey: '',
        secretKey: '',
        updatedAt: 0,
      ),
    );
  });

  test('ensureConfigured configures current and legacy device ids', () async {
    final cred = _MockCredentialService();
    final s3 = _MockS3Service();
    final devices = _MockDeviceService();
    when(() => s3.isConfigured).thenReturn(false);
    when(() => cred.loadS3Credentials()).thenAnswer(
      (_) async => (accessKey: 'AK', secretKey: 'SK'),
    );
    when(() => cred.getS3Endpoint())
        .thenAnswer((_) async => 'https://s3.example.com');
    when(() => cred.getS3Bucket()).thenAnswer((_) async => 'bucket');
    when(() => cred.getS3Region()).thenAnswer((_) async => 'us-east-1');
    when(() => cred.getS3UsePathStyle()).thenAnswer((_) async => false);
    when(() => cred.getPathPrefix()).thenAnswer((_) async => '');
    when(() => devices.getDevicePathId()).thenAnswer(
      (_) async => '3f0c2a4e-9b1d-4c7a-8e2f-1234567890ab',
    );
    when(() => devices.getLegacyDevicePathIds()).thenAnswer(
      (_) async => const ['wyang-iphone8'],
    );
    when(
      () => s3.configure(
        any(),
        kekFingerprint: any(named: 'kekFingerprint'),
        deviceId: any(named: 'deviceId'),
      ),
    ).thenReturn(null);

    final result = await S3ConfigService(cred, s3, devices).ensureConfigured();

    expect(result, S3ConfigResult.configured);
    final configured = verify(
      () => s3.configure(
        captureAny(),
        kekFingerprint: '',
        deviceId: '3f0c2a4e-9b1d-4c7a-8e2f-1234567890ab',
      ),
    ).captured.single as StorageConfig;
    expect(configured.usePathStyle, isFalse);
    final legacy = verify(() => s3.setLegacyDeviceIds(captureAny())).captured;
    expect(legacy.single, ['wyang-iphone8']);
  });
}
