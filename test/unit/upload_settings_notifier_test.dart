import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/services/settings/upload_settings.dart';
import 'package:enpix/services/settings/upload_settings_provider.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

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
  });

  group('UploadSettingsNotifier', () {
    test('loads persisted auto-backup settings on construction', () async {
      backing['upload_settings'] = jsonEncode({
        'autoBackupEnabled': false,
        'chargeOnly': false,
        'thresholdEnabled': true,
        'thresholdValue': 3,
        'unitHours': true,
        'wifiOnly': false,
      });

      final notifier = UploadSettingsNotifier(storage);
      addTearDown(notifier.dispose);
      await Future<void>.delayed(Duration.zero);

      expect(notifier.state.autoBackupEnabled, isFalse);
      expect(notifier.state.chargeOnly, isFalse);
      expect(notifier.state.thresholdEnabled, isTrue);
      expect(notifier.state.thresholdValue, 3);
      expect(notifier.state.unitHours, isTrue);
      expect(notifier.state.wifiOnly, isFalse);
    });

    test('defaults to auto backup on when nothing is stored', () async {
      final notifier = UploadSettingsNotifier(storage);
      addTearDown(notifier.dispose);
      await Future<void>.delayed(Duration.zero);

      expect(notifier.state, const UploadSettings());
      expect(notifier.state.autoBackupEnabled, isTrue);
      expect(notifier.state.chargeOnly, isTrue);
    });

    test('setAutoBackupEnabled persists through storage', () async {
      final notifier = UploadSettingsNotifier(storage);
      addTearDown(notifier.dispose);
      await Future<void>.delayed(Duration.zero);

      await notifier.setAutoBackupEnabled(false);

      expect(notifier.state.autoBackupEnabled, isFalse);
      final saved =
          jsonDecode(backing['upload_settings']!) as Map<String, dynamic>;
      expect(saved['autoBackupEnabled'], isFalse);
      // Other fields are preserved.
      expect(saved['wifiOnly'], isTrue);
      expect(saved['chargeOnly'], isTrue);
    });

    test('setChargeOnly persists through storage', () async {
      final notifier = UploadSettingsNotifier(storage);
      addTearDown(notifier.dispose);
      await Future<void>.delayed(Duration.zero);

      await notifier.setChargeOnly(false);

      expect(notifier.state.chargeOnly, isFalse);
      final saved =
          jsonDecode(backing['upload_settings']!) as Map<String, dynamic>;
      expect(saved['chargeOnly'], isFalse);
    });

    test('disables auto backup conservatively when storage read fails',
        () async {
      when(() => storage.read(key: any(named: 'key')))
          .thenAnswer((_) async => throw Exception('keychain unavailable'));

      final notifier = UploadSettingsNotifier(storage);
      addTearDown(notifier.dispose);
      await notifier.ready;

      expect(notifier.state.autoBackupEnabled, isFalse);
    });

    test('a toggle made before load completes is not overwritten', () async {
      final readGate = Completer<String?>();
      when(() => storage.read(key: any(named: 'key')))
          .thenAnswer((_) => readGate.future);

      final notifier = UploadSettingsNotifier(storage);
      addTearDown(notifier.dispose);

      await notifier.setAutoBackupEnabled(false);
      readGate.complete(
        jsonEncode(const UploadSettings(autoBackupEnabled: true).toJson()),
      );
      await notifier.ready;
      await Future<void>.delayed(Duration.zero);

      expect(notifier.state.autoBackupEnabled, isFalse);
    });
  });
}
