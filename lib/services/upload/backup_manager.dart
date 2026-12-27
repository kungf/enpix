import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:photo_manager/photo_manager.dart';
import '../crypto/credential_service.dart';
import '../device_service.dart';
import '../network/network_guard.dart';
import '../settings/upload_settings.dart';
import '../storage/s3_service.dart';
import '../cache/thumbnail_record.dart';
import '../cache/thumbnail_store.dart';
import 'upload_service.dart';
import 'upload_tracker.dart';
import 'backup_task.dart';

/// Manages backup tasks with progress tracking.
///
/// Exposes [state] as [BackupTask] for UI to watch.
/// Only one backup can run at a time — calling [start] while running is a no-op.
class BackupManager extends StateNotifier<BackupTask> {
  final Logger _log = Logger('BackupManager');
  final UploadService _uploader;
  final UploadTracker _tracker;
  final ThumbnailStore _thumbnailStore;
  final CredentialService _credService;
  final S3Service _s3;
  final DeviceService _deviceService;
  final NetworkGuard _networkGuard;
  final UploadSettings Function() _readSettings;
  final DateTime Function() _now;

  bool _cancelled = false;
  Completer<void>? _activeRun;

  static UploadSettings _defaultSettings() => const UploadSettings();

  BackupManager(
    this._uploader,
    this._tracker,
    this._thumbnailStore,
    this._credService,
    this._s3,
    this._deviceService,
    this._networkGuard, {
    UploadSettings Function()? readSettings,
    DateTime Function()? now,
  })  : _readSettings = readSettings ?? _defaultSettings,
        _now = now ?? DateTime.now,
        super(BackupTask(startedAt: DateTime.now()));

  bool get _hasActiveSession =>
      _credService.isSessionActive && _credService.sessionMasterKey != null;

  List<AssetEntity> _filterByAge(List<AssetEntity> assets) {
    final settings = _readSettings();
    if (!settings.thresholdEnabled || settings.thresholdValue <= 0) {
      return assets;
    }
    final now = _now();
    return assets
        .where((a) => settings.allowsCreationDate(a.createDateTime, now: now))
        .toList();
  }

  /// Returns assets that need an upload or a link-backfill hash check.
  ///
  /// Legacy upload records without a content file id are re-checked once so
  /// `remoteExists` can backfill the link without re-uploading; videos are
  /// skipped because they have no cloud thumbnail to dedupe against.
  Future<List<AssetEntity>> _selectPending(
    List<AssetEntity> assets, {
    required bool force,
  }) async {
    if (force) return List<AssetEntity>.of(assets);
    final missingLinkIds = await _tracker.uploadedAssetIdsWithoutFileId;
    final pending = <AssetEntity>[];
    for (final asset in assets) {
      if (!await _tracker.isUploaded(asset.id)) {
        pending.add(asset);
      } else if (missingLinkIds.contains(asset.id) &&
          asset.type == AssetType.image) {
        pending.add(asset);
      }
    }
    return pending;
  }

  Future<void> _trackRun(Future<void> Function() body) async {
    if (state.isRunning) {
      _log.warning('Backup already running, ignoring');
      return;
    }
    final run = Completer<void>();
    _activeRun = run;
    try {
      await body();
    } finally {
      if (identical(_activeRun, run)) _activeRun = null;
      if (!run.isCompleted) run.complete();
    }
  }

  /// Start a force-full backup — re-uploads everything regardless of S3 state.
  Future<void> startForceFull() =>
      _trackRun(() => _startFull(force: true, uploadErrorReport: true));

  /// Start a backup with full scan (incremental).
  /// Uses local manifest to find boundary — uploads all photos newer than the first uploaded one.
  Future<void> startFull({bool uploadErrorReport = true}) => _trackRun(
        () => _startFull(force: false, uploadErrorReport: uploadErrorReport),
      );

