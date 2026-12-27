import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/presentation/screens/onboarding/onboarding_screen.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/crypto/keystore_sync.dart';
import 'package:enpix/services/device_service.dart';
import 'package:enpix/services/media/photo_permission_service.dart';
import 'package:enpix/services/onboarding/onboarding_service.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/storage/s3_service.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

/// Deterministic stand-in for Argon2id/XChaCha20 so widget tests stay fast
/// under the fake clock.
class _FakeCrypto extends CryptoService {
  @override
  Uint8List generateSalt() => Uint8List(16);

  int masterKeyCalls = 0;

  @override
  Uint8List generateMasterKey() {
    masterKeyCalls++;
    return Uint8List.fromList(List.filled(32, 9));
  }

  @override
  Future<({int memory, int ops})> probeArgon2Params(
    String passphrase,
    Uint8List salt,
  ) async =>
      (memory: 1, ops: 1);

  @override
  Future<Uint8List> deriveKekWithParams(
    String passphrase,
    Uint8List salt, {
    required int memory,
    required int iterations,
  }) async =>
      Uint8List.fromList(List.filled(32, 3));

  @override
  Future<String> computeFingerprint(List<int> kek) async => 'fake-fingerprint';

  @override
  Future<Uint8List> wrapKey(Uint8List key, Uint8List kek) async =>
      Uint8List.fromList([...key, ...kek]);

  bool failUnwrap = false;

  @override
  Future<Uint8List> unwrapKey(Uint8List wrapped, Uint8List kek) async {
    if (failUnwrap) throw Exception('bad key');
    return Uint8List.fromList(wrapped.sublist(0, 32));
  }

  @override
  void secureFree(Uint8List b) {}
}

class _FakeS3 extends S3Service {
  StorageConfig? configured;
  final putKeys = <String>[];
  bool failTest = false;
  bool failPut = false;
  bool remoteKeystoreExists = false;
  bool resetCalled = false;
  int testCalls = 0;

  @override
  void configure(
    StorageConfig config, {
    String? kekFingerprint,
    String? deviceId,
  }) {
    super.configure(config, kekFingerprint: kekFingerprint, deviceId: deviceId);
    configured = config;
  }

  @override
  void reset() {
    super.reset();
    resetCalled = true;
  }

  @override
  Future<bool> objectExists(String key) async => remoteKeystoreExists;

  @override
  Future<bool> objectExistsStrict(String key) async => remoteKeystoreExists;

  @override
  Future<String> testConnection() async {
    testCalls++;
    if (failTest) throw const StorageException(message: '无法连接: 测试失败');
    return '连接成功，权限正常';
  }

  @override
  Future<void> putObject(
    String key,
    Uint8List data, {
    Map<String, String>? metadata,
    String? contentType,
  }) async {
    if (failPut) throw const StorageException(message: '上传失败: 测试');
    putKeys.add(key);
  }

  Uint8List? keystorePayload;
  bool failGet = false;
  final getKeys = <String>[];

  @override
  Future<Uint8List> getObject(String key) async {
    getKeys.add(key);
    if (failGet) throw const StorageException(message: '下载失败: 测试');
    return keystorePayload ?? Uint8List(0);
  }
}

Uint8List _keystorePayload() {
  final json = jsonEncode({
    'v': 1,
    'salt': CryptoService.b64Encode(Uint8List(16)),
    'wrapped_master_key': CryptoService.b64Encode(Uint8List(72)),
    'argon2_memory': 32,
    'argon2_ops': 1,
  });
  return Uint8List.fromList(utf8.encode(json));
}

class _FakeDeviceService extends DeviceService {
  @override
  Future<String> getDevicePathId() async => 'test-device';

  @override
  Future<List<String>> getLegacyDevicePathIds() async => const [];
}

class _FakePermission implements PhotoPermissionService {
  bool granted = true;
  bool openedSettings = false;
  int calls = 0;

  @override
  Future<bool> request() async {
    calls++;
    return granted;
  }

