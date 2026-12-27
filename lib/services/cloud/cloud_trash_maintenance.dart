import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/services/upload/upload_tracker.dart';

import 'cloud_trash_repository.dart';

/// Startup maintenance for the cloud recycle bin: permanently purges objects
/// older than 30 days and drops their upload-tracker links so local photos
/// return to "仅本地".
class CloudTrashMaintenance {
  CloudTrashMaintenance({
    required CloudTrashGateway gateway,
    required UploadTracker tracker,
    required Future<S3ConfigResult> Function() ensureConfigured,
    bool Function()? isSessionActive,
    Future<void> Function(Set<String> fileIds)? onPurged,
    DateTime Function()? now,
  })  : _gateway = gateway,
        _tracker = tracker,
        _ensureConfigured = ensureConfigured,
        _isSessionActive = isSessionActive,
        _onPurged = onPurged,
        _now = now ?? DateTime.now;

  final CloudTrashGateway _gateway;
  final UploadTracker _tracker;
  final Future<S3ConfigResult> Function() _ensureConfigured;
  final bool Function()? _isSessionActive;
  final Future<void> Function(Set<String> fileIds)? _onPurged;
  final DateTime Function() _now;

  /// Returns the number of purged trash objects. No-op when the session is
  /// locked or S3 is not configured.
  Future<int> purgeExpired({DateTime? now}) async {
    final sessionActive = _isSessionActive;
    if (sessionActive != null && !sessionActive()) return 0;
    final config = await _ensureConfigured();
    if (config != S3ConfigResult.configured) return 0;
    final report = await _gateway.purgeExpired(
      now: now ?? _now(),
      onBeforeDelete: (fileId) async {
        await _tracker.removeByFileIds([fileId]);
      },
    );
    if (report.remainingFileIds.isNotEmpty) {
      // Reconcile records whose trash move callback failed to persist.
      await _tracker.markTrashedByFileIds(report.remainingFileIds);
    }
    if (report.fileIds.isNotEmpty) {
      await _onPurged?.call(report.fileIds.toSet());
    }
    if (report.hasFailures) {
      throw StateError(
        'Trash purge completed with ${report.failures.length} failures',
      );
    }
    return report.purged;
  }
}
