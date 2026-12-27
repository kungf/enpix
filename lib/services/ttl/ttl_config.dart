/// Current persisted TTL config version. Version 2 introduced the explicit
/// confirmation gate; unversioned enabled configs migrate to disabled.
const int kTtlConfigVersion = 2;

/// TTL engine configuration for automatic local file cleanup.
class TtlConfig {
  final bool timeEnabled;
  final int timeDays;
  final bool sizeEnabled;
  final int sizeGb;

  const TtlConfig({
    this.timeEnabled = false,
    this.timeDays = 30,
    this.sizeEnabled = false,
    this.sizeGb = 100,
  });

  bool get isEnabled => timeEnabled || sizeEnabled;

  TtlConfig copyWith({
    bool? timeEnabled,
    int? timeDays,
    bool? sizeEnabled,
    int? sizeGb,
  }) {
    return TtlConfig(
      timeEnabled: timeEnabled ?? this.timeEnabled,
      timeDays: timeDays ?? this.timeDays,
      sizeEnabled: sizeEnabled ?? this.sizeEnabled,
      sizeGb: sizeGb ?? this.sizeGb,
    );
  }

  Map<String, dynamic> toJson() => {
        'v': kTtlConfigVersion,
        'timeEnabled': timeEnabled,
        'timeDays': timeDays,
        'sizeEnabled': sizeEnabled,
        'sizeGb': sizeGb,
      };

  factory TtlConfig.fromJson(Map<String, dynamic> json) {
    final version = json['v'] as int? ?? 1;
    final timeEnabled = json['timeEnabled'] as bool? ?? false;
    final sizeEnabled = json['sizeEnabled'] as bool? ?? false;
    // Pre-confirmation configs must be re-enabled explicitly by the user.
    final confirmed = version >= kTtlConfigVersion;
    return TtlConfig(
      timeEnabled: confirmed && timeEnabled,
      timeDays: json['timeDays'] as int? ?? 30,
      sizeEnabled: confirmed && sizeEnabled,
      sizeGb: json['sizeGb'] as int? ?? 100,
    );
  }

  @override
  String toString() =>
      'TtlConfig(time: ${timeEnabled ? "${timeDays}d" : "off"}, '
      'size: ${sizeEnabled ? "${sizeGb}GB" : "off"})';
}