  Future<void> _startFull({
    required bool force,
    required bool uploadErrorReport,
  }) async {
    if (state.isRunning) {
      _log.warning('Backup already running, ignoring');
      return;
    }

    if (!_hasActiveSession) {
      _log.warning('Session not active — backup aborted');
      state = state.copyWith(
        status: BackupStatus.stopped,
        completedAt: DateTime.now(),
        currentFileName: null,
      );
      return;
    }

    _cancelled = false;

    state = BackupTask(
      status: BackupStatus.running,
      totalCount: 0,
      startedAt: DateTime.now(),
      currentFileName: '扫描照片...',
    );

    // Set human-readable device ID for S3 key generation.
    try {
      final deviceId = await _deviceService.getDevicePathId();
      _s3.setDeviceId(deviceId);
    } catch (e) {
      _log.warning('Failed to get device path ID (non-fatal): $e');
    }

    // Scan local photos (newest first).
    final albums = await PhotoManager.getAssetPathList(
      type: RequestType.common,
      hasAll: true,
    );
    if (albums.isEmpty) {
      state = state.copyWith(
        status: BackupStatus.completed,
        completedAt: DateTime.now(),
      );
      return;
    }

    final allAssets = <AssetEntity>[];
    const pageSize = 200;
    int page = 0;
    while (!_cancelled) {
      final assets =
          await albums[0].getAssetListPaged(page: page, size: pageSize);
      if (assets.isEmpty) break;
      allAssets.addAll(assets);
      page++;
    }

    if (_cancelled || !_hasActiveSession) {
      if (!_hasActiveSession) _log.warning('Session locked during scan');
      state = state.copyWith(
        status: BackupStatus.stopped,
        completedAt: DateTime.now(),
      );
      return;
    }

    // Find pending photos using manifest.
    // Scan all photos, collect those not in manifest.
    // This handles gaps from old time-based code or interrupted backups.
    final eligibleAssets = _filterByAge(allAssets);
    final pending = await _selectPending(eligibleAssets, force: force);

    // Reverse to upload oldest first.
    final toUpload = pending.reversed.toList();

    _log.info('Found ${toUpload.length} new photos to backup');
    await _doBackup(toUpload, uploadErrorReport: uploadErrorReport);
  }

  /// Start a backup with a pre-loaded list of assets.
  Future<void> start(List<AssetEntity> assets) =>
      _trackRun(() => _startAssets(assets));

  Future<void> _startAssets(List<AssetEntity> assets) async {
    if (state.isRunning) {
      _log.warning('Backup already running, ignoring');
      return;
    }

    if (!_hasActiveSession) {
      _log.warning('Session not active — backup aborted');
      state = state.copyWith(
        status: BackupStatus.stopped,
        completedAt: DateTime.now(),
        currentFileName: null,
      );
      return;
    }

    _cancelled = false;

    // Ensure deviceId is set for key generation.
    final deviceId = await _deviceService.getDevicePathId();
    _s3.setDeviceId(deviceId);

    // Pre-filter: remove age-excluded assets, then keep un-uploaded or
    // legacy link-backfill candidates.
    final settings = _readSettings();
    final now = _now();
    final eligible = <AssetEntity>[
      for (final asset in assets)
        if (settings.allowsCreationDate(asset.createDateTime, now: now)) asset,
    ];
    final pending = await _selectPending(eligible, force: false);

    await _doBackup(pending, uploadErrorReport: true);
  }

