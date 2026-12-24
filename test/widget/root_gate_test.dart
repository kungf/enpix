import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/app.dart';
import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/onboarding/onboarding_service.dart';
import 'package:enpix/services/providers.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

/// RootGate decides between the onboarding wizard and the main tabs based on
/// the persisted onboarding flag.
void main() {
  late _FakeSecureStorage storage;
  late Map<String, String> backing;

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
  });

  Future<void> pumpGate(WidgetTester tester) async {
    final container = ProviderContainer(
      overrides: [
        onboardingServiceProvider.overrideWithValue(OnboardingService(storage)),
        credentialServiceProvider.overrideWithValue(
          CredentialService(CryptoService(), storage),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: RootGate(
            mainBuilder: (_) =>
                const Scaffold(body: Center(child: Text('MAIN'))),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('shows onboarding on first run', (tester) async {
    await pumpGate(tester);

    expect(find.text('开始设置'), findsOneWidget);
    expect(find.text('MAIN'), findsNothing);
  });

  testWidgets('shows main screen when onboarding is already completed', (
    tester,
  ) async {
    backing[OnboardingService.completedKey] = 'true';
    await pumpGate(tester);

    expect(find.text('MAIN'), findsOneWidget);
    expect(find.text('开始设置'), findsNothing);
  });

  testWidgets('finishing onboarding reveals the main screen', (tester) async {
    await pumpGate(tester);

    await tester.tap(find.byKey(const Key('onboarding_skip')));
    await tester.pumpAndSettle();

    expect(find.text('MAIN'), findsOneWidget);
    expect(backing[OnboardingService.completedKey], 'true');
  });

  testWidgets('existing vault skips onboarding and persists completion', (
    tester,
  ) async {
    backing['has_passphrase'] = 'true';
    await pumpGate(tester);

    expect(find.text('MAIN'), findsOneWidget);
    expect(find.text('开始设置'), findsNothing);
    expect(backing[OnboardingService.completedKey], 'true');
  });

  testWidgets('existing wrapped Master Key skips onboarding', (tester) async {
    backing['wrapped_master_key_v1'] = 'wrapped';
    await pumpGate(tester);

    expect(find.text('MAIN'), findsOneWidget);
  });

  testWidgets('shows retry UI when onboarding state read fails', (
    tester,
  ) async {
    when(
      () => storage.read(key: any(named: 'key')),
    ).thenThrow(Exception('keychain error'));
    await pumpGate(tester);

    expect(find.text('无法读取应用状态'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('开始设置'), findsNothing);
  });

  testWidgets('retry reloads after a transient read failure', (tester) async {
    var shouldFail = true;
    when(() => storage.read(key: any(named: 'key'))).thenAnswer((inv) async {
      if (shouldFail) throw Exception('keychain error');
      return backing[inv.namedArguments[#key] as String];
    });
    await pumpGate(tester);
    expect(find.text('无法读取应用状态'), findsOneWidget);

    shouldFail = false;
    backing[OnboardingService.completedKey] = 'true';
    await tester.tap(find.byKey(const Key('rootgate_retry')));
    await tester.pumpAndSettle();

    expect(find.text('MAIN'), findsOneWidget);
  });
}
