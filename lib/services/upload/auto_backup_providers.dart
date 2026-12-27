import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../power/battery_probe.dart';
import '../providers.dart';
import '../settings/upload_settings.dart';
import '../settings/upload_settings_provider.dart';
import '../storage/s3_config_service.dart';
import 'auto_backup_scheduler.dart';
import 'backup_task.dart';
import 'photo_library_observer.dart';

/// Reports device charging state for the "charge only" auto-backup gate.
final batteryProbeProvider = Provider<BatteryProbe>((ref) {
  return MethodChannelBatteryProbe();
});

/// Observes photo-library changes to trigger incremental auto backups.
final photoLibraryObserverProvider = Provider<PhotoLibraryObserver>((ref) {
  return PhotoManagerLibraryObserver();
});

/// Automatic incremental backup scheduler — evaluates on settings changes,
/// session unlocks, backup completion, photo-library changes and app resume.
final autoBackupSchedulerProvider =
    StateNotifierProvider<AutoBackupScheduler, AutoBackupState>((ref) {
  final scheduler = AutoBackupScheduler(
    readSettings: () => ref.read(uploadSettingsProvider),
    ensureConfigured: () async =>
        ref.read(s3ConfigServiceProvider).ensureConfigured(force: true),
    isSessionActive: () => ref.read(credentialServiceProvider).isSessionActive,
    isNetworkAllowed: () => ref.read(networkGuardProvider).isUploadAllowed,
    isCharging: () => ref.read(batteryProbeProvider).isCharging(),
    isBackupRunning: () => ref.read(backupManagerProvider).isRunning,
    startBackup: () async {
      final manager = ref.read(backupManagerProvider.notifier);
      try {
        // Automatic runs must not upload diagnostic reports automatically.
        await manager.startFull(uploadErrorReport: false);
      } catch (_) {
        manager.stop();
        manager.reset();
        rethrow;
      }
    },
    stopBackup: () => ref.read(backupManagerProvider.notifier).stop(),
    photoObserver: ref.read(photoLibraryObserverProvider),
    awaitSettingsReady: () => ref.read(uploadSettingsProvider.notifier).ready,
  );
  ref.listen<UploadSettings>(uploadSettingsProvider, (previous, next) {
    if (previous == null) return;
    final scheduleRelevantChanged =
        previous.autoBackupEnabled != next.autoBackupEnabled ||
            previous.wifiOnly != next.wifiOnly ||
            previous.chargeOnly != next.chargeOnly;
    if (!scheduleRelevantChanged) return;
    unawaited(scheduler.evaluate());
  });
  ref.listen<int>(sessionTickProvider, (_, __) {
    unawaited(scheduler.evaluate());
  });
  ref.listen<BackupTask>(backupManagerProvider, (previous, next) {
    if (previous?.isRunning == true && next.isDone) {
      scheduler.onBackupFinished(
        completed: next.status == BackupStatus.completed,
      );
    }
  });
  return scheduler;
});
