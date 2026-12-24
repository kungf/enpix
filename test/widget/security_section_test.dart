import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/settings/widgets/security_section.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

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
  void secureFree(Uint8List b) {}
}

/// Backs the mock with a real map so reads return what was written,
/// mimicking actual Keychain behavior.
void main() {
  late _FakeSecureStorage storage;
  late Map<String, String> backing;
  late CredentialService cred;
  late ProviderContainer container;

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

    container = ProviderContainer(
      overrides: [
        credentialServiceProvider.overrideWith((ref) => cred),
      ],
    );
  });

  tearDown(() {
    container.dispose();
  });

  Future<void> pumpSecuritySection(WidgetTester tester) async {
    // EnpixSection wraps EnpixListTile in a colored DecoratedBox, which
    // Flutter flags as hiding ink splashes — a pre-existing cosmetic
    // warning, not behavior under test.
    final previousOnError = FlutterError.onError;
    final flutterErrors = <FlutterErrorDetails>[];
    FlutterError.onError = flutterErrors.add;
    addTearDown(() {
      FlutterError.onError = previousOnError;
      final unexpected = flutterErrors
          .where((e) => !e.toString().contains('may be invisible'))
          .toList();
      expect(unexpected, isEmpty, reason: '$unexpected');
    });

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
}
