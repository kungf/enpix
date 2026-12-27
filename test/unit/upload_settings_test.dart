import 'package:flutter_test/flutter_test.dart';
import 'package:enpix/services/settings/upload_settings.dart';

void main() {
  group('UploadSettings', () {
    test('defaults turn on auto backup and require Wi-Fi + charging', () {
      const s = UploadSettings();
      expect(s.autoBackupEnabled, isTrue);
      expect(s.wifiOnly, isTrue);
      expect(s.chargeOnly, isTrue);
      expect(s.thresholdEnabled, isFalse);
      expect(s.thresholdValue, 0);
      expect(s.unitHours, isFalse);
    });

    test('round-trips through JSON', () {
      const s = UploadSettings(
        autoBackupEnabled: false,
        chargeOnly: false,
        thresholdEnabled: true,
        thresholdValue: 7,
        unitHours: true,
        wifiOnly: false,
      );
      final restored = UploadSettings.fromJson(s.toJson());
      expect(restored, s);
    });

    test('fromJson tolerates missing keys with new defaults', () {
      expect(UploadSettings.fromJson(const {}), const UploadSettings());
    });

    test('fromJson reads legacy payload without auto-backup fields', () {
      final restored = UploadSettings.fromJson(const {
        'thresholdEnabled': true,
        'thresholdValue': 14,
        'unitHours': false,
        'wifiOnly': false,
      });
      expect(restored.thresholdEnabled, isTrue);
      expect(restored.thresholdValue, 14);
      expect(restored.wifiOnly, isFalse);
      expect(restored.autoBackupEnabled, isTrue);
      expect(restored.chargeOnly, isTrue);
    });

    test('copyWith overrides only specified fields', () {
      const s = UploadSettings();
      final updated = s.copyWith(
        thresholdValue: 30,
        unitHours: true,
        autoBackupEnabled: false,
        chargeOnly: false,
      );
      expect(updated.thresholdValue, 30);
      expect(updated.unitHours, true);
      expect(updated.autoBackupEnabled, false);
      expect(updated.chargeOnly, false);
      expect(updated.thresholdEnabled, s.thresholdEnabled);
      expect(updated.wifiOnly, s.wifiOnly);
    });

    test('equality and hashCode', () {
      const a = UploadSettings(
        thresholdValue: 5,
        unitHours: true,
        autoBackupEnabled: false,
        chargeOnly: false,
      );
      const b = UploadSettings(
        thresholdValue: 5,
        unitHours: true,
        autoBackupEnabled: false,
        chargeOnly: false,
      );
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });
  });

  group('UploadSettings.allowsCreationDate', () {
    final now = DateTime(2026, 6, 1, 12);

    test('allows every photo when the threshold is disabled', () {
      const s = UploadSettings();
      expect(s.allowsCreationDate(now, now: now), isTrue);
      expect(
        s.allowsCreationDate(
          now.subtract(const Duration(milliseconds: 1)),
          now: now,
        ),
        isTrue,
      );
    });

    test('allows every photo when thresholdValue is zero', () {
      const s = UploadSettings(thresholdEnabled: true, thresholdValue: 0);
      expect(s.allowsCreationDate(now, now: now), isTrue);
    });

    test('days threshold only allows photos older than N days', () {
      const s = UploadSettings(thresholdEnabled: true, thresholdValue: 30);
      expect(
        s.allowsCreationDate(now.subtract(const Duration(days: 29)), now: now),
        isFalse,
      );
      expect(
        s.allowsCreationDate(now.subtract(const Duration(days: 31)), now: now),
        isTrue,
      );
    });

    test('hours threshold uses hours when unitHours is set', () {
      const s = UploadSettings(
        thresholdEnabled: true,
        thresholdValue: 12,
        unitHours: true,
      );
      expect(
        s.allowsCreationDate(now.subtract(const Duration(hours: 11)), now: now),
        isFalse,
      );
      expect(
        s.allowsCreationDate(now.subtract(const Duration(hours: 13)), now: now),
        isTrue,
      );
    });
  });
}
