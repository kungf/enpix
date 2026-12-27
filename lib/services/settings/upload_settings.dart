import 'package:flutter/foundation.dart';

/// User-configurable upload behavior. Persisted to Keychain as JSON.
///
/// Fields:
/// - [autoBackupEnabled]: master switch for incremental auto backup.
/// - [wifiOnly]: only upload over WiFi / Ethernet.
/// - [chargeOnly]: only auto-backup while the device is charging.
/// - [thresholdEnabled]: whether the age threshold filter is active
///   (advanced; off by default for To-C users).
/// - [thresholdValue]: age threshold in the unit selected by [unitHours].
///   `0` means no limit (upload everything).
/// - [unitHours]: `true` interprets [thresholdValue] as hours, `false` as days.
@immutable
class UploadSettings {
  final bool autoBackupEnabled;
  final bool chargeOnly;
  final bool thresholdEnabled;
  final double thresholdValue;
  final bool unitHours;
  final bool wifiOnly;

  const UploadSettings({
    this.autoBackupEnabled = true,
    this.chargeOnly = true,
    this.thresholdEnabled = false,
    this.thresholdValue = 0,
    this.unitHours = false,
    this.wifiOnly = true,
  });

  factory UploadSettings.fromJson(Map<String, dynamic> json) => UploadSettings(
        autoBackupEnabled: json['autoBackupEnabled'] as bool? ?? true,
        chargeOnly: json['chargeOnly'] as bool? ?? true,
        thresholdEnabled: json['thresholdEnabled'] as bool? ?? false,
        thresholdValue: (json['thresholdValue'] as num?)?.toDouble() ?? 0,
        unitHours: json['unitHours'] as bool? ?? false,
        wifiOnly: json['wifiOnly'] as bool? ?? true,
      );

  Map<String, dynamic> toJson() => {
        'autoBackupEnabled': autoBackupEnabled,
        'chargeOnly': chargeOnly,
        'thresholdEnabled': thresholdEnabled,
        'thresholdValue': thresholdValue,
        'unitHours': unitHours,
        'wifiOnly': wifiOnly,
      };

  /// Whether a photo created at [createdAt] is eligible under the
  /// "only back up older photos" threshold. Disabled or zero threshold
  /// allows every photo.
  bool allowsCreationDate(DateTime createdAt, {DateTime? now}) {
    if (!thresholdEnabled || thresholdValue <= 0) return true;
    final current = now ?? DateTime.now();
    final minAge = unitHours
        ? Duration(hours: thresholdValue.round())
        : Duration(days: thresholdValue.round());
    return current.difference(createdAt) >= minAge;
  }

  UploadSettings copyWith({
    bool? autoBackupEnabled,
    bool? chargeOnly,
    bool? thresholdEnabled,
    double? thresholdValue,
    bool? unitHours,
    bool? wifiOnly,
  }) =>
      UploadSettings(
        autoBackupEnabled: autoBackupEnabled ?? this.autoBackupEnabled,
        chargeOnly: chargeOnly ?? this.chargeOnly,
        thresholdEnabled: thresholdEnabled ?? this.thresholdEnabled,
        thresholdValue: thresholdValue ?? this.thresholdValue,
        unitHours: unitHours ?? this.unitHours,
        wifiOnly: wifiOnly ?? this.wifiOnly,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UploadSettings &&
          autoBackupEnabled == other.autoBackupEnabled &&
          chargeOnly == other.chargeOnly &&
          thresholdEnabled == other.thresholdEnabled &&
          thresholdValue == other.thresholdValue &&
          unitHours == other.unitHours &&
          wifiOnly == other.wifiOnly;

  @override
  int get hashCode => Object.hash(
        autoBackupEnabled,
        chargeOnly,
        thresholdEnabled,
        thresholdValue,
        unitHours,
        wifiOnly,
      );
}
