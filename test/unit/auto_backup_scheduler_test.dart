import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/settings/upload_settings.dart';
import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/services/upload/auto_backup_scheduler.dart';
import 'package:enpix/services/upload/photo_library_observer.dart';

class _FakeObserver implements PhotoLibraryObserver {
  int startCalls = 0;
  int stopCalls = 0;
  VoidCallback? onChanged;

  @override
  Future<void> start(VoidCallback onChanged) async {
    startCalls++;
    this.onChanged = onChanged;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    onChanged = null;
  }
}

class _Harness {
  UploadSettings settings;
  bool sessionActive;
  S3ConfigResult configResult;
  bool networkAllowed;
  bool charging;
  bool backupRunning = false;
  int startCalls = 0;
  int stopCalls = 0;
  Object? startError;
  Completer<void>? _backupGate;
  Completer<void>? _configGate;
  final _FakeObserver observer = _FakeObserver();
  late final AutoBackupScheduler scheduler;

  _Harness({
    this.settings = const UploadSettings(),
    this.sessionActive = true,
    this.configResult = S3ConfigResult.configured,
    this.networkAllowed = true,
    this.charging = true,
    Duration photoDebounce = Duration.zero,
    Duration? waitingRecheckInterval,
  }) {
    scheduler = AutoBackupScheduler(
      readSettings: () => settings,
      ensureConfigured: () async {
        final gate = _configGate;
        if (gate != null) await gate.future;
        return configResult;
      },
      isSessionActive: () => sessionActive,
      isNetworkAllowed: () async => networkAllowed,
      isCharging: () async => charging,
      isBackupRunning: () => backupRunning,
      startBackup: () async {
        startCalls++;
        final error = startError;
        if (error != null) throw error;
        backupRunning = true;
        final gate = _backupGate;
        if (gate != null) await gate.future;
        backupRunning = false;
      },
      stopBackup: () => stopCalls++,
      photoObserver: observer,
      photoDebounce: photoDebounce,
      waitingRecheckInterval: waitingRecheckInterval,
    );
  }

  void holdBackup() {
    _backupGate = Completer<void>();
  }