  /// Core backup loop.
  Future<void> _doBackup(
    List<AssetEntity> pending, {
    required bool uploadErrorReport,
  }) async {
    if (!_hasActiveSession) {
      _log.warning('Session not active — backup aborted');
      state = state.copyWith(
        status: BackupStatus.stopped,
        completedAt: DateTime.now(),
        currentFileName: null,
      );
      return;
    }
    final totalSkipped = await _tracker.uploadedCount;

    state = BackupTask(
      status: BackupStatus.running,
      totalCount: pending.length,
      skippedCount: 0,
      startedAt: DateTime.now(),
    );

    _log.info(
      'Backup started: ${pending.length} pending, $totalSkipped total already uploaded',
    );

    int completed = 0, failed = 0, skipped = 0, totalBytes = 0;
    final errors = <String>[];

    // 3 concurrent uploads — significant throughput gain over serial.
    const concurrency = 3;
    var i = 0;
    while (i < pending.length && !_cancelled) {
      if (!_hasActiveSession) {
        _log.warning('Session locked mid-backup — stopping');
        _cancelled = true;
        break;
      }
      // WiFi-only gate: pause (state → waitingForWifi) until WiFi returns.
      // Returns false if the user stopped the backup while waiting.
      if (!await _waitForAllowedNetwork()) break;
      final batchEnd = (i + concurrency).clamp(0, pending.length);
      final batch = pending.sublist(i, batchEnd);
      final results = await Future.wait(
        batch.map((asset) => _processAsset(asset)),
      );

      for (final r in results) {
        if (r == null || _cancelled) break; // cancelled
        if (r.success) {
          if (r.remoteExists) {
            await _tracker.markLinked(
              r.assetId,
              fileId: r.fileHash ?? '',
              sizeBytes: r.size > 0 ? r.size : null,
            );
            skipped++;
          } else {
            await _tracker.markUploaded(
              r.assetId,
              sizeBytes: r.size > 0 ? r.size : null,
              fileId: r.fileHash,
            );
            completed++;
            totalBytes += r.size;
            // Persist thumbnail keyed by content hash — failure is non-fatal.
            final thumbData = r.thumbData;
            final fileHash = r.fileHash;
            final createdAt = r.createdAt;
            final record = ThumbnailRecord.fromUpload(
              fileHash: fileHash,
              thumbnailKey: fileHash != null && createdAt != null
                  ? _s3.makeThumbKey(fileHash, createdAt)
                  : null,
              assetId: r.assetId,
              fileName: r.fileName,
              mimeType: r.mimeType,
              createdAt: createdAt,
              uploadedAt: r.uploadedAt,
              originalSize: r.originalSize,
              thumbData: thumbData,
            );
            if (record != null && thumbData != null) {
              try {
                await _thumbnailStore.save(record, thumbData);
              } on ArgumentError catch (e) {
                _log.warning(
                  'Thumbnail cache save rejected: ${r.fileName} — $e',
                );
              } on Exception catch (e, st) {
                _log.warning(
                  'Thumbnail cache save failed: ${r.fileName} — $e',
                  e,
                  st,
                );
              }
            }
          }
        } else {
          failed++;
          final err = r.error;
          if (err != null) errors.add(err);
        }
      }

      state = state.copyWith(
        completedCount: completed,
        failedCount: failed,
        skippedCount: skipped,
        totalBytes: totalBytes,
        errors: errors,
      );

      i += concurrency;
    }

    // Persist upload records after batch.
    await _tracker.save();

    // Flush the thumbnail index once per run (index writes are debounced).
    try {
      await _thumbnailStore.flush();
    } on Exception catch (e) {
      _log.warning('Thumbnail index flush failed: $e');
    }

    // Upload error report to S3 debug directory if there were failures.
    // Errors here are non-fatal — log but don't crash the backup.
    if (errors.isNotEmpty &&
        !_cancelled &&
        uploadErrorReport &&
        _hasActiveSession) {
      try {
        await _uploadErrorReport(errors, completed, failed, skipped);
      } catch (e, st) {
        _log.warning('Failed to upload error report: $e\n$st');
      }
    }

    // Only update state if a new backup hasn't already started.
    if (state.status == BackupStatus.running ||
        state.status == BackupStatus.stopped) {
      final finalStatus =
          _cancelled ? BackupStatus.stopped : BackupStatus.completed;
      state = state.copyWith(
        status: finalStatus,
        completedAt: DateTime.now(),
        currentFileName: null,
      );
    }

    _log.info('Backup finished: $state');
  }

  /// WiFi-only gate between upload batches.
  ///
  /// If the network disallows uploads (wifiOnly on, no WiFi), transitions
  /// state to [BackupStatus.waitingForWifi] and blocks until WiFi returns.
  /// Returns false if the backup was stopped while waiting — the caller
  /// should break out of the upload loop.
  Future<bool> _waitForAllowedNetwork() async {
    if (await _networkGuard.isUploadAllowed) return true;
    _log.info('WiFi-only: not on WiFi, backup paused');
    state = state.copyWith(status: BackupStatus.waitingForWifi);
    final allowed = await _networkGuard.waitForUploadAllowed(
      isCancelled: () => _cancelled,
    );
    // Re-check _cancelled: WiFi may return in the same instant the user
    // stops the backup — never flip state back to running after stop().
    if (!allowed || _cancelled) return false;
    _log.info('WiFi available, backup resumed');
    state = state.copyWith(status: BackupStatus.running);
    return true;
  }

  /// Public entry point — called by UI "Report" button.
  Future<void> reportErrors(List<String> errors) async {
    final completed = state.completedCount;
    final failed = state.failedCount;
    final skipped = state.skippedCount;
    await _uploadErrorReport(errors, completed, failed, skipped);
  }

  /// Upload error report to S3 debug directory for remote diagnostics.
  /// Throws on failure — callers should handle errors.
  Future<void> _uploadErrorReport(
    List<String> errors,
    int completed,
    int failed,
    int skipped,
  ) async {
    if (!_s3.isConfigured) {
      throw StateError('S3 未配置，无法上传错误报告');
    }
    final now = DateTime.now();
    final ts =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}'
        '_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}${now.second.toString().padLeft(2, '0')}'
        '_${now.millisecond.toString().padLeft(3, '0')}';
    final fileName = 'backup_errors_$ts.json';
    final key = _s3.makeDebugKey(fileName);

    _log.info('Uploading error report to: $key');

    final report = {
      'timestamp': now.toIso8601String(),
      'completed': completed,
      'failed': failed,
      'skipped': skipped,
      'errors': errors,
    };
    final data = Uint8List.fromList(utf8.encode(jsonEncode(report)));

