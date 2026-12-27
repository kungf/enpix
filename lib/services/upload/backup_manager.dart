import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../core/constants/app_constants.dart';
import '../../core/utils/format_bytes.dart';
import '../crypto/credential_service.dart';
import '../crypto/crypto_service.dart';
import '../crypto/media_key_envelope.dart';
import '../device_service.dart';
import '../network/network_guard.dart';
import '../settings/upload_settings.dart';
import '../storage/s3_service.dart';
import '../cache/thumbnail_record.dart';
import '../cache/thumbnail_store.dart';
import 'asset_thumbnail_provider.dart';
import 'media_formats.dart';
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
  final AssetThumbnailProvider _thumbnailProvider;
  final int _maxInMemoryUploadBytes;
  final CryptoService _crypto;

  bool _cancelled = false;
  Completer<void>? _activeRun;
  Future<void> _videoQueue = Future<void>.value();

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
    AssetThumbnailProvider? thumbnailProvider,
    int? maxInMemoryUploadBytes,
    CryptoService? crypto,
  })  : _readSettings = readSettings ?? _defaultSettings,
        _now = now ?? DateTime.now,
        _thumbnailProvider =
            thumbnailProvider ?? const PhotoManagerThumbnailProvider(),
        _maxInMemoryUploadBytes =
            maxInMemoryUploadBytes ?? AppConstants.maxInMemoryUploadBytes,
        _crypto = crypto ?? CryptoService(),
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

  Future<void> _configureS3DeviceIds({bool nonFatal = false}) async {
    try {
      final deviceId = await _deviceService.getDevicePathId();
      _s3.setDeviceId(deviceId);
      _s3.setLegacyDeviceIds(await _deviceService.getLegacyDevicePathIds());
    } catch (e) {
      if (!nonFatal) rethrow;
      _log.warning('Failed to get device path ID (non-fatal): $e');
    }
  }

  /// Start a force-full backup — re-uploads everything regardless of S3 state.
  Future<void> startForceFull() => _trackRun(() => _startFull(force: true));

  /// Start a backup with full scan (incremental).
  /// Uses local manifest to find boundary — uploads all photos newer than the first uploaded one.
  ///
  /// Error reports are never uploaded automatically; only an explicit
  /// [reportErrors] action from the user sends diagnostics.
  Future<void> startFull() => _trackRun(() => _startFull(force: false));

  Future<void> _startFull({required bool force}) async {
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

    // Set current + legacy device IDs for S3 key generation/dedupe.
    await _configureS3DeviceIds(nonFatal: true);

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
    await _doBackup(toUpload);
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

    // Ensure current + legacy device IDs are set for key generation/dedupe.
    await _configureS3DeviceIds();

    // Pre-filter: remove age-excluded assets, then keep un-uploaded or
    // legacy link-backfill candidates.
    final settings = _readSettings();
    final now = _now();
    final eligible = <AssetEntity>[
      for (final asset in assets)
        if (settings.allowsCreationDate(asset.createDateTime, now: now)) asset,
    ];
    final pending = await _selectPending(eligible, force: false);

    await _doBackup(pending);
  }

  /// Core backup loop.
  Future<void> _doBackup(List<AssetEntity> pending) async {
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
            await _cacheThumbnail(r);
          } else {
            await _tracker.markUploaded(
              r.assetId,
              sizeBytes: r.size > 0 ? r.size : null,
              fileId: r.fileHash,
            );
            completed++;
            totalBytes += r.size;
            await _cacheThumbnail(r);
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

  /// Uploads an encrypted error report to the S3 debug directory.
  ///
  /// The report is encrypted with a random DEK wrapped under the Master Key;
  /// no plaintext metadata or filename hash is written. Only the user holding
  /// the Master Key can decrypt it. Throws on failure — callers handle errors.
  Future<void> _uploadErrorReport(
    List<String> errors,
    int completed,
    int failed,
    int skipped,
  ) async {
    if (!_s3.isConfigured) {
      throw StateError('S3 未配置，无法上传错误报告');
    }
    final sessionKey = _credService.sessionMasterKey;
    if (sessionKey == null || !_credService.isSessionActive) {
      throw StateError('会话已锁定，请先解锁');
    }
    // Snapshot the live session buffer — SessionLock zeroes it in place on
    // endSession() while this upload awaits crypto.
    final masterKey = Uint8List.fromList(sessionKey);
    try {
      final now = DateTime.now();
      final ts =
          '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}'
          '_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}${now.second.toString().padLeft(2, '0')}'
          '_${now.millisecond.toString().padLeft(3, '0')}';
      final fileName = 'backup_errors_$ts.enc';
      final key = _s3.makeDebugKey(fileName);

      _log.info('Uploading encrypted error report to: $key');

      final report = {
        'v': 1,
        'timestamp': now.toIso8601String(),
        'completed': completed,
        'failed': failed,
        'skipped': skipped,
        'errors': errors,
      };
      final reportBytes = Uint8List.fromList(utf8.encode(jsonEncode(report)));
      try {
        final dek = _crypto.generateDek();
        final Uint8List encrypted;
        final Uint8List wrappedDek;
        try {
          encrypted = await _crypto.encrypt(
            reportBytes,
            dek,
            _crypto.generateNonce(),
          );
          wrappedDek = await wrapMediaDek(_crypto, dek, masterKey);
        } finally {
          _crypto.secureFree(dek);
        }

        await _s3.putObject(
          key,
          encrypted,
          metadata: {'dek': CryptoService.b64Encode(wrappedDek)},
          contentType: 'application/octet-stream',
        );
        _log.info('Encrypted error report uploaded successfully: $key');
      } finally {
        _crypto.secureFree(reportBytes);
      }
    } finally {
      _crypto.secureFree(masterKey);
    }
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

  Future<void> _cacheThumbnail(_AssetResult r) async {
    final thumbData = r.thumbData;
    if (thumbData == null) return;
    final fileHash = r.fileHash;
    final createdAt = r.createdAt;
    final record = ThumbnailRecord.fromUpload(
      fileHash: fileHash,
      thumbnailKey: r.thumbnailKey ??
          (fileHash != null && createdAt != null
              ? _s3.makeThumbKey(fileHash, createdAt)
              : null),
      assetId: r.assetId,
      fileName: r.fileName,
      mimeType: r.mimeType,
      createdAt: createdAt,
      uploadedAt: r.uploadedAt,
      originalSize: r.originalSize,
      thumbData: thumbData,
      isVideo: r.isVideo,
    );
    if (record == null) return;
    try {
      await _thumbnailStore.save(record, thumbData);
    } on ArgumentError catch (e) {
      _log.warning('Thumbnail cache save rejected: ${r.fileName} — $e');
    } on Exception catch (e, st) {
      _log.warning('Thumbnail cache save failed: ${r.fileName} — $e', e, st);
    }
  }

  /// Process one asset: read → upload → return result.
  ///
  /// Photos run concurrently; videos are serialized so at most one
  /// plaintext+encrypted video buffer is live at a time.
  Future<_AssetResult?> _processAsset(AssetEntity asset) async {
    if (_cancelled) return null;
    if (!_hasActiveSession) {
      _cancelled = true;
      return null;
    }
    if (asset.type == AssetType.video) {
      return _enqueueVideo(() => _processAssetBody(asset));
    }
    return _processAssetBody(asset);
  }

  Future<_AssetResult?> _enqueueVideo(
    Future<_AssetResult?> Function() action,
  ) {
    final run = _videoQueue.then((_) => action());
    _videoQueue = run.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {},
    );
    return run;
  }

  Future<_AssetResult?> _processAssetBody(AssetEntity asset) async {
    if (_cancelled) return null;
    if (!_hasActiveSession) {
      _cancelled = true;
      return null;
    }

    final title = await _assetTitle(asset);
    final label = title != null && title.isNotEmpty ? title : asset.id;
    final fileName = label.length > 40 ? '${label.substring(0, 40)}...' : label;
    final isVideo = asset.type == AssetType.video;
    final mimeType = resolveMimeType(
      isVideo: isVideo,
      mimeType: await _assetMimeType(asset),
      fileName: label,
    );
    state = state.copyWith(currentFileName: fileName);

    final isLocal = await asset.isLocallyAvailable();
    File? localFile;
    try {
      localFile = await asset.originFile;
    } on Exception catch (e) {
      _log.fine('Local file unavailable for $fileName: $e');
    }
    if (localFile != null) {
      try {
        final length = await localFile.length();
        if (length > _maxInMemoryUploadBytes) {
          _log.warning('File too large for in-memory upload: $fileName');
          return _tooLarge(asset.id, fileName, isVideo: isVideo);
        }
      } on Exception catch (e) {
        _log.fine('Size check skipped for $fileName: $e');
      }
    } else if (isVideo && !isLocal) {
      // Never pull an iCloud video into RAM without knowing its size.
      _log.warning('iCloud video size unknown, skipping: $fileName');
      return _AssetResult(
        assetId: asset.id,
        fileName: fileName,
        success: false,
        error: 'iCloud 视频尚未下载到本机，暂不支持自动上传',
      );
    }

    // Check iCloud status before reading.
    if (!isLocal) {
      _log.warning('iCloud photo, downloading: $fileName');
    }

    // Read from the local file when available; fall back to the native
    // byte API for iCloud-only assets.
    final Uint8List? plaintext;
    final tRead = DateTime.now();
    try {
      plaintext = localFile != null
          ? await localFile.readAsBytes()
          : await asset.originBytes;
    } on Exception catch (e, st) {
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
    if (plaintext.length > _maxInMemoryUploadBytes) {
      return _tooLarge(asset.id, fileName, isVideo: isVideo);
    }

    Uint8List? thumbnailBytes;
    try {
      thumbnailBytes = await _thumbnailProvider.thumbnail(asset);
    } on Exception catch (e) {
      _log.warning('Native thumbnail failed for $fileName: $e');
    }
    Uint8List? previewBytes;
    if (!isVideo &&
        requiresJpegPreview(
          plaintext,
          mimeType: mimeType,
          fileName: label,
          isVideo: isVideo,
        )) {
      try {
        previewBytes = await _thumbnailProvider.preview(asset);
      } on Exception catch (e) {
        _log.warning('Native preview failed for $fileName: $e');
      }
      if (previewBytes == null || previewBytes.isEmpty) {
        return _AssetResult(
          assetId: asset.id,
          fileName: fileName,
          success: false,
          error: '无法生成预览，暂未上传: $fileName',
        );
      }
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
        mimeType: mimeType,
        createdAt: asset.createDateTime,
        masterKey: masterKey,
        thumbnailBytes: thumbnailBytes,
        previewBytes: previewBytes,
        isVideo: isVideo,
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
          thumbnailKey: result.thumbnailKey,
          fileHash: result.fileHash,
          createdAt: asset.createDateTime,
          uploadedAt: _now(),
          mimeType: mimeType,
          originalSize: plaintext.length,
          isVideo: isVideo,
        );
      }
      return _AssetResult(
        assetId: asset.id,
        fileName: fileName,
        success: false,
        error: result.error ?? '上传失败: $fileName',
      );
    } on UploadCancelledException {
      _log.info('Upload cancelled: $fileName');
      return null;
    } on Exception catch (e, st) {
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

  Future<String?> _assetTitle(AssetEntity asset) async {
    final title = asset.title;
    if (title != null && title.isNotEmpty) return title;
    try {
      return await asset.titleAsync;
    } on Exception catch (e) {
      _log.fine('titleAsync failed for ${asset.id}: $e');
      return null;
    }
  }

  Future<String?> _assetMimeType(AssetEntity asset) async {
    final mime = asset.mimeType;
    if (mime != null && mime.trim().isNotEmpty) return mime;
    try {
      return await asset.mimeTypeAsync;
    } on Exception catch (e) {
      _log.fine('mimeTypeAsync failed for ${asset.id}: $e');
      return null;
    }
  }

  _AssetResult _tooLarge(
    String assetId,
    String fileName, {
    required bool isVideo,
  }) {
    final limit = formatBytes(_maxInMemoryUploadBytes);
    final error =
        isVideo ? '视频文件过大（超过 $limit），暂不支持自动上传' : '文件过大（超过 $limit），暂不支持自动上传';
    return _AssetResult(
      assetId: assetId,
      fileName: fileName,
      success: false,
      error: error,
    );
  }
}

class _AssetResult {
  final String assetId;
  final String fileName;
  final bool success;
  final bool remoteExists;
  final int size;
  final Uint8List? thumbData;
  final String? thumbnailKey;
  final String? error;
  final String? fileHash;
  final DateTime? createdAt;
  final DateTime? uploadedAt;
  final String? mimeType;
  final int? originalSize;
  final bool isVideo;

  const _AssetResult({
    required this.assetId,
    required this.fileName,
    required this.success,
    this.remoteExists = false,
    this.size = 0,
    this.thumbData,
    this.thumbnailKey,
    this.error,
    this.fileHash,
    this.createdAt,
    this.uploadedAt,
    this.mimeType,
    this.originalSize,
    this.isVideo = false,
  });
}
