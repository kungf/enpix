import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/settings/widgets/storage_section.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/providers.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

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

void main() {
  late _FakeSecureStorage storage;
  late Map<String, String> backing;
  late CredentialService cred;
  late ProviderContainer container;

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

  Future<void> pumpStorageSection(WidgetTester tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: const Scaffold(body: StorageSection()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  TextField fieldAt(WidgetTester tester, int index) =>
      tester.widget<TextField>(find.byType(TextField).at(index));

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
}