    await _s3.putObject(key, data, contentType: 'application/json');
    _log.info('Error report uploaded successfully: $key');
  }

  /// Stop the current backup.
  void stop() {
    if (!state.isRunning) return;
    _cancelled = true;
    state = state.copyWith(
      status: BackupStatus.stopped,
      completedAt: DateTime.now(),
      currentFileName: null,
    );
    _log.info('Backup stopped by user');
  }

  /// Stops the current backup and waits until its loop exits so callers
  /// can safely purge caches and keys afterwards.
  Future<void> stopAndWait({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final run = _activeRun;
    if (run == null) return;
    stop();
    try {
      await run.future.timeout(timeout);
    } on TimeoutException {
      _log.warning('Timed out waiting for backup to stop');
    }
  }

  /// Reset to idle state.
  void reset() {
    if (state.isRunning) return;
    state = BackupTask(startedAt: DateTime.now());
  }

  /// Process one asset: read → upload → return result.
  /// Designed to run concurrently via [Future.wait] for throughput.
  Future<_AssetResult?> _processAsset(AssetEntity asset) async {
    if (_cancelled) return null;
    if (!_hasActiveSession) {
      _cancelled = true;
      return null;
    }

    final label = asset.title?.isNotEmpty == true ? asset.title! : asset.id;
    final fileName = label.length > 40 ? '${label.substring(0, 40)}...' : label;
    state = state.copyWith(currentFileName: fileName);

    // Check iCloud status before reading.
    if (!await asset.isLocallyAvailable()) {
      _log.warning('iCloud photo, downloading: $fileName');
    }

    // Read bytes via native API — no temp file.
    final Uint8List? plaintext;
    final tRead = DateTime.now();
    try {
      plaintext = await asset.originBytes;
    } catch (e, st) {
      _log.severe('File read failed: $fileName', e, st);
      return _AssetResult(
        assetId: asset.id,
        fileName: fileName,
        success: false,
        error: '读取文件失败: $fileName — $e',
      );
    }
    final readMs = DateTime.now().difference(tRead).inMilliseconds;

    if (plaintext == null) {
      _log.warning('File missing: $fileName');
      return _AssetResult(
        assetId: asset.id,
        fileName: fileName,
        success: false,
        error: '文件不存在: $fileName',
      );
    }

    if (_cancelled) return null;
    final sessionKey = _credService.sessionMasterKey;
    if (sessionKey == null || !_credService.isSessionActive) {
      _log.warning('Session locked — aborting upload of $fileName');
      _cancelled = true;
      return null;
    }

    // Upload — passes cancellation flag for mid-flight abort. Never hand
    // out the live session buffer: endSession() zeroes it in place while
    // this upload awaits, which would wrap DEKs under an all-zero key.
    final masterKey = Uint8List.fromList(sessionKey);
    final tUpload = DateTime.now();
    try {
      final result = await _uploader.upload(
        plaintext: plaintext,
        fileName: fileName,
        mimeType: asset.mimeType ?? 'image/jpeg',
        createdAt: asset.createDateTime,
        masterKey: masterKey,
        isCancelled: () => _cancelled,
      );

      final uploadMs = DateTime.now().difference(tUpload).inMilliseconds;
      if (result.success) {
        _log.info('Upload ${result.remoteExists ? "skip" : "ok"}: $fileName '
            '${plaintext.length}B read=${readMs}ms upload=${uploadMs}ms');
        return _AssetResult(
          assetId: asset.id,
          fileName: fileName,
          success: true,
          remoteExists: result.remoteExists,
          size: result.size ?? 0,
          thumbData: result.thumbData,
          fileHash: result.fileHash,
          createdAt: asset.createDateTime,
          uploadedAt: _now(),
          mimeType: asset.mimeType ?? 'image/jpeg',
          originalSize: plaintext.length,
        );
      } else {
        return _AssetResult(
          assetId: asset.id,
          fileName: fileName,
          success: false,
          error: result.error ?? '上传失败: $fileName',
        );
      }
    } on UploadCancelledException {
      _log.info('Upload cancelled: $fileName');
      return null;
    } catch (e, st) {
      _log.severe('Upload exception: $fileName — $e', e, st);
      return _AssetResult(
        assetId: asset.id,
        fileName: fileName,
        success: false,
        error: '$fileName: $e',
      );
    } finally {
      masterKey.fillRange(0, masterKey.length, 0);
    }
  }
}

class _AssetResult {
  final String assetId;
  final String fileName;
  final bool success;
  final bool remoteExists;
  final int size;
  final Uint8List? thumbData;
  final String? error;
  final String? fileHash;
  final DateTime? createdAt;
  final DateTime? uploadedAt;
  final String? mimeType;
  final int? originalSize;

  const _AssetResult({
    required this.assetId,
    required this.fileName,
    required this.success,
    this.remoteExists = false,
    this.size = 0,
    this.thumbData,
    this.error,
    this.fileHash,
    this.createdAt,
    this.uploadedAt,
    this.mimeType,
    this.originalSize,
  });
}
