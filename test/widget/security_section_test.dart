import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/settings/widgets/security_section.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/cache/thumbnail_store.dart';
import 'package:enpix/services/cloud/cloud_providers.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/device_service.dart';
import 'package:enpix/services/storage/s3_service.dart';
import 'package:enpix/services/thumbnail/thumbnail_loader.dart';
import 'package:enpix/services/upload/upload_tracker.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

class _FakeThumbnailStore implements ThumbnailStore {
  bool cleared = false;

  @override
  Future<Uint8List?> load(String fileId) async => null;

  @override
  Future<void> save(ThumbnailRecord record, Uint8List jpeg) async {}

  @override
  Future<void> delete(String fileId) async {}

  @override
  Future<void> clear() async {
    cleared = true;
  }

  @override
  Future<List<ThumbnailRecord>> records() async => const [];

  @override
  Future<int> sizeInBytes() async => 0;

  @override
  Future<void> flush() async {}
}

/// Fast deterministic stand-in for key wrapping so widget tests don't depend
/// on real async crypto under the fake clock.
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
  Future<Uint8List> deriveKekWithParams(
    String passphrase,
    Uint8List salt, {
    required int memory,
    required int iterations,
  }) async =>
      Uint8List.fromList(List.filled(32, 3));

  @override
  Future<String> computeFingerprint(List<int> kek) async => 'fp';

  @override
  void secureFree(Uint8List b) {}
}

class _FakeS3 extends S3Service {
  Uint8List? payload;

  @override
  Future<Uint8List> getObject(String key) async => payload ?? Uint8List(0);
}

class _FakeDeviceService extends DeviceService {
  @override
  Future<String> getDevicePathId() async => 'test-device';

