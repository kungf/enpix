import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:enpix/app.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/onboarding/onboarding_service.dart';
import 'package:enpix/services/providers.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

void main() {
  testWidgets('App renders navigation tabs', (WidgetTester tester) async {
    // EnpixSection wraps children in a colored DecoratedBox, which Flutter
    // flags as hiding ink splashes — a pre-existing cosmetic warning, not a
    // behavior under test. Capture FlutterErrors and only fail on unexpected
    // ones.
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

    final backing = <String, String>{
      OnboardingService.completedKey: 'true',
    };
    final storage = _FakeSecureStorage();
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

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          onboardingServiceProvider.overrideWithValue(
            OnboardingService(storage),
          ),
          credentialServiceProvider.overrideWithValue(
            CredentialService(CryptoService(), storage),
          ),
        ],
        child: const EnpixApp(),
      ),
    );
    // Avoid pumpAndSettle: the galleries show looping progress indicators.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // Cloud / Overview / Settings tabs are always present (Photos is hidden
    // on desktop/web, so we only assert the always-on destinations).
    expect(find.text('云端'), findsOneWidget);
    expect(find.text('概览'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);
  });
}
