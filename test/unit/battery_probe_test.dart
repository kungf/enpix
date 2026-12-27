import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/power/battery_probe.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('enpix/battery');
  late List<MethodCall> calls;

  setUp(() {
    calls = [];
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('MethodChannelBatteryProbe', () {
    test('reports charging from the platform channel', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });

      final probe = MethodChannelBatteryProbe();

      expect(await probe.isCharging(), isTrue);
      expect(calls.single.method, 'isCharging');
    });

    test('reports not charging when the platform returns false', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return false;
      });

      final probe = MethodChannelBatteryProbe();

      expect(await probe.isCharging(), isFalse);
    });

    test('fails open when the platform channel is unavailable', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        throw MissingPluginException();
      });

      final probe = MethodChannelBatteryProbe();

      expect(await probe.isCharging(), isTrue);
    });

    test('fails open on platform exceptions', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'UNAVAILABLE');
      });

      final probe = MethodChannelBatteryProbe();

      expect(await probe.isCharging(), isTrue);
    });

    test('fails open on null or malformed platform results', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => null);
      expect(await MethodChannelBatteryProbe().isCharging(), isTrue);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => 'unknown');
      expect(await MethodChannelBatteryProbe().isCharging(), isTrue);
    });

    test('returns true on desktop without touching the channel', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;

      final probe = MethodChannelBatteryProbe();

      expect(await probe.isCharging(), isTrue);
      expect(calls, isEmpty);
    });
  });
}
