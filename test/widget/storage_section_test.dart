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
import 'package:enpix/presentation/screens/settings/widgets/storage_section.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/crypto/keystore_sync.dart';
import 'package:enpix/services/device_service.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/storage/s3_provider_presets.dart';
import 'package:enpix/services/storage/s3_service.dart';
import 'package:enpix/services/storage/s3_storage_change_guard.dart';
import 'package:enpix/services/upload/upload_tracker.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

class _MockGuard extends Mock implements S3StorageChangeGuard {}

class _FakeCrypto extends CryptoService {
  @override
  Uint8List generateMasterKey() => Uint8List.fromList(List.filled(32, 9));

  @override
  Future<Uint8List> wrapKey(Uint8List key, Uint8List kek) async =>
      Uint8List.fromList([...key, ...kek]);

  @override
  Future<Uint8List> unwrapKey(Uint8List wrapped, Uint8List kek) async =>
      Uint8List.fromList(wrapped.sublist(0, 32));

  @override
  void secureFree(Uint8List b) {}
}

class _FakeS3 extends S3Service {
  StorageConfig? configured;
  S3ConnectionReport report = S3ConnectionReport(const [
    S3ConnectionCheck(
      id: 'head_bucket',
      label: 'HEAD Bucket 连接',
      state: S3CheckState.passed,
    ),
  ]);
  final putKeys = <String>[];
  final absentKeys = <String>[];
  bool remoteKeystoreExists = false;

  @override
  Future<bool> objectExistsStrict(String key) async => remoteKeystoreExists;

  @override
  Future<bool> putObjectIfAbsent(
    String key,
    Uint8List data, {
    String? contentType,
  }) async {
    absentKeys.add(key);
    return true;
  }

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
  Future<S3ConnectionReport> diagnoseConnection() async => report;

  @override
  Future<void> putObject(
    String key,
    Uint8List data, {
    Map<String, String>? metadata,
    String? contentType,
  }) async {
    putKeys.add(key);
  }
}

class _FakeDeviceService extends DeviceService {
  @override
  Future<String> getDevicePathId() async => 'device-id';

  @override
  Future<List<String>> getLegacyDevicePathIds() async => const [];
}

final _testCatalog = S3ProviderCatalog.fromJsonString(
  '{"providers":['
  '{"id":"minio","name":"MinIO（自托管）","endpoint_url":"http://localhost:9000",'
  '"region":"us-east-1","use_path_style":true,"description":"d",'
  '"setup_hint":"hint-minio"},'
  '{"id":"aliyun","name":"阿里云 OSS",'
  '"endpoint_url":"https://s3.oss-{region}.aliyuncs.com",'
  '"region":"cn-hangzhou","use_path_style":false,"description":"d",'
  '"setup_hint":"hint-aliyun"},'
  '{"id":"aws","name":"Amazon S3",'
  '"endpoint_url":"https://s3.{region}.amazonaws.com",'
  '"region":"us-east-1","use_path_style":false,"description":"d",'
  '"setup_hint":"hint-aws"}'
  ']}',
);

