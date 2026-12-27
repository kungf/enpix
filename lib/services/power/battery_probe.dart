import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

/// Reports whether the device is currently charging.
abstract interface class BatteryProbe {
  /// Returns true when charging (or full while plugged in). Implementations
  /// should fail open (return true) if the platform cannot answer.
  Future<bool> isCharging();
}

/// Production [BatteryProbe] over method channel `enpix/battery`.
///
/// - iOS: `UIDevice.batteryState` (charging / full).
/// - Android: sticky `ACTION_BATTERY_CHANGED` status (charging / full).
///
/// Fail-open: a missing platform handler or platform error assumes charging
/// so the optional "charge only" gate never blocks backups permanently.
class MethodChannelBatteryProbe implements BatteryProbe {
  MethodChannelBatteryProbe({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('enpix/battery');

  static final Logger _log = Logger('MethodChannelBatteryProbe');

  final MethodChannel _channel;

  @override
  Future<bool> isCharging() async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      return true; // Desktop/web: no charging concept — do not gate.
    }
    try {
      final value = await _channel.invokeMethod<Object?>('isCharging');
      return value is bool ? value : true;
    } on PlatformException catch (e) {
      _log.warning('Battery check failed: ${e.code} ${e.message}');
      return true;
    } on MissingPluginException {
      _log.warning('Battery channel not implemented natively');
      return true;
    }
  }
}
