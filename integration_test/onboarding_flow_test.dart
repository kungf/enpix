/// On-device E2E for first-run onboarding and keystore-based recovery:
/// fresh install -> onboarding wizard (storage + password) -> keystore
/// uploaded to S3 -> local reset -> restore the Master Key from the cloud.
///
/// Run:
///   flutter test integration_test/onboarding_flow_test.dart \
///     -d `<device-id>` \
///     --dart-define=S3_ACCESS_KEY=minioadmin \
///     --dart-define=S3_SECRET_KEY=minioadmin \
///     --dart-define=S3_BUCKET=enpix-onboard
library;

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:enpix/app.dart';
import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/crypto/keystore_sync.dart';
import 'package:enpix/services/storage/s3_service.dart';

const String _endpoint = String.fromEnvironment(
  'S3_ENDPOINT',
  defaultValue: 'http://localhost:9000',
);
const String _bucket = String.fromEnvironment(
  'S3_BUCKET',
  defaultValue: 'enpix-onboard',
);
const String _accessKey = String.fromEnvironment('S3_ACCESS_KEY');
const String _secretKey = String.fromEnvironment('S3_SECRET_KEY');
const String _region = String.fromEnvironment(
  'S3_REGION',
  defaultValue: 'us-east-1',
);

/// Poll for [finder] with real-time pumping (async crypto/network work is
/// not tied to Flutter frames).
Future<void> _waitFor(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 200));
    if (finder.evaluate().isNotEmpty) return;
  }
  fail('Timed out waiting for $finder');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('first-run onboarding uploads keystore and restores vault', (
    tester,
  ) async {
    expect(_accessKey, isNotEmpty, reason: 'pass --dart-define=S3_ACCESS_KEY');
    expect(_secretKey, isNotEmpty, reason: 'pass --dart-define=S3_SECRET_KEY');

    await tester.pumpWidget(const ProviderScope(child: EnpixApp()));
    await _waitFor(tester, find.text('开始设置'));
    print('ITEST: welcome shown');

    // Welcome step.
    await tester.tap(find.text('开始设置'));
    await _waitFor(tester, find.text('连接你的存储'));
    print('ITEST: storage step shown');

    // Storage step — requires a bucket without an existing keystore.
    await tester.enterText(
      find.byKey(const Key('onboarding_endpoint')),
      _endpoint,
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_bucket')),
      _bucket,
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_region')),
      _region,
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_access_key')),
      _accessKey,
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_secret_key')),
      _secretKey,
    );
    await tester.tap(find.byKey(const Key('onboarding_storage_submit')));
    await _waitFor(tester, find.text('设置加密密码'));
    print('ITEST: password step shown');

    // Password step — real Argon2id probing + keystore upload.
    await tester.tap(find.byKey(const Key('onboarding_set_password')));
    await _waitFor(tester, find.byType(TextField));
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(2));
    await tester.enterText(fields.at(0), 'onboarding-pw-123');
    await tester.enterText(fields.at(1), 'onboarding-pw-123');
    await tester.tap(find.widgetWithText(FilledButton, '设置'));
    await _waitFor(tester, find.text('备份你的照片'));
    print('ITEST: password set + keystore synced');

    // Permission step — finish without triggering the system photo prompt.
    await tester.tap(find.text('稍后再说'));
    await _waitFor(tester, find.text('云端'));
    print('ITEST: onboarding completed, main shown');

    // Verify real Keychain material + S3 keystore round-trip.
    final cred = CredentialService(
      CryptoService(),
      const FlutterSecureStorage(
        iOptions: IOSOptions(
          accessibility: KeychainAccessibility.unlocked_this_device,
        ),
        aOptions: AndroidOptions(
          encryptedSharedPreferences: true,
          resetOnError: true,
        ),
      ),
    );
    expect(await cred.hasPassphrase(), isTrue);
    await cred.unlockWithPassphrase('onboarding-pw-123');
    print('ITEST: passphrase unlock succeeded');
    final mkBefore = Uint8List.fromList(cred.sessionMasterKey!);
    expect(mkBefore.length, 32);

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
    expect(await s3.objectExists(keystorePath), isTrue);
    final payload = await s3.getObject(keystorePath);
    print('ITEST: keystore downloaded from S3');

    // Simulate a new device: wipe local keys and restore from S3.
    await cred.resetAll();
    expect(await cred.hasUnlockMaterial(), isFalse);
    await cred.restoreFromKeystore('onboarding-pw-123', payload);
    expect(cred.sessionMasterKey, equals(mkBefore));
    print('ITEST: vault restored from keystore');
  });
}
