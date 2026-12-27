import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/settings/widgets/upload_section.dart';
import 'package:enpix/services/settings/upload_settings_provider.dart';

class _MockSecureStorage extends Mock implements FlutterSecureStorage {}

/// Verifies the auto-backup settings section writes through to the
/// uploadSettingsProvider (Keychain persistence) and reflects new defaults.
void main() {
  late _MockSecureStorage storage;
  late Map<String, String> backing;

  setUp(() {
    backing = {};
    storage = _MockSecureStorage();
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
  });

  Future<ProviderContainer> pumpUploadSection(WidgetTester tester) async {
    final container = ProviderContainer(
      overrides: [
        uploadSettingsProvider.overrideWith(
          (ref) => UploadSettingsNotifier(storage),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: const Scaffold(body: UploadSection()),
        ),
      ),
    );
    // Let the notifier's async _load() settle.
    await tester.pump();
    return container;
  }

  Switch switchFor(WidgetTester tester, String title) => tester.widget<Switch>(
        find.descendant(
          of: find.widgetWithText(SwitchListTile, title),
          matching: find.byType(Switch),
        ),
      );

  testWidgets('shows auto backup switches with To-C defaults', (tester) async {
    await pumpUploadSection(tester);

    expect(find.widgetWithText(SwitchListTile, '自动备份'), findsOneWidget);
    expect(find.widgetWithText(SwitchListTile, '仅 Wi-Fi 时备份'), findsOneWidget);
    expect(find.widgetWithText(SwitchListTile, '充电时备份'), findsOneWidget);
    expect(find.widgetWithText(SwitchListTile, '仅备份旧照片'), findsOneWidget);
    expect(switchFor(tester, '自动备份').value, isTrue);
    expect(switchFor(tester, '仅 Wi-Fi 时备份').value, isTrue);
    expect(switchFor(tester, '充电时备份').value, isTrue);
    expect(switchFor(tester, '仅备份旧照片').value, isFalse);
    expect(find.byType(Slider), findsNothing);
  });

  testWidgets('toggling auto backup writes through and reflects in UI', (
    tester,
  ) async {
    final container = await pumpUploadSection(tester);

    await tester.tap(find.widgetWithText(SwitchListTile, '自动备份'));
    await tester.pumpAndSettle();

    expect(container.read(uploadSettingsProvider).autoBackupEnabled, isFalse);
    expect(switchFor(tester, '自动备份').value, isFalse);
    expect(find.text('已关闭 · 仅手动备份'), findsOneWidget);
    final saved =
        jsonDecode(backing['upload_settings']!) as Map<String, dynamic>;
    expect(saved['autoBackupEnabled'], isFalse);
  });

  testWidgets('toggling charge-only and Wi-Fi persist independently', (
    tester,
  ) async {
    final container = await pumpUploadSection(tester);

    await tester.tap(find.widgetWithText(SwitchListTile, '充电时备份'));
    await tester.pumpAndSettle();
    expect(container.read(uploadSettingsProvider).chargeOnly, isFalse);

    await tester.tap(find.widgetWithText(SwitchListTile, '仅 Wi-Fi 时备份'));
    await tester.pumpAndSettle();
    expect(container.read(uploadSettingsProvider).wifiOnly, isFalse);

    final saved =
        jsonDecode(backing['upload_settings']!) as Map<String, dynamic>;
    expect(saved['chargeOnly'], isFalse);
    expect(saved['wifiOnly'], isFalse);
  });
}