  @override
  Future<void> openSettings() async {
    openedSettings = true;
  }
}

void main() {
  late _FakeSecureStorage storage;
  late Map<String, String> backing;
  late _FakeCrypto crypto;
  late CredentialService cred;
  late _FakeS3 s3;
  late _FakePermission permission;
  late OnboardingService onboarding;
  late ProviderContainer container;
  late int finishCalls;
  late bool backupStarted;

  setUp(() {
    backing = {};
    storage = _FakeSecureStorage();
    when(() => storage.read(key: any(named: 'key'))).thenAnswer(
      (inv) async => backing[inv.namedArguments[#key] as String],
    );
    when(
      () => storage.write(
        key: any(named: 'key'),
        value: any(named: 'value'),
      ),
    ).thenAnswer((inv) async {
      final key = inv.namedArguments[#key] as String;
      final value = inv.namedArguments[#value] as String?;
      if (value == null) {
        backing.remove(key);
      } else {
        backing[key] = value;
      }
    });
    when(() => storage.delete(key: any(named: 'key'))).thenAnswer(
      (inv) async => backing.remove(inv.namedArguments[#key] as String),
    );

    crypto = _FakeCrypto();
    cred = CredentialService(crypto, storage);
    s3 = _FakeS3();
    permission = _FakePermission();
    onboarding = OnboardingService(storage);
    finishCalls = 0;
    backupStarted = false;

    container = ProviderContainer(
      overrides: [
        credentialServiceProvider.overrideWithValue(cred),
        s3ServiceProvider.overrideWithValue(s3),
        deviceServiceProvider.overrideWithValue(_FakeDeviceService()),
        photoPermissionServiceProvider.overrideWithValue(permission),
        onboardingServiceProvider.overrideWithValue(onboarding),
        backupStarterProvider.overrideWithValue(() async {
          backupStarted = true;
        }),
      ],
    );
  });

  tearDown(() {
    container.dispose();
  });

  Future<void> pumpOnboarding(WidgetTester tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: OnboardingScreen(onFinished: () => finishCalls++),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> fillStorageStep(WidgetTester tester) async {
    await tester.enterText(
      find.byKey(const Key('onboarding_endpoint')),
      'https://s3.example.com',
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_bucket')),
      'photos',
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_region')),
      'auto',
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_access_key')),
      'AKIA_TEST',
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_secret_key')),
      'secret-key',
    );
    await tester.tap(find.byKey(const Key('onboarding_storage_submit')));
    await tester.pumpAndSettle();
  }

  Future<void> goToPasswordStep(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('onboarding_start')));
    await tester.pumpAndSettle();
    await fillStorageStep(tester);
  }

  Future<void> goToPermissionStep(WidgetTester tester) async {
    await goToPasswordStep(tester);
    await tester.tap(find.byKey(const Key('onboarding_set_password')));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(2));
    await tester.enterText(fields.at(0), 'password123');
    await tester.enterText(fields.at(1), 'password123');
    await tester.tap(find.widgetWithText(FilledButton, '设置'));
    await tester.pumpAndSettle();
  }

  Future<void> restoreFromCloud(
    WidgetTester tester, {
    String password = 'old-password1',
  }) async {
    await tester.tap(find.byKey(const Key('onboarding_restore')));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    expect(fields, findsOneWidget);
    await tester.enterText(fields, password);
    await tester.tap(find.widgetWithText(FilledButton, '确定'));
    await tester.pumpAndSettle();
  }

  testWidgets('restores an existing vault from the cloud keystore', (
    tester,
  ) async {
    s3.keystorePayload = _keystorePayload();
    await pumpOnboarding(tester);
    await goToPasswordStep(tester);
    await restoreFromCloud(tester);

    expect(find.text('备份你的照片'), findsOneWidget);
    expect(s3.getKeys, contains(keystorePath));
    expect(await cred.hasPassphrase(), isTrue);
    expect(await cred.hasDeviceKey(), isTrue);
    expect(await cred.isDeviceUnlockEnabled(), isTrue);
    // Restoring must not overwrite the existing cloud keystore.
    expect(s3.putKeys, isNot(contains(keystorePath)));
    expect(finishCalls, 0);
  });

  testWidgets('shows 密码错误 when restore password is wrong', (
    tester,
  ) async {
    s3.keystorePayload = _keystorePayload();
    crypto.failUnwrap = true;
    await pumpOnboarding(tester);
    await goToPasswordStep(tester);
    await restoreFromCloud(tester, password: 'wrong-password');

    expect(find.text('密码错误'), findsOneWidget);
    expect(find.text('备份你的照片'), findsNothing);
    expect(await cred.hasPassphrase(), isFalse);
    expect(await cred.hasDeviceKey(), isFalse);
  });

  testWidgets('shows 恢复失败 when the keystore cannot be downloaded', (
    tester,
  ) async {
    s3.failGet = true;
    await pumpOnboarding(tester);
    await goToPasswordStep(tester);
    await restoreFromCloud(tester);

    expect(find.textContaining('恢复失败'), findsOneWidget);
    expect(find.text('备份你的照片'), findsNothing);
  });

  testWidgets('completes the full onboarding flow', (tester) async {
    await pumpOnboarding(tester);
    expect(find.text('开始设置'), findsOneWidget);

    await goToPasswordStep(tester);
    expect(find.text('设置加密密码'), findsWidgets);
    expect(s3.configured?.endpointUrl, 'https://s3.example.com');
    expect(s3.configured?.bucketName, 'photos');
    expect(s3.configured?.region, 'auto');
    expect(await cred.getS3Endpoint(), 'https://s3.example.com');
    expect(await cred.getS3Bucket(), 'photos');
    expect(await cred.getS3Region(), 'auto');
    expect((await cred.loadS3Credentials())?.accessKey, 'AKIA_TEST');

    await tester.tap(find.byKey(const Key('onboarding_set_password')));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(2));
    await tester.enterText(fields.at(0), 'password123');
    await tester.enterText(fields.at(1), 'password123');
    await tester.tap(find.widgetWithText(FilledButton, '设置'));
    await tester.pumpAndSettle();

    expect(find.text('备份你的照片'), findsOneWidget);
    expect(await cred.hasPassphrase(), isTrue);
    expect(await cred.hasDeviceKey(), isTrue);
    expect(await cred.isDeviceUnlockEnabled(), isTrue);
    expect(backing.containsKey('device_kek_v1'), isTrue);
    expect(s3.putKeys, contains(keystorePath));
    expect(s3.putKeys, contains(warningPath));

    await tester.tap(find.byKey(const Key('onboarding_start_backup')));
    await tester.pumpAndSettle();

    expect(permission.calls, 1);
    expect(backupStarted, isTrue);
    expect(finishCalls, 1);
    expect(await onboarding.isCompleted(), isTrue);
  });

  testWidgets('shows connection error and stays on storage step', (
    tester,
  ) async {
    s3.failTest = true;
    await pumpOnboarding(tester);
    await tester.tap(find.byKey(const Key('onboarding_start')));
    await tester.pumpAndSettle();
    await fillStorageStep(tester);

    expect(find.text('连接你的存储'), findsOneWidget);
    expect(find.textContaining('无法连接'), findsOneWidget);
    expect(await cred.getS3Endpoint(), isNull);
    expect(s3.resetCalled, isTrue);
    expect(s3.isConfigured, isFalse);
    expect(finishCalls, 0);
  });

  testWidgets('rejects non-HTTPS remote endpoints', (tester) async {
    await pumpOnboarding(tester);
    await tester.tap(find.byKey(const Key('onboarding_start')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('onboarding_endpoint')),
      'http://s3.example.com',
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_bucket')),
      'photos',
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_access_key')),
      'AKIA_TEST',
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_secret_key')),
      'secret-key',
    );
    await tester.tap(find.byKey(const Key('onboarding_storage_submit')));
    await tester.pumpAndSettle();

    expect(find.textContaining('HTTPS'), findsOneWidget);
    expect(s3.testCalls, 0);
    expect(await cred.getS3Endpoint(), isNull);
  });

  testWidgets('allows localhost HTTP endpoints for MinIO', (tester) async {
    await pumpOnboarding(tester);
    await tester.tap(find.byKey(const Key('onboarding_start')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('onboarding_endpoint')),
      'http://localhost:9000',
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_bucket')),
      'photos',
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_access_key')),
      'AKIA_TEST',
    );
    await tester.enterText(
      find.byKey(const Key('onboarding_secret_key')),
      'secret-key',
    );
    await tester.tap(find.byKey(const Key('onboarding_storage_submit')));
    await tester.pumpAndSettle();

    expect(find.text('设置加密密码'), findsWidgets);
    expect(s3.configured?.endpointUrl, 'http://localhost:9000');
  });

  testWidgets('requires all storage fields before testing', (tester) async {
    await pumpOnboarding(tester);
    await tester.tap(find.byKey(const Key('onboarding_start')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('onboarding_storage_submit')));
    await tester.pumpAndSettle();

    expect(find.textContaining('请填写 Endpoint'), findsOneWidget);
    expect(s3.testCalls, 0);
  });

  testWidgets(
    'permission denied keeps the user on the last step; 稍后再说 finishes',
    (tester) async {
      permission.granted = false;
      await pumpOnboarding(tester);
      await goToPermissionStep(tester);

      expect(find.text('备份你的照片'), findsOneWidget);
      await tester.tap(find.byKey(const Key('onboarding_start_backup')));
      await tester.pumpAndSettle();

      expect(find.textContaining('未获得相册权限'), findsOneWidget);
      expect(backupStarted, isFalse);
      expect(finishCalls, 0);
      expect(await onboarding.isCompleted(), isFalse);

      await tester.tap(find.byKey(const Key('onboarding_open_settings')));
      await tester.pumpAndSettle();
      expect(permission.openedSettings, isTrue);

      await tester.tap(find.text('稍后再说'));
      await tester.pumpAndSettle();
      expect(finishCalls, 1);
      expect(backupStarted, isFalse);
      expect(await onboarding.isCompleted(), isTrue);
    },
  );

  testWidgets('skip completes onboarding from any step', (tester) async {
    await pumpOnboarding(tester);
    await tester.tap(find.byKey(const Key('onboarding_skip')));
    await tester.pumpAndSettle();

    expect(finishCalls, 1);
    expect(await onboarding.isCompleted(), isTrue);
  });

  testWidgets('back returns to the previous step', (tester) async {
    await pumpOnboarding(tester);
    await tester.tap(find.byKey(const Key('onboarding_start')));
    await tester.pumpAndSettle();
    expect(find.text('连接你的存储'), findsOneWidget);

    await tester.tap(find.byKey(const Key('onboarding_back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('onboarding_start')), findsOneWidget);
  });

  testWidgets('system back returns to the previous step', (tester) async {
    await pumpOnboarding(tester);
    await tester.tap(find.byKey(const Key('onboarding_start')));
    await tester.pumpAndSettle();
    expect(find.text('连接你的存储'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('onboarding_start')), findsOneWidget);
  });

  testWidgets('sync failure after setting password warns but advances', (
    tester,
  ) async {
    s3.failPut = true;
    await pumpOnboarding(tester);
    await goToPasswordStep(tester);
    await tester.tap(find.byKey(const Key('onboarding_set_password')));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'password123');
    await tester.enterText(fields.at(1), 'password123');
    await tester.tap(find.widgetWithText(FilledButton, '设置'));
    await tester.pumpAndSettle();

    expect(find.text('备份你的照片'), findsOneWidget);
    expect(find.textContaining('云端恢复密钥同步失败'), findsOneWidget);
    expect(await cred.hasPassphrase(), isTrue);
    expect(await cred.isKeystoreSyncPending(), isTrue);
  });

  testWidgets('blocks new vault when bucket already has a keystore', (
    tester,
  ) async {
    s3.remoteKeystoreExists = true;
    await pumpOnboarding(tester);
    await goToPasswordStep(tester);
    await tester.tap(find.byKey(const Key('onboarding_set_password')));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'password123');
    await tester.enterText(fields.at(1), 'password123');
    await tester.tap(find.widgetWithText(FilledButton, '设置'));
    await tester.pumpAndSettle();

    expect(find.text('云端已有加密备份，请使用“从云端恢复”'), findsOneWidget);
    expect(find.text('备份你的照片'), findsNothing);
    expect(await cred.hasPassphrase(), isFalse);
    expect(await cred.hasDeviceKey(), isFalse);
    expect(s3.putKeys, isNot(contains(keystorePath)));
  });

  testWidgets('re-setting the password keeps the Master Key', (tester) async {
    await pumpOnboarding(tester);
    await goToPermissionStep(tester);
    final keyGenCallsAfterSetup = crypto.masterKeyCalls;
    expect(keyGenCallsAfterSetup, 2); // Master Key + device KEK

    await tester.tap(find.byKey(const Key('onboarding_back')));
    await tester.pumpAndSettle();
    expect(find.text('设置加密密码'), findsWidgets);

    await tester.tap(find.byKey(const Key('onboarding_set_password')));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'newpassword1');
    await tester.enterText(fields.at(1), 'newpassword1');
    await tester.tap(find.widgetWithText(FilledButton, '设置'));
    await tester.pumpAndSettle();

    expect(find.text('备份你的照片'), findsOneWidget);
    expect(crypto.masterKeyCalls, keyGenCallsAfterSetup);
    expect(await cred.hasDeviceKey(), isTrue);
    expect(s3.putKeys.where((k) => k == keystorePath).length, 2);
  });

  testWidgets('prefills saved storage settings and hides the secret', (
    tester,
  ) async {
    backing['s3_endpoint'] = 'https://saved.example.com';
    backing['s3_bucket'] = 'saved-bucket';
    backing['s3_region'] = 'us-west-2';
    backing['access_key_v2'] = 'SAVED_AK';
    backing['secret_key_v2'] = 'saved-sk';

    await pumpOnboarding(tester);
    await tester.tap(find.byKey(const Key('onboarding_start')));
    await tester.pumpAndSettle();

    final ep = tester.widget<TextField>(
      find.byKey(const Key('onboarding_endpoint')),
    );
    final bk = tester.widget<TextField>(
      find.byKey(const Key('onboarding_bucket')),
    );
    final sk = tester.widget<TextField>(
      find.byKey(const Key('onboarding_secret_key')),
    );
    expect(ep.controller?.text, 'https://saved.example.com');
    expect(bk.controller?.text, 'saved-bucket');
    expect(sk.controller?.text, isNot('saved-sk'));
    expect(sk.obscureText, isFalse);
  });

  testWidgets('back button label stays on one line', (tester) async {
    await pumpOnboarding(tester);
    await tester.tap(find.byKey(const Key('onboarding_start')));
    await tester.pumpAndSettle();

    final labelSize = tester.getSize(find.text('上一步'));
    // A wrapped two-line label is ~40px tall; one line is ~20px.
    expect(labelSize.height, lessThan(30));
  });

  testWidgets('empty secret field stays empty when blurred', (tester) async {
    await pumpOnboarding(tester);
    await tester.tap(find.byKey(const Key('onboarding_start')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('onboarding_secret_key')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('onboarding_endpoint')));
    await tester.pump();

    final sk = tester.widget<TextField>(
      find.byKey(const Key('onboarding_secret_key')),
    );
    expect(sk.controller?.text, isEmpty);
    expect(sk.obscureText, isTrue);
  });
}