  void releaseBackup() {
    final gate = _backupGate;
    _backupGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  void holdConfig() {
    _configGate = Completer<void>();
  }

  void releaseConfig() {
    final gate = _configGate;
    _configGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }
}

Future<_Harness> _attach(_Harness harness) async {
  harness.scheduler.attach(TestWidgetsFlutterBinding.instance);
  await pumpEventQueue();
  addTearDown(() {
    harness.releaseConfig();
    harness.releaseBackup();
    harness.scheduler.detach(TestWidgetsFlutterBinding.instance);
    harness.scheduler.dispose();
  });
  return harness;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AutoBackupScheduler gating', () {
    test('starts an incremental backup when all conditions are met', () async {
      final h = _Harness()..holdBackup();
      await _attach(h);

      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      h.releaseBackup();
      await pumpEventQueue();
      expect(h.scheduler.state.status, AutoBackupStatus.idle);
    });

    test('does nothing when auto backup is disabled', () async {
      final h = _Harness(
        settings: const UploadSettings(autoBackupEnabled: false),
      );
      await _attach(h);

      expect(h.startCalls, 0);
      expect(h.scheduler.state.status, AutoBackupStatus.disabled);
    });

    test('skips the charging gate when chargeOnly is off', () async {
      final h = _Harness(
        settings: const UploadSettings(chargeOnly: false),
        charging: false,
      )..holdBackup();
      await _attach(h);

      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      h.releaseBackup();
      await pumpEventQueue();
    });

    test('waits for session unlock and starts after evaluate', () async {
      final h = _Harness(sessionActive: false)..holdBackup();
      await _attach(h);

      expect(h.startCalls, 0);
      expect(h.scheduler.state.status, AutoBackupStatus.idle);

      h.sessionActive = true;
      unawaited(h.scheduler.evaluate());
      await pumpEventQueue();

      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      h.releaseBackup();
      await pumpEventQueue();
    });

    test('waits for S3 configuration and starts after evaluate', () async {
      final h = _Harness(configResult: S3ConfigResult.missingCredentials)
        ..holdBackup();
      await _attach(h);

      expect(h.startCalls, 0);
      expect(h.scheduler.state.status, AutoBackupStatus.idle);

      h.configResult = S3ConfigResult.configured;
      unawaited(h.scheduler.evaluate());
      await pumpEventQueue();

      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      h.releaseBackup();
      await pumpEventQueue();
    });

    test('does not start while another backup is already running', () async {
      final h = _Harness()..backupRunning = true;
      await _attach(h);

      expect(h.startCalls, 0);
      expect(h.scheduler.state.status, AutoBackupStatus.running);
    });

    test('does not start when paused during an in-flight evaluation', () async {
      final h = _Harness()
        ..holdConfig()
        ..holdBackup();
      h.scheduler.attach(TestWidgetsFlutterBinding.instance);
      await pumpEventQueue();
      addTearDown(() {
        h.releaseConfig();
        h.releaseBackup();
        h.scheduler.detach(TestWidgetsFlutterBinding.instance);
        h.scheduler.dispose();
      });

      h.scheduler.didChangeAppLifecycleState(AppLifecycleState.paused);
      h.releaseConfig();
      await pumpEventQueue();
      expect(h.startCalls, 0);

      h.scheduler.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      h.releaseBackup();
      await pumpEventQueue();
    });
  });

  group('AutoBackupScheduler condition status', () {
    test('reports waiting reasons and starts once conditions clear', () async {
      final h = _Harness(networkAllowed: false, charging: true)..holdBackup();
      await _attach(h);

      expect(h.scheduler.state.status, AutoBackupStatus.waiting);
      expect(h.scheduler.state.waitingForWifi, isTrue);
      expect(h.scheduler.state.waitingForCharging, isFalse);
      expect(h.scheduler.state.waitingReason, '等待 Wi-Fi');
      expect(h.startCalls, 0);

      h.charging = false;
      await h.scheduler.evaluate();
      expect(h.scheduler.state.waitingForWifi, isTrue);
      expect(h.scheduler.state.waitingForCharging, isTrue);
      expect(h.scheduler.state.waitingReason, '等待 Wi-Fi 和充电');

      h.networkAllowed = true;
      await h.scheduler.evaluate();
      expect(h.scheduler.state.waitingForWifi, isFalse);
      expect(h.scheduler.state.waitingForCharging, isTrue);
      expect(h.scheduler.state.waitingReason, '等待充电');
      expect(h.startCalls, 0);

      h.charging = true;
      unawaited(h.scheduler.evaluate());
      await pumpEventQueue();
      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      h.releaseBackup();
      await pumpEventQueue();
    });

    test('re-checks conditions periodically while waiting', () async {
      final h = _Harness(
        networkAllowed: false,
        waitingRecheckInterval: const Duration(milliseconds: 20),
      )..holdBackup();
      await _attach(h);

      expect(h.scheduler.state.waitingForWifi, isTrue);
      expect(h.startCalls, 0);

      h.networkAllowed = true;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await pumpEventQueue();

      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      h.releaseBackup();
      await pumpEventQueue();
    });

    test('catches backup start failures and returns to idle', () async {
      final h = _Harness()..startError = Exception('boom');
      await _attach(h);

      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.idle);
    });
  });

  group('AutoBackupScheduler triggers', () {
    test('photo library changes trigger a new evaluation', () async {
      final h = _Harness(networkAllowed: false)..holdBackup();
      await _attach(h);
      expect(h.scheduler.state.waitingForWifi, isTrue);

      h.networkAllowed = true;
      h.observer.onChanged?.call();
      await pumpEventQueue();

      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      h.releaseBackup();
      await pumpEventQueue();
    });

    test('ignores photo changes while paused and evaluates on resume',
        () async {
      final h = _Harness(networkAllowed: false)..holdBackup();
      await _attach(h);
      expect(h.scheduler.state.waitingForWifi, isTrue);

      h.networkAllowed = true;
      h.scheduler.didChangeAppLifecycleState(AppLifecycleState.paused);
      h.observer.onChanged?.call();
      await pumpEventQueue();
      expect(h.startCalls, 0);

      h.scheduler.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(h.startCalls, 1);

      h.releaseBackup();
      await pumpEventQueue();
    });

    test('manual stop does not auto-restart until the next trigger', () async {
      final h = _Harness()..backupRunning = true;
      await _attach(h);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      h.backupRunning = false;
      h.scheduler.onBackupFinished(completed: false);
      await pumpEventQueue();

      expect(h.startCalls, 0);
      expect(h.scheduler.state.status, AutoBackupStatus.idle);

      h.scheduler.onBackupFinished(completed: true);
      await pumpEventQueue();
      expect(h.startCalls, 1);

      h.releaseBackup();
      await pumpEventQueue();
    });

    test('manual stop clears a queued evaluation and does not restart',
        () async {
      final h = _Harness()..holdBackup();
      await _attach(h);
      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      // A photo change queues an evaluation while the backup is running.
      h.observer.onChanged?.call();
      await pumpEventQueue();

      // User stops the backup; releasing the in-flight start must not
      // trigger the queued evaluation.
      h.scheduler.onBackupFinished(completed: false);
      h.releaseBackup();
      await pumpEventQueue();

      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.idle);
    });

    test('turning auto backup off stops the auto-started backup', () async {
      final h = _Harness()..holdBackup();
      await _attach(h);
      expect(h.startCalls, 1);

      h.settings = const UploadSettings(autoBackupEnabled: false);
      unawaited(h.scheduler.evaluate());
      await pumpEventQueue();

      expect(h.stopCalls, 1);

      h.scheduler.onBackupFinished(completed: false);
      h.releaseBackup();
      await pumpEventQueue();
      expect(h.startCalls, 1);
      expect(h.scheduler.state.status, AutoBackupStatus.disabled);
    });

    test('external completed backup re-evaluates state', () async {
      final h = _Harness(networkAllowed: false)..backupRunning = true;
      await _attach(h);
      expect(h.scheduler.state.status, AutoBackupStatus.running);

      h.backupRunning = false;
      h.scheduler.onBackupFinished(completed: true);
      await pumpEventQueue();

      expect(h.startCalls, 0);
      expect(h.scheduler.state.status, AutoBackupStatus.waiting);
    });

    test('detach stops the photo library observer', () async {
      final h = _Harness(
        settings: const UploadSettings(autoBackupEnabled: false),
      );
      await _attach(h);
      expect(h.observer.startCalls, 1);

      h.scheduler.detach(TestWidgetsFlutterBinding.instance);
      await pumpEventQueue();

      expect(h.observer.stopCalls, 1);
    });
  });
}