  @override
  Future<List<String>> getLegacyDevicePathIds() async => const [];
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

/// Backs the mock with a real map so reads return what was written,
/// mimicking actual Keychain behavior.
void main() {
  late _FakeSecureStorage storage;
  late Map<String, String> backing;
  late CredentialService cred;
  late ProviderContainer container;
  late _FakeThumbnailStore thumbnails;
  late _FakeS3 s3;

  /// Bypasses the real (slow) Argon2id crypto: activates a session holding
  /// this Master Key directly.
  final dummyKey = Uint8List(32);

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
    thumbnails = _FakeThumbnailStore();
    s3 = _FakeS3();

    container = ProviderContainer(
      overrides: [
        credentialServiceProvider.overrideWith((ref) => cred),
        thumbnailStoreProvider.overrideWithValue(thumbnails),
        cloudThumbnailLoaderProvider
            .overrideWithValue(ThumbnailLoader<String>()),
        uploadTrackerProvider
            .overrideWithValue(UploadTracker(storage: storage)),
        s3ServiceProvider.overrideWithValue(s3),
        deviceServiceProvider.overrideWithValue(_FakeDeviceService()),
      ],
    );
  });

  tearDown(() {
    container.dispose();
  });

  Future<void> pumpSecuritySection(WidgetTester tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: const Scaffold(body: SecuritySection()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  group('SecuritySection UI states', () {
    testWidgets(
      'shows 未设置 when no unlock material exists',
      (tester) async {
        await pumpSecuritySection(tester);

        expect(find.text('未设置'), findsOneWidget);
        expect(find.text('设置'), findsOneWidget);
        expect(find.text('加密密码'), findsOneWidget);
        expect(find.text('从云端恢复'), findsOneWidget);
        // No 24-word recovery key or legacy recovery options.
        expect(find.text('重置密码'), findsNothing);
        expect(find.text('备份恢复密钥'), findsNothing);
        expect(find.text('刷脸解锁'), findsNothing);
      },
    );

    testWidgets(
      'shows 已解锁 when passphrase is set and session is active',
      (tester) async {
        cred.restoreWithMasterKey(dummyKey);
        backing['has_passphrase'] = 'true';

        await pumpSecuritySection(tester);

        expect(find.text('已解锁'), findsOneWidget);
        expect(find.text('修改'), findsOneWidget);
        expect(find.text('备份恢复密钥'), findsNothing);
        expect(find.text('重置密码'), findsNothing);
      },
    );

    testWidgets(
      'shows 已设置 · 未解锁 when passphrase exists but session inactive',
      (tester) async {
        cred.restoreWithMasterKey(dummyKey);
        backing['has_passphrase'] = 'true';
        cred.endSession();

        await pumpSecuritySection(tester);

        expect(find.text('已设置 · 未解锁'), findsOneWidget);
        expect(find.text('解锁'), findsOneWidget);
        expect(find.text('重置密码'), findsNothing);
      },
    );

    testWidgets(
      'device-key session without password offers 设置 under 未设置',
      (tester) async {
        await cred.setupDeviceKey();

        await pumpSecuritySection(tester);

        expect(find.text('未设置'), findsOneWidget);
        expect(find.text('设置'), findsOneWidget);
        expect(find.text('刷脸解锁'), findsOneWidget);
        expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
      },
    );

    testWidgets(
      'inactive device-key-only state offers 从云端恢复',
      (tester) async {
        await cred.setupDeviceKey();
        cred.endSession();

        await pumpSecuritySection(tester);

        expect(find.text('从云端恢复'), findsOneWidget);
        expect(find.text('恢复'), findsOneWidget);
      },
    );

    testWidgets(
      'inactive passphrase + device key offers both unlock actions',
      (tester) async {
        backing['has_passphrase'] = 'true';
        cred.restoreWithMasterKey(dummyKey);
        await cred.enableDeviceUnlock();
        cred.endSession();

        await pumpSecuritySection(tester);

        expect(find.text('已设置 · 未解锁'), findsOneWidget);
        expect(find.widgetWithText(TextButton, '刷脸解锁'), findsOneWidget);
        expect(find.widgetWithText(TextButton, '解锁'), findsOneWidget);
      },
    );
  });

  group('state transitions after session activation', () {
    testWidgets(
      'UI shows 已解锁 after session tick rebuild with active session',
      (tester) async {
        // First pump: no key material — shows "未设置".
        await pumpSecuritySection(tester);
        expect(find.text('未设置'), findsOneWidget);

        cred.restoreWithMasterKey(dummyKey);
        backing['has_passphrase'] = 'true';
        container.read(sessionTickProvider.notifier).state++;

        await tester.pumpAndSettle();
        expect(find.text('已解锁'), findsOneWidget);
        expect(find.text('未设置'), findsNothing);
      },
    );
  });

  group('device-key unlock toggle', () {
    testWidgets(
      'hidden when no unlock material exists',
      (tester) async {
        await pumpSecuritySection(tester);

        expect(find.text('刷脸解锁'), findsNothing);
        expect(find.byType(Switch), findsNothing);
      },
    );

    testWidgets(
      'enabling shows risk dialog and persists device key material',
      (tester) async {
        cred.restoreWithMasterKey(dummyKey);
        backing['has_passphrase'] = 'true';
        await pumpSecuritySection(tester);

        expect(find.text('刷脸解锁'), findsOneWidget);
        expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);

        await tester.tap(find.byType(Switch));
        await tester.pump();

        // Risk confirmation before enabling biometric unlock.
        expect(find.text('开启刷脸解锁？'), findsOneWidget);
        expect(find.textContaining('能解锁你手机的人'), findsOneWidget);

        await tester.tap(find.text('开启'));
        await tester.pumpAndSettle();

        expect(backing['device_unlock_enabled'], 'true');
        expect(backing.containsKey('device_kek_v1'), isTrue);
        expect(backing.containsKey('device_wrapped_master_key_v1'), isTrue);
        expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
      },
    );

    testWidgets(
      'disabling clears stored device key material',
      (tester) async {
        cred.restoreWithMasterKey(dummyKey);
        backing['has_passphrase'] = 'true';
        await cred.enableDeviceUnlock();
        await pumpSecuritySection(tester);

        // Turning off needs no confirmation dialog.
        await tester.tap(find.byType(Switch));
        await tester.pumpAndSettle();

        expect(backing['device_unlock_enabled'], 'false');
        expect(backing.containsKey('device_kek_v1'), isFalse);
        expect(backing.containsKey('device_wrapped_master_key_v1'), isFalse);
        expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
      },
    );

    testWidgets(
      'disabling without a password fallback shows an error and keeps the key',
      (tester) async {
        cred.restoreWithMasterKey(dummyKey);
        await cred.enableDeviceUnlock();
        await pumpSecuritySection(tester);
        expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);

        await tester.tap(find.byType(Switch));
        await tester.pumpAndSettle();

        expect(find.text('请先设置加密密码，再关闭刷脸解锁'), findsOneWidget);
        expect(backing.containsKey('device_kek_v1'), isTrue);
        expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
      },
    );
  });

  group('restore from cloud', () {
    testWidgets(
      'prompts for S3 credentials when they are missing',
      (tester) async {
        await pumpSecuritySection(tester);

        await tester.tap(find.text('从云端恢复'));
        await tester.pumpAndSettle();

        expect(
          find.text('请先填写 S3 Access Key 和 Secret Key 并保存'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'prompts for endpoint and bucket when they are missing',
      (tester) async {
        backing['access_key_v2'] = 'AK';
        backing['secret_key_v2'] = 'SK';
        await pumpSecuritySection(tester);

        await tester.tap(find.text('从云端恢复'));
        await tester.pumpAndSettle();

        expect(find.text('请先配置 S3 Endpoint 和 Bucket'), findsOneWidget);
      },
    );

    testWidgets(
      'restoring clears previous vault caches and upload records',
      (tester) async {
        backing['s3_endpoint'] = 'http://localhost:9000';
        backing['s3_bucket'] = 'bucket';
        backing['access_key_v2'] = 'AK';
        backing['secret_key_v2'] = 'SK';
        s3.payload = _keystorePayload();
        final tracker = container.read(uploadTrackerProvider);
        await tracker.markUploaded('asset', sizeBytes: 1, fileId: 'h1');
        final loader = container.read(cloudThumbnailLoaderProvider);
        var fetches = 0;
        await loader.load('k', () async {
          fetches++;
          return Uint8List.fromList([1]);
        });

        await pumpSecuritySection(tester);
        await tester.tap(find.text('从云端恢复'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'pw');
        await tester.tap(find.widgetWithText(FilledButton, '确定'));
        await tester.pumpAndSettle();

        expect(find.text('已从云端恢复'), findsOneWidget);
        expect(thumbnails.cleared, isTrue);
        expect(await tracker.uploadedCount, 0);
        await loader.load('k', () async {
          fetches++;
          return Uint8List.fromList([2]);
        });
        expect(fetches, 2);
      },
    );
  });

  group('reset encryption data', () {
    testWidgets(
      'wipes keys and storage credentials and refreshes storage sections',
      (tester) async {
        backing['has_passphrase'] = 'true';
        backing['access_key_v2'] = 'AK';
        backing['secret_key_v2'] = 'SK';
        backing['s3_endpoint'] = 'http://localhost:9000';
        cred.restoreWithMasterKey(dummyKey);
        cred.endSession();

        final loader = container.read(cloudThumbnailLoaderProvider);
        var fetches = 0;
        await loader.load('k', () async {
          fetches++;
          return Uint8List.fromList([1]);
        });

        await pumpSecuritySection(tester);
        await tester.tap(find.widgetWithText(TextButton, '重置'));
        await tester.pumpAndSettle();
        expect(find.text('重置？'), findsOneWidget);

        await tester.tap(find.widgetWithText(FilledButton, '重置'));
        await tester.pumpAndSettle();

        expect(backing.containsKey('has_passphrase'), isFalse);
        expect(backing.containsKey('access_key_v2'), isFalse);
        expect(backing.containsKey('secret_key_v2'), isFalse);
        expect(thumbnails.cleared, isTrue);
        expect(container.read(settingsVisibleTickProvider), 1);
        final cloudState = container.read(cloudGalleryControllerProvider);
        expect(cloudState.hasError, isTrue);
        expect(cloudState.errorMessage, '加密数据已重置');
        await loader.load('k', () async {
          fetches++;
          return Uint8List.fromList([2]);
        });
        expect(fetches, 2);
      },
    );
  });
}