void main() {
  late _FakeSecureStorage storage;
  late Map<String, String> backing;
  late CredentialService cred;
  late _FakeS3 fakeS3;
  late _FakeS3 probeS3;
  late _FakeDeviceService fakeDevice;
  late _MockGuard guard;
  late ProviderContainer container;

  setUpAll(() {
    registerFallbackValue(
      const StorageConfig(
        endpointUrl: 'https://fallback.example.com',
        bucketName: 'fallback',
        region: 'us-east-1',
        accessKey: 'AK',
        secretKey: 'SK',
        updatedAt: 0,
      ),
    );
  });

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
    cred = CredentialService(_FakeCrypto(), storage);
    fakeS3 = _FakeS3();
    probeS3 = _FakeS3();
    fakeDevice = _FakeDeviceService();
    guard = _MockGuard();

    container = ProviderContainer(
      overrides: [
        credentialServiceProvider.overrideWith((ref) => cred),
        s3ServiceProvider.overrideWithValue(fakeS3),
        s3ClientFactoryProvider.overrideWithValue(() => probeS3),
        deviceServiceProvider.overrideWithValue(fakeDevice),
        uploadTrackerProvider
            .overrideWithValue(UploadTracker(storage: storage)),
        s3StorageChangeGuardProvider.overrideWithValue(guard),
        s3ProviderCatalogProvider.overrideWith((ref) async => _testCatalog),
      ],
    );
  });

  tearDown(() {
    container.dispose();
  });

  Future<void> pumpStorageSection(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: const Scaffold(
            body: SingleChildScrollView(child: StorageSection()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> selectProvider(WidgetTester tester, String name) async {
    for (var i = 0; i < 100; i++) {
      await tester.pump(const Duration(milliseconds: 10));
      final dropdown = tester.widget<DropdownButton<String>>(
        find.byKey(const Key('s3_provider_selector')),
      );
      if ((dropdown.items?.length ?? 0) > 1) break;
    }
    await tester.tap(find.byKey(const Key('s3_provider_selector')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(name).last);
    await tester.pumpAndSettle();
  }

  TextField fieldAt(WidgetTester tester, int index) =>
      tester.widget<TextField>(find.byType(TextField).at(index));

  void setUpSavedConfig({bool usePathStyle = true}) {
    backing['s3_endpoint'] = 'https://saved.example.com';
    backing['s3_bucket'] = 'saved-bucket';
    backing['s3_region'] = 'us-east-1';
    backing['s3_use_path_style'] = usePathStyle ? 'true' : 'false';
    backing['access_key_v2'] = 'SAVED_AK';
    backing['secret_key_v2'] = 'saved-sk';
  }

  S3StorageChangeAssessment assessment({
    bool targetChanged = false,
    bool oldRemoteHasKeystore = false,
    bool newRemoteHasKeystore = false,
    bool localHasVault = false,
    bool oldProbeFailed = false,
  }) {
    return S3StorageChangeAssessment(
      targetChanged: targetChanged,
      oldRemoteHasKeystore: oldRemoteHasKeystore,
      newRemoteHasKeystore: newRemoteHasKeystore,
      localHasVault: localHasVault,
      oldProbeFailed: oldProbeFailed,
    );
  }

  testWidgets('shows hidden placeholder only when a secret is stored', (
    tester,
  ) async {
    backing['s3_endpoint'] = 'https://saved.example.com';
    backing['s3_bucket'] = 'saved-bucket';
    backing['access_key_v2'] = 'SAVED_AK';
    backing['secret_key_v2'] = 'saved-sk';

    await pumpStorageSection(tester);

    expect(fieldAt(tester, 0).controller?.text, 'https://saved.example.com');
    expect(fieldAt(tester, 3).controller?.text, 'SAVED_AK');
    expect(fieldAt(tester, 4).controller?.text, isNot('saved-sk'));
    expect(fieldAt(tester, 4).obscureText, isFalse);
  });

  testWidgets('reloads and clears stale credentials after reset', (
    tester,
  ) async {
    backing['s3_endpoint'] = 'https://saved.example.com';
    backing['s3_bucket'] = 'saved-bucket';
    backing['access_key_v2'] = 'SAVED_AK';
    backing['secret_key_v2'] = 'saved-sk';

    await pumpStorageSection(tester);
    expect(fieldAt(tester, 3).controller?.text, 'SAVED_AK');
    expect(fieldAt(tester, 4).controller?.text, isNotEmpty);

    // Simulate resetAll() wiping storage credentials, then signal refresh.
    backing.remove('access_key_v2');
    backing.remove('secret_key_v2');
    container.read(settingsVisibleTickProvider.notifier).state++;
    await tester.pumpAndSettle();

    expect(fieldAt(tester, 0).controller?.text, 'https://saved.example.com');
    expect(fieldAt(tester, 3).controller?.text, isEmpty);
    expect(fieldAt(tester, 4).controller?.text, isEmpty);
    expect(fieldAt(tester, 4).obscureText, isTrue);
  });

  testWidgets('empty secret field stays empty when blurred', (tester) async {
    await pumpStorageSection(tester);

    await tester.tap(find.byType(TextField).at(4));
    await tester.pump();
    await tester.tap(find.byType(TextField).at(0));
    await tester.pump();

    expect(fieldAt(tester, 4).controller?.text, isEmpty);
    expect(fieldAt(tester, 4).obscureText, isTrue);
  });

  testWidgets('preset fills fields, syncs region endpoint, and saves style', (
    tester,
  ) async {
    when(() => guard.assess(any())).thenAnswer((_) async => assessment());
    await pumpStorageSection(tester);

    await selectProvider(tester, '阿里云 OSS');

    expect(
      fieldAt(tester, 0).controller?.text,
      'https://s3.oss-cn-hangzhou.aliyuncs.com',
    );
    expect(fieldAt(tester, 2).controller?.text, 'cn-hangzhou');
    expect(find.textContaining('hint-aliyun'), findsOneWidget);
    final pathSwitch = tester.widget<SwitchListTile>(
      find.byKey(const Key('s3_use_path_style')),
    );
    expect(pathSwitch.value, isFalse);

    await tester.enterText(find.byType(TextField).at(2), 'cn-shanghai');
    await tester.pump();
    expect(
      fieldAt(tester, 0).controller?.text,
      'https://s3.oss-cn-shanghai.aliyuncs.com',
    );

    await tester.enterText(find.byType(TextField).at(1), 'photos-bucket');
    await tester.enterText(find.byType(TextField).at(3), 'AK_OSS');
    await tester.enterText(find.byType(TextField).at(4), 'SK_OSS');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(backing['s3_endpoint'], 'https://s3.oss-cn-shanghai.aliyuncs.com');
    expect(backing['s3_bucket'], 'photos-bucket');
    expect(backing['s3_region'], 'cn-shanghai');
    expect(backing['s3_use_path_style'], 'false');
    expect(fakeS3.configured?.usePathStyle, isFalse);
    expect(
      fakeS3.configured?.endpointUrl,
      'https://s3.oss-cn-shanghai.aliyuncs.com',
    );
    expect(find.text('S3 凭证已保存'), findsOneWidget);
  });

  testWidgets('shows per-permission connection diagnostics', (
    tester,
  ) async {
    probeS3.report = S3ConnectionReport(const [
      S3ConnectionCheck(
        id: 'head_bucket',
        label: 'HEAD Bucket 连接',
        state: S3CheckState.passed,
      ),
      S3ConnectionCheck(
        id: 'list',
        label: 'LIST 列出对象',
        state: S3CheckState.failed,
        detail: '权限不足（HTTP 403）',
      ),
      S3ConnectionCheck(
        id: 'put',
        label: 'PUT 上传对象',
        state: S3CheckState.skipped,
        detail: '未执行：基础连接失败',
      ),
    ]);
    await pumpStorageSection(tester);
    await tester.enterText(
      find.byType(TextField).at(0),
      'https://s3.example.com',
    );
    await tester.enterText(find.byType(TextField).at(1), 'photos');
    await tester.enterText(find.byType(TextField).at(3), 'AK');
    await tester.enterText(find.byType(TextField).at(4), 'SK');

    await tester.tap(find.widgetWithText(OutlinedButton, '测试连接'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('s3_diagnostics_list')), findsOneWidget);
    expect(
      find.textContaining('LIST 列出对象：权限不足（HTTP 403）'),
      findsOneWidget,
    );
    expect(find.textContaining('PUT 上传对象：未执行'), findsOneWidget);
    expect(find.text('连接失败'), findsOneWidget);
    expect(probeS3.configured?.usePathStyle, isTrue);
    // The connection test must not mutate the shared S3 client.
    expect(fakeS3.configured, isNull);
  });

  testWidgets('guards bucket changes with keystore warning and supports cancel',
      (tester) async {
    setUpSavedConfig();
    backing['upload_records'] = jsonEncode({
      'asset': {
        't': DateTime.now().millisecondsSinceEpoch,
        's': 10,
        'f': 'hash',
        'v': true,
      },
    });
    when(() => guard.assess(any())).thenAnswer(
      (_) async => assessment(
        targetChanged: true,
        oldRemoteHasKeystore: true,
        newRemoteHasKeystore: true,
        localHasVault: true,
      ),
    );
    await pumpStorageSection(tester);

    await tester.enterText(find.byType(TextField).at(1), 'new-bucket');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(find.text('更换存储位置？'), findsOneWidget);
    expect(find.textContaining('已经存在恢复密钥'), findsOneWidget);
    expect(find.textContaining('不会自动上传'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(backing['s3_bucket'], 'saved-bucket');

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仍然切换'));
    await tester.pumpAndSettle();

    expect(backing['s3_bucket'], 'new-bucket');
    expect(backing['keystore_overwrite_blocked_v1'], 'true');
    final records =
        jsonDecode(backing['upload_records']!) as Map<String, dynamic>;
    expect((records['asset'] as Map).containsKey('v'), isFalse);
    expect(fakeS3.putKeys, isEmpty);
    expect(find.textContaining('未自动覆盖'), findsOneWidget);
  });

  testWidgets('auto-migrates keystore to a new empty bucket', (tester) async {
    setUpSavedConfig();
    backing['kek_salt_v1'] = CryptoService.b64Encode(Uint8List(16));
    backing['wrapped_master_key_v1'] = CryptoService.b64Encode(Uint8List(72));
    when(() => guard.assess(any())).thenAnswer(
      (_) async => assessment(
        targetChanged: true,
        oldRemoteHasKeystore: true,
        localHasVault: true,
      ),
    );
    await pumpStorageSection(tester);

    await tester.enterText(find.byType(TextField).at(1), 'new-bucket');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仍然切换'));
    await tester.pumpAndSettle();

    expect(fakeS3.absentKeys, [keystorePath]);
    expect(fakeS3.putKeys, contains(warningPath));
    expect(backing['s3_bucket'], 'new-bucket');
    expect(backing.containsKey('vault_id_v1'), isTrue);
    expect(find.textContaining('恢复密钥已迁移'), findsOneWidget);
  });

  testWidgets('blocks save when the new target keystore probe fails', (
    tester,
  ) async {
    setUpSavedConfig();
    when(() => guard.assess(any())).thenAnswer(
      (_) async => throw const StorageException(
        message: '无法校验新存储中的恢复密钥，请检查配置后重试',
      ),
    );
    await pumpStorageSection(tester);

    await tester.enterText(find.byType(TextField).at(1), 'new-bucket');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(backing['s3_bucket'], 'saved-bucket');
    expect(find.textContaining('无法校验新存储'), findsOneWidget);
  });

  testWidgets('clears stale diagnostics when a field is edited', (
    tester,
  ) async {
    probeS3.report = S3ConnectionReport(const [
      S3ConnectionCheck(
        id: 'list',
        label: 'LIST 列出对象',
        state: S3CheckState.failed,
        detail: '权限不足（HTTP 403）',
      ),
    ]);
    await pumpStorageSection(tester);
    await tester.enterText(
      find.byType(TextField).at(0),
      'https://s3.example.com',
    );
    await tester.enterText(find.byType(TextField).at(1), 'photos');
    await tester.enterText(find.byType(TextField).at(3), 'AK');
    await tester.enterText(find.byType(TextField).at(4), 'SK');
    await tester.tap(find.widgetWithText(OutlinedButton, '测试连接'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('s3_diagnostics_list')), findsOneWidget);

    await tester.enterText(find.byType(TextField).at(1), 'photos2');
    await tester.pump();

    expect(find.byKey(const Key('s3_diagnostics_list')), findsNothing);
  });

  testWidgets('blocks saving a target holding a foreign vault keystore', (
    tester,
  ) async {
    setUpSavedConfig();
    when(() => guard.assess(any())).thenAnswer(
      (_) async => const S3StorageChangeAssessment(
        targetChanged: true,
        oldRemoteHasKeystore: true,
        newRemoteHasKeystore: true,
        localHasVault: true,
        localHasVaultMaterial: true,
        oldProbeFailed: false,
      ),
    );
    await pumpStorageSection(tester);

    await tester.enterText(find.byType(TextField).at(1), 'new-bucket');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(find.textContaining('其他加密空间的恢复密钥'), findsOneWidget);
    expect(backing['s3_bucket'], 'saved-bucket');
    expect(find.text('更换存储位置？'), findsNothing);
    expect(fakeS3.putKeys, isEmpty);
  });

  testWidgets('allows switching back to a bucket with this vault keystore', (
    tester,
  ) async {
    setUpSavedConfig();
    backing['kek_salt_v1'] = CryptoService.b64Encode(Uint8List(16));
    backing['wrapped_master_key_v1'] = CryptoService.b64Encode(Uint8List(72));
    backing['keystore_overwrite_blocked_v1'] = 'true';
    when(() => guard.assess(any())).thenAnswer(
      (_) async => const S3StorageChangeAssessment(
        targetChanged: true,
        oldRemoteHasKeystore: true,
        newRemoteHasKeystore: true,
        localHasVault: true,
        localHasVaultMaterial: true,
        remoteMatchesLocal: true,
        oldProbeFailed: false,
      ),
    );
    await pumpStorageSection(tester);

    await tester.enterText(find.byType(TextField).at(1), 'own-bucket');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('本机的恢复密钥'), findsOneWidget);
    await tester.tap(find.text('仍然切换'));
    await tester.pumpAndSettle();

    expect(backing['s3_bucket'], 'own-bucket');
    expect(backing.containsKey('keystore_overwrite_blocked_v1'), isFalse);
    expect(fakeS3.putKeys, containsAll([keystorePath, warningPath]));
    expect(find.textContaining('恢复密钥已同步'), findsOneWidget);
  });

  testWidgets('changing Access Key invalidates the stored secret placeholder', (
    tester,
  ) async {
    when(() => guard.assess(any())).thenAnswer((_) async => assessment());
    setUpSavedConfig();
    await pumpStorageSection(tester);
    expect(fieldAt(tester, 4).controller?.text, isNotEmpty);

    await tester.enterText(find.byType(TextField).at(3), 'NEW_AK');
    await tester.pump();

    expect(fieldAt(tester, 4).controller?.text, isEmpty);
    expect(fieldAt(tester, 4).obscureText, isTrue);

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(find.text('Access Key 和 Secret Key 不能为空'), findsOneWidget);
    expect(backing['access_key_v2'], 'SAVED_AK');
    expect(backing['secret_key_v2'], 'saved-sk');
    verifyNever(() => guard.assess(any()));

    await tester.enterText(find.byType(TextField).at(4), 'NEW_SK');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(backing['access_key_v2'], 'NEW_AK');
    expect(backing['secret_key_v2'], 'NEW_SK');
  });

  testWidgets('never persists the masked placeholder when stored SK vanished', (
    tester,
  ) async {
    setUpSavedConfig();
    await pumpStorageSection(tester);
    expect(fieldAt(tester, 4).controller?.text, isNotEmpty);
    // Simulate secure storage losing credentials between load and save.
    backing.remove('access_key_v2');
    backing.remove('secret_key_v2');

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(find.text('请填写 Secret Key'), findsOneWidget);
    expect(backing.containsKey('secret_key_v2'), isFalse);
    expect(backing.containsKey('access_key_v2'), isFalse);
  });

  testWidgets('cleared region falls back to the preset default when saving', (
    tester,
  ) async {
    when(() => guard.assess(any())).thenAnswer((_) async => assessment());
    await pumpStorageSection(tester);
    await selectProvider(tester, '阿里云 OSS');
    await tester.enterText(find.byType(TextField).at(2), '');
    await tester.enterText(find.byType(TextField).at(1), 'photos');
    await tester.enterText(find.byType(TextField).at(3), 'AK');
    await tester.enterText(find.byType(TextField).at(4), 'SK');

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(backing['s3_region'], 'cn-hangzhou');
  });

  testWidgets('double tapping save runs the guard only once', (tester) async {
    when(() => guard.assess(any())).thenAnswer((_) async => assessment());
    await pumpStorageSection(tester);
    await tester.enterText(
      find.byType(TextField).at(0),
      'https://s3.example.com',
    );
    await tester.enterText(find.byType(TextField).at(1), 'photos');
    await tester.enterText(find.byType(TextField).at(3), 'AK');
    await tester.enterText(find.byType(TextField).at(4), 'SK');

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.tap(
      find.widgetWithText(FilledButton, '保存'),
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();

    verify(() => guard.assess(any())).called(1);
    expect(backing['s3_bucket'], 'photos');
  });

  testWidgets('sets overwrite guard when migration conditional put fails', (
    tester,
  ) async {
    setUpSavedConfig();
    backing['kek_salt_v1'] = CryptoService.b64Encode(Uint8List(16));
    backing['wrapped_master_key_v1'] = CryptoService.b64Encode(Uint8List(72));
    fakeS3.remoteKeystoreExists = true;
    when(() => guard.assess(any())).thenAnswer(
      (_) async => assessment(
        targetChanged: true,
        oldRemoteHasKeystore: true,
        localHasVault: true,
      ),
    );
    await pumpStorageSection(tester);

    await tester.enterText(find.byType(TextField).at(1), 'new-bucket');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仍然切换'));
    await tester.pumpAndSettle();

    expect(backing['keystore_overwrite_blocked_v1'], 'true');
    expect(fakeS3.putKeys, isEmpty);
    expect(find.textContaining('未自动覆盖'), findsOneWidget);
  });
}
