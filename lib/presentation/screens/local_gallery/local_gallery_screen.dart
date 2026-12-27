import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:enpix/core/constants/app_constants.dart';
import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/presentation/screens/cloud_gallery/widgets/cloud_media_opener.dart';
import 'package:enpix/presentation/screens/local_gallery/widgets/local_delete_confirm.dart';
import 'package:enpix/presentation/screens/local_gallery/widgets/timeline_photo_tile.dart';
import 'package:enpix/presentation/screens/local_gallery/widgets/unified_timeline_slivers.dart';
import 'package:enpix/presentation/screens/settings/dialogs/unlock_and_reset_dialogs.dart';
import 'package:enpix/presentation/shared/widgets/auto_backup_banner.dart';
import 'package:enpix/presentation/shared/widgets/backup_progress_widgets.dart';
import 'package:enpix/presentation/shared/widgets/enpix_empty_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_error_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_loading_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_progress.dart';
import 'package:enpix/presentation/shared/widgets/photo_viewer.dart';
import 'package:enpix/presentation/shared/widgets/selection_action_bar.dart';
import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_providers.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/services/thumbnail/thumbnail_loader.dart';
import 'package:enpix/services/timeline/unified_timeline.dart';
import 'package:enpix/services/upload/auto_backup_providers.dart';
import 'package:enpix/services/upload/auto_backup_scheduler.dart';
import 'package:enpix/services/upload/backup_task.dart';

/// The slice of shared cloud-gallery state the unified timeline renders.
typedef _CloudView = ({
  List<CloudMediaDay> allDays,
  bool isOffline,
  bool isLoading,
  String errorMessage,
});

/// Unified local + cloud photo timeline, grouped by day.
///
/// Design decisions:
/// - Type filter chips at top for photos/videos/all
/// - Date headers with count indicator
/// - 3-column grid with selection and cloud-backup status badges
/// - Long-press selection with visual feedback (local photos only)
/// - Pull-to-refresh, resume, backup-completion and unlock refreshes
/// - Immersive photo viewer with EXIF info; cloud-only items use cloud viewer
/// - Skeleton loading states
class LocalGalleryScreen extends ConsumerStatefulWidget {
  final VoidCallback? onNavigateToSettings;

  /// Whether the Photos tab is currently visible. Background tabs must not
  /// drive shared cloud-controller reloads.
  final bool isActive;

  const LocalGalleryScreen({
    super.key,
    this.onNavigateToSettings,
    this.isActive = true,
  });

  @override
  ConsumerState<LocalGalleryScreen> createState() => _LocalGalleryScreenState();
}

class _LocalGalleryScreenState extends ConsumerState<LocalGalleryScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static final _log = Logger('LocalGalleryScreen');

  // ── Permission & Data ──
  bool _hasPermission = false;
  bool _loadingPermission = true;
  AssetPathEntity? _album;
  final List<AssetEntity> _assets = [];
  bool _loading = false;
  bool _hasMore = true;
  int _page = 0;
  static const int _pageSize = 60;
  bool _error = false;
  String _errorMsg = '';
  final ScrollController _scrollCtrl = ScrollController();

  // ── Selection ──
  final Set<String> _selected = {};
  bool _selectionMode = false;
  bool _deletingLocal = false;

  // ── Filter ──
  String _filter = 'all';
  final Set<String> _uploadedIds = {};
  final Set<String> _verifiedIds = {};
  final Map<String, String> _linkedFileIdByAssetId = {};
  bool _refreshingLocal = false;
  bool _scanningLocalIds = false;
  bool _scanLocalIdsAgain = false;
  Future<void>? _loadMoreFuture;
  Set<String>? _allLocalAssetIds;
  int _localVersion = 0;
  int _uploadedVersion = 0;
  int _linksVersion = 0;
  List<TimelineDaySection>? _cachedSections;
  Object? _timelineCacheKey;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _requestPermission();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.isActive) return;
      if (ref.read(credentialServiceProvider).isSessionActive) {
        unawaited(_refreshCloud());
        unawaited(_loadTimelineLinks());
      }
    });
    // Reset backup state when task completes — avoids side-effect in build().
    ref.listenManual(backupManagerProvider, (prev, next) {
      if (prev?.isDone != true && next.isDone) {
        // Delay reset so the completion animation plays.
        Future.delayed(const Duration(milliseconds: 2500), () {
          if (mounted) ref.read(backupManagerProvider.notifier).reset();
        });
        if (widget.isActive) unawaited(_refreshTimelineAndCloud());
      }
    });
    ref.listenManual(sessionTickProvider, (prev, next) {
      if (prev == next) return;
      final sessionActive = ref.read(credentialServiceProvider).isSessionActive;
      if (!sessionActive) {
        clearCloudSessionIfLoaded(ref, message: kCloudSessionLockedMessage);
        _clearVaultCaches();
        return;
      }
      if (widget.isActive) unawaited(_refreshTimelineAndCloud());
    });
    ref.listenManual(timelineRefreshTickProvider, (prev, next) {
      if (prev == next) return;
      unawaited(_refreshTimelineState());
    });
    ref.listenManual(localLibraryRefreshTickProvider, (prev, next) {
      if (prev == next) return;
      if (widget.isActive) unawaited(_refreshAll());
    });
  }

  @override
  void didUpdateWidget(covariant LocalGalleryScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.isActive && widget.isActive) {
      // Refresh after the build frame: mutating Riverpod state during
      // didUpdateWidget is rejected while the widget tree is building.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !widget.isActive) return;
        unawaited(_refreshAll());
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        widget.isActive &&
        _hasPermission) {
      unawaited(_refreshAll());
    }
  }

  // ── Permission ──

  Future<void> _requestPermission() async {
    setState(() => _loadingPermission = true);
    try {
      if (AppConstants.isIntegrationTest) {
        _hasPermission = true;
        await _loadUploadedIds();
        await _loadTimelineLinks();
        setState(() => _loadingPermission = false);
        return;
      }

      final state = await PhotoManager.requestPermissionExtend();
      _hasPermission = state.isAuth || state.hasAccess;
      if (_hasPermission) {
        await _loadAlbum();
        unawaited(_scanAllLocalAssetIds());
        await _loadUploadedIds();
        await _loadTimelineLinks();
      }
    } on Exception catch (e) {
      _error = true;
      _errorMsg = e.toString();
    }
    setState(() => _loadingPermission = false);
  }

  Future<void> _loadAlbum() async {
    try {
      final albums = await PhotoManager.getAssetPathList(
        type: RequestType.common,
        hasAll: true,
      );
      if (albums.isEmpty) return;
      _album = albums.first;
      await _loadMore();
    } on Exception catch (e) {
      _error = true;
      _errorMsg = e.toString();
    }
  }

  Future<void> _loadMore() {
    if (_refreshingLocal) return Future<void>.value();
    final pending = _loadMoreFuture;
    if (pending != null) return pending;
    if (!_hasMore || _album == null) return Future<void>.value();
    late Future<void> future;
    future = _doLoadMore().whenComplete(() {
      if (identical(_loadMoreFuture, future)) _loadMoreFuture = null;
    });
    _loadMoreFuture = future;
    return future;
  }

  Future<void> _doLoadMore() async {
    setState(() => _loading = true);
    try {
      final assets = await _album!.getAssetListPaged(
        page: _page,
        size: _pageSize,
      );
      if (assets.isEmpty || assets.length < _pageSize) _hasMore = false;
      _assets.addAll(assets);
      _page++;
      _localVersion++;
    } on Exception catch (e) {
      _error = true;
      _errorMsg = e.toString();
    }
    if (mounted) setState(() => _loading = false);
  }

  // ── Upload tracker ──

  Future<void> _loadUploadedIds() async {
    if (!ref.read(credentialServiceProvider).isSessionActive) return;
    try {
      final tracker = ref.read(uploadTrackerProvider);
      final ids = await tracker.uploadedAssetIds;
      final verified = await tracker.verifiedAssetIds;
      if (mounted) {
        setState(() {
          _uploadedIds
            ..clear()
            ..addAll(ids);
          _verifiedIds
            ..clear()
            ..addAll(verified);
          _uploadedVersion++;
        });
      }
    } on Exception catch (e) {
      _log.warning('Loading uploaded asset ids failed: $e');
    }
  }

  /// Rebuilds the assetId → fileId links used to merge local photos with
  /// their cloud thumbnails. Link ids come from the thumbnail cache and the
  /// upload tracker; cached links are backfilled into the tracker so the
  /// mapping survives a cache clear or eviction.
  Future<void> _loadTimelineLinks() async {
    if (!ref.read(credentialServiceProvider).isSessionActive) return;
    final store = ref.read(thumbnailStoreProvider);
    final tracker = ref.read(uploadTrackerProvider);
    var records = const <ThumbnailRecord>[];
    try {
      records = await store.records();
    } on Exception catch (e) {
      _log.warning('Reading thumbnail records for timeline failed: $e');
    }
    final recordLinks = buildTimelineLinks(
      records: records,
      trackedFileIdsByAssetId: const {},
    );
    if (recordLinks.isNotEmpty) {
      try {
        await tracker.attachFileIds(recordLinks);
      } on Exception catch (e) {
        _log.warning('Backfilling upload file ids failed: $e');
      }
    }
    if (!mounted) return;
    var tracked = const <String, String>{};
    try {
      tracked = await tracker.uploadedFileIdsByAssetId;
    } on Exception catch (e) {
      _log.warning('Reading tracked file ids for timeline failed: $e');
    }
    if (!mounted) return;
    final links = buildTimelineLinks(
      records: records,
      trackedFileIdsByAssetId: tracked,
    );
    setState(() {
      _linkedFileIdByAssetId
        ..clear()
        ..addAll(links);
      _linksVersion++;
    });
  }

  Future<void> _refreshTimelineState() async {
    await Future.wait([_loadUploadedIds(), _loadTimelineLinks()]);
  }

  void _clearVaultCaches() {
    if (!mounted) return;
    setState(() {
      _uploadedIds.clear();
      _verifiedIds.clear();
      _linkedFileIdByAssetId.clear();
      _uploadedVersion++;
      _linksVersion++;
    });
  }

  /// Scans every page for local asset ids so cloud items whose local
  /// original exists but is not paged in yet are not labelled cloud-only.
  Future<void> _scanAllLocalAssetIds() async {
    if (_album == null) return;
    if (_scanningLocalIds) {
      _scanLocalIdsAgain = true;
      return;
    }
    _scanningLocalIds = true;
    try {
      do {
        _scanLocalIdsAgain = false;
        await _runLocalAssetIdScan();
      } while (_scanLocalIdsAgain && mounted && _album != null);
    } finally {
      _scanningLocalIds = false;
    }
  }

  Future<void> _runLocalAssetIdScan() async {
    final album = _album;
    if (album == null) return;
    try {
      final ids = <String>{};
      const scanPageSize = 200;
      var page = 0;
      while (true) {
        final batch =
            await album.getAssetListPaged(page: page, size: scanPageSize);
        if (batch.isEmpty) break;
        ids.addAll(batch.map((asset) => asset.id));
        if (batch.length < scanPageSize) break;
        page++;
      }
      if (!mounted) return;
      setState(() => _allLocalAssetIds = ids);
    } on Exception catch (e) {
      _log.warning('Scanning local asset ids failed: $e');
    }
  }

  Future<void> _refreshCloud() {
    if (!ref.read(credentialServiceProvider).isSessionActive) {
      clearCloudSessionIfLoaded(ref, message: kCloudSessionLockedMessage);
      return Future<void>.value();
    }
    return ref.read(cloudGalleryControllerProvider.notifier).refresh();
  }

  Future<void> _refreshTimelineAndCloud() async {
    await Future.wait([
      _loadUploadedIds(),
      _loadTimelineLinks(),
      _refreshCloud(),
    ]);
  }

  Future<void> _refreshAll() async {
    unawaited(_scanAllLocalAssetIds());
    await Future.wait([
      _refreshLocal(),
      _loadUploadedIds(),
      _loadTimelineLinks(),
      _refreshCloud(),
    ]);
  }

  /// Re-reads the local album pages we have already shown so newly taken
  /// photos appear without losing the user's scroll depth.
  Future<void> _refreshLocal() async {
    final album = _album;
    if (_refreshingLocal || album == null || !_hasPermission) return;
    _refreshingLocal = true;
    try {
      // Let an in-flight page load finish before re-reading from page 0.
      final pendingLoadMore = _loadMoreFuture;
      if (pendingLoadMore != null) await pendingLoadMore;
      if (!mounted) return;
      final pagesToLoad = _page < 1 ? 1 : _page;
      final fresh = <AssetEntity>[];
      var fetchedPages = 0;
      var complete = false;
      for (var p = 0; p < pagesToLoad; p++) {
        final batch = await album.getAssetListPaged(page: p, size: _pageSize);
        fresh.addAll(batch);
        fetchedPages++;
        if (batch.length < _pageSize) {
          complete = true;
          break;
        }
      }
      if (!mounted) return;
      setState(() {
        _assets
          ..clear()
          ..addAll(fresh);
        _page = fetchedPages;
        _hasMore = !complete;
        _localVersion++;
      });
    } on Exception catch (e) {
      _log.warning('Refreshing local photos failed: $e');
    } finally {
      _refreshingLocal = false;
    }
  }

  // ── Setup check ──

  /// Check that S3 credentials and unlock material (device key or password)
  /// are configured. If not, show a reminder dialog directing to Settings.
  /// Returns true when ready.
  Future<bool> _ensureSetup() async {
    final cred = ref.read(credentialServiceProvider);
    final hasUnlockMaterial = await cred.hasUnlockMaterial();
    final hasCreds = (await cred.loadS3Credentials()) != null;
    final hasEndpoint = (await cred.getS3Endpoint())?.isNotEmpty ?? false;
    final hasBucket = (await cred.getS3Bucket())?.isNotEmpty ?? false;

    if (hasUnlockMaterial && hasEndpoint && hasBucket && hasCreds) return true;

    if (!mounted) return false;

    // Build a message describing what's missing.
    final missingItems = <String>[];
    if (!hasUnlockMaterial) missingItems.add('加密密码');
    if (!hasEndpoint || !hasBucket || !hasCreds) missingItems.add('S3 存储');
    final missingDesc = missingItems.join(' 和 ');

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('需要配置'),
        content: Text('请先在设置中配置 $missingDesc，然后再进行备份。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('稍后'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              widget.onNavigateToSettings?.call();
            },
            child: const Text('去设置'),
          ),
        ],
      ),
    );

    return false;
  }

  // ── S3 config helper ──

  Future<bool> _configureS3() async {
    final result = await ref.read(s3ConfigServiceProvider).ensureConfigured();
    if (!mounted) return false;
    if (result != S3ConfigResult.configured) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先在设置中配置 S3 存储')),
      );
      return false;
    }
    return true;
  }

  // ── Backup actions ──

  /// Ensure the encryption session is active, unlocking via biometrics
  /// (device key) or the encryption password when needed. Returns true when
  /// ready to upload.
  Future<bool> _ensureSession() async {
    final credService = ref.read(credentialServiceProvider);
    if (credService.isSessionActive) return true;

    // Device-key path: passwordless users (and anyone with biometric unlock)
    // restore the session with a biometric prompt.
    if (await credService.hasDeviceKey()) {
      if (await credService.autoUnlock()) {
        ref.read(sessionTickProvider.notifier).state++;
        return true;
      }
      if (!await credService.hasPassphrase()) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('刷脸解锁未完成，请重试')),
          );
        }
        return false;
      }
    }

    if (!await credService.hasPassphrase()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请先在设置中设置加密密码')),
        );
      }
      return false;
    }

    if (!mounted) return false;
    final messenger = ScaffoldMessenger.of(context);
    final pw = await showUnlockDialog(context);
    if (pw == null || pw.isEmpty) return false;
    try {
      await credService.unlockWithPassphrase(pw);
      // Verify the session is actually active — unlockWithPassphrase can
      // throw StateError (not an Exception, so the generic catch below
      // is needed) and may leave _sessionMasterKey null if the storage
      // state is inconsistent.
      if (!credService.isSessionActive) {
        messenger.showSnackBar(
          const SnackBar(content: Text('解锁失败: 密钥数据不完整，请尝试重新设置密码')),
        );
        return false;
      }
      await credService.enableDeviceUnlockIfNeverConfigured();
      if (!mounted) return false;
      ref.read(sessionTickProvider.notifier).state++;
      return true;
    } on WrongPassphraseException {
      messenger.showSnackBar(const SnackBar(content: Text('密码错误')));
      return false;
    } on Exception catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('解锁失败: $e')));
      return false;
    } on Error catch (e) {
      // StateError (e.g. "No passphrase has been set up") is an Error,
      // not an Exception — the generic Exception catch above misses it.
      messenger.showSnackBar(
        SnackBar(content: Text('解锁异常: ${e.runtimeType}')),
      );
      return false;
    }
  }

  Future<void> _startBackup() async {
    final manager = ref.read(backupManagerProvider.notifier);
    if (ref.read(backupManagerProvider).isRunning) {
      _showBackupProgress();
      return;
    }
    if (!await _ensureSetup()) return;
    if (!await _ensureSession()) return;
    if (!mounted || !await _configureS3()) return;
    await manager.startFull();
    await Future.wait([_loadUploadedIds(), _loadTimelineLinks()]);
  }

  /// Upload only the assets the user selected in selection mode.
  Future<void> _uploadSelected() async {
    final selectedAssets =
        _assets.where((a) => _selected.contains(a.id)).toList();
    _exitSelection();
    if (selectedAssets.isEmpty) return;

    if (!await _ensureSetup()) return;
    if (!await _ensureSession()) return;
    if (!mounted || !await _configureS3()) return;
    await ref.read(backupManagerProvider.notifier).start(selectedAssets);
    await Future.wait([_loadUploadedIds(), _loadTimelineLinks()]);
  }

  /// Explicit local deletion from selection mode — always confirms first and
  /// warns when some selected items lack a verified backup.
  Future<void> _confirmDeleteLocal() async {
    if (_deletingLocal) return;
    final selected = Set<String>.of(_selected);
    if (selected.isEmpty) return;
    final unverified =
        selected.where((id) => !_verifiedIds.contains(id)).length;
    final confirmed = await showLocalDeleteConfirmDialog(
      context,
      count: selected.length,
      unverifiedCount: unverified,
    );
    if (!confirmed || !mounted) return;
    final service = ref.read(spaceReleaseServiceProvider);
    final timelineTick = ref.read(timelineRefreshTickProvider.notifier);
    final libraryTick = ref.read(localLibraryRefreshTickProvider.notifier);
    final messenger = ScaffoldMessenger.of(context);
    final red = context.colors.brandRed;
    final orange = context.colors.brandOrange;
    setState(() => _deletingLocal = true);
    try {
      final deleted = await service.deleteLocalAssets(selected);
      timelineTick.state++;
      libraryTick.state++;
      if (!mounted) return;
      if (deleted.isNotEmpty) _exitSelection();
      final remaining = selected.length - deleted.length;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            remaining > 0
                ? '已删除 ${deleted.length} 张，$remaining 张未删除'
                : '已删除 ${deleted.length} 张本地照片',
          ),
          backgroundColor: remaining > 0 ? orange : null,
        ),
      );
    } on Exception catch (e) {
      _log.warning('Local delete failed: $e');
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: const Text('删除失败，请稍后重试'),
          backgroundColor: red,
        ),
      );
    } finally {
      if (mounted) setState(() => _deletingLocal = false);
    }
  }

  void _showBackupProgress() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => Consumer(
        builder: (context, ref, _) {
          final task = ref.watch(backupManagerProvider);
          final manager = ref.read(backupManagerProvider.notifier);
          return Container(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.85,
            ),
            decoration: BoxDecoration(
              color: context.colors.backgroundSecondary,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(AppRadius.xl),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  margin: const EdgeInsets.only(top: AppSpacing.sm),
                  width: 36,
                  height: 5,
                  decoration: BoxDecoration(
                    color: context.colors.separatorOpaque,
                    borderRadius: BorderRadius.circular(2.5),
                  ),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(AppSpacing.xl),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ProgressHeader(task: task),
                        const SizedBox(height: AppSpacing.xl),
                        EnpixLinearProgress(value: task.progress),
                        if (task.currentFileName != null) ...[
                          const SizedBox(height: AppSpacing.md),
                          Text(
                            task.currentFileName!,
                            style: TextStyle(
                              color: context.colors.labelSecondary,
                              fontSize: 13,
                            ),
                          ),
                        ],
                        const SizedBox(height: AppSpacing.xl),
                        if (task.isRunning || task.totalBytes > 0)
                          BandwidthInfo(task: task),
                        const SizedBox(height: AppSpacing.xl),
                        ProgressActions(task: task, manager: manager),
                        if (task.errors.isNotEmpty) ...[
                          const SizedBox(height: AppSpacing.lg),
                          const Divider(),
                          const SizedBox(height: AppSpacing.lg),
                          ErrorList(
                            errors: task.errors,
                            onReport: () async {
                              final messenger = ScaffoldMessenger.of(context);
                              final brandGreen = context.colors.brandGreen;
                              try {
                                await manager.reportErrors(task.errors);
                                if (mounted) {
                                  messenger.showSnackBar(
                                    SnackBar(
                                      content: const Text('错误报告已上传'),
                                      backgroundColor: brandGreen,
                                    ),
                                  );
                                }
                              } catch (e) {
                                if (mounted) {
                                  messenger.showSnackBar(
                                    SnackBar(content: Text('上传失败: $e')),
                                  );
                                }
                              }
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    ).then((_) {
      ref.read(backupManagerProvider.notifier).reset();
    });
  }

  // ── Section builder ──

  /// Assets matching the current type filter, in their original load order.
  /// Shared by the grid section builder and the photo viewer so a filtered
  /// view (e.g. photos-only) cannot swipe into filtered-out assets.
  List<AssetEntity> get _filteredAssets => _assets.where((a) {
        if (_filter == 'photos') return a.type == AssetType.image;
        if (_filter == 'videos') return a.type == AssetType.video;
        return true;
      }).toList();

  List<TimelineDaySection> _timelineSections(_CloudView cloudView) {
    final cacheKey = (
      localVersion: _localVersion,
      uploadedVersion: _uploadedVersion,
      linksVersion: _linksVersion,
      filter: _filter,
      cloudDays: cloudView.allDays,
      localIdSet: _allLocalAssetIds,
    );
    final cached = _cachedSections;
    if (cached != null && _timelineCacheKey == cacheKey) return cached;
    final sections = _buildTimeline(cloudView, _filteredAssets);
    _cachedSections = sections;
    _timelineCacheKey = cacheKey;
    return sections;
  }

  List<TimelineDaySection> _buildTimeline(
    _CloudView cloudView,
    List<AssetEntity> localAssets,
  ) {
    final typeFilter = switch (_filter) {
      'photos' => TimelineTypeFilter.photos,
      'videos' => TimelineTypeFilter.videos,
      _ => TimelineTypeFilter.all,
    };
    final cloudItems = filterCloudMediaForTimeline(
      [for (final day in cloudView.allDays) ...day.items],
      typeFilter,
    );
    final knownLocalIds =
        _allLocalAssetIds ?? <String>{for (final asset in _assets) asset.id};
    return buildUnifiedTimeline(
      localPhotos: [
        for (final asset in localAssets)
          TimelineLocalPhoto(
            assetId: asset.id,
            createdAt: asset.createDateTime,
            isVideo: asset.type == AssetType.video,
          ),
      ],
      localAssetIds: knownLocalIds,
      uploadedAssetIds: _uploadedIds,
      cloudMedia: cloudItems,
      linkedFileIdByAssetId: _linkedFileIdByAssetId,
    );
  }

  void _onTimelineTap(TimelineItem item, AssetEntity? asset) {
    if (_selectionMode) {
      if (asset != null) _toggleSelection(asset.id);
      return;
    }
    if (asset != null) {
      _openViewer(asset);
      return;
    }
    final media = item.cloudMedia;
    if (media != null) {
      unawaited(openCloudMediaViewer(context: context, ref: ref, media: media));
    }
  }

  Widget _buildTimelineTile(
    TimelineItem item, {
    required Map<String, AssetEntity> assetById,
    required bool isSelected,
    required bool isSelectionMode,
  }) {
    final assetId = item.assetId;
    final asset = assetId == null ? null : assetById[assetId];
    final cloudMedia = item.cloudMedia;
    Future<Uint8List?> loadThumbnail() {
      if (asset != null) {
        return ref.read(localThumbnailLoaderProvider).load(
              asset.id,
              () => asset.thumbnailDataWithSize(
                const ThumbnailSize(256, 256),
                format: ThumbnailFormat.jpeg,
              ),
            );
      }
      if (cloudMedia != null) {
        return ref.read(cloudThumbnailLoaderProvider).load(
          cloudMedia.fileId,
          () async {
            try {
              return await ref
                  .read(cloudMediaRepositoryProvider)
                  .loadThumbnail(cloudMedia);
            } on Exception catch (e) {
              _log.warning(
                'Cloud thumbnail load failed: '
                '${cloudMedia.thumbnailKey} — $e',
              );
              return null;
            }
          },
        );
      }
      return Future<Uint8List?>.value();
    }

    return TimelinePhotoTile(
      item: item,
      loadThumbnail: loadThumbnail,
      isSelected: isSelected,
      isSelectionMode: isSelectionMode,
      selectable: asset != null,
      duration: asset?.type == AssetType.video
          ? Duration(seconds: asset?.duration ?? 0)
          : null,
      onTap: () => _onTimelineTap(item, asset),
      onLongPress: asset == null ? null : () => _toggleSelection(asset.id),
    );
  }

  void _toggleSelection(String id) {
    setState(() {
      if (_selected.contains(id)) {
        _selected.remove(id);
        if (_selected.isEmpty) _selectionMode = false;
      } else {
        _selected.add(id);
        _selectionMode = true;
      }
    });
  }

  void _exitSelection() {
    setState(() {
      _selected.clear();
      _selectionMode = false;
    });
  }

  void _openViewer(AssetEntity asset) {
    final filtered = _filteredAssets;
    final idx = filtered.indexOf(asset);
    Navigator.of(context).push(
      PageRouteBuilder(
        pageBuilder: (_, __, ___) =>
            PhotoViewer(assets: filtered, initialIndex: idx),
        transitionsBuilder: (_, animation, __, child) =>
            FadeTransition(opacity: animation, child: child),
        transitionDuration: AppDuration.normal,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cloudView = ref.watch(
      cloudGalleryControllerProvider.select(
        (s) => (
          allDays: s.allDays,
          isOffline: s.isOffline,
          isLoading: s.isLoading,
          errorMessage: s.hasError ? s.errorMessage : '',
        ),
      ),
    );
    return Scaffold(
      backgroundColor: context.colors.backgroundPrimary,
      appBar: AppBar(
        title: const Text('照片'),
        actions: _selectionMode
            ? [
                _SelectionCount(count: _selected.length),
                IconButton(
                  icon: const Icon(Icons.close_rounded),
                  onPressed: _exitSelection,
                ),
              ]
            : null,
      ),
      body: _buildBody(cloudView),
      floatingActionButton: _buildFab(),
      bottomNavigationBar: _selectionMode && _selected.isNotEmpty
          ? SelectionActionBar(
              count: _selected.length,
              onUpload: _uploadSelected,
              onCancel: _exitSelection,
              onDelete: _confirmDeleteLocal,
              isWorking: _deletingLocal,
            )
          : null,
    );
  }

  Widget _buildBody(_CloudView cloudView) {
    if (_loadingPermission) {
      return const EnpixLoadingState(message: '正在加载照片...');
    }
    if (_error) {
      return EnpixErrorState(
        title: '无法加载照片',
        subtitle: _errorMsg,
        onRetry: _requestPermission,
      );
    }
    if (!_hasPermission) {
      return EnpixEmptyState(
        icon: Icons.photo_library_outlined,
        title: '需要照片访问权限',
        subtitle: '请在系统设置中允许 Enpix 访问照片',
        action: FilledButton(
          onPressed: () => PhotoManager.openSetting(),
          child: const Text('去系统设置'),
        ),
      );
    }
    final localAssets = _filteredAssets;
    final sections = _timelineSections(cloudView);
    final hasAnyItem = sections.any((section) => section.items.isNotEmpty);
    final showEmpty =
        !hasAnyItem && _assets.isEmpty && !_loading && !cloudView.isLoading;
    final showLoading =
        !hasAnyItem && _assets.isEmpty && !_loading && cloudView.isLoading;
    final assetById = {for (final asset in localAssets) asset.id: asset};

    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n is ScrollEndNotification &&
            n.metrics.pixels >= n.metrics.maxScrollExtent - 500) {
          _loadMore();
        }
        return false;
      },
      child: RefreshIndicator(
        onRefresh: _refreshAll,
        child: CustomScrollView(
          controller: _scrollCtrl,
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            const _AutoBackupBannerSliver(),
            SliverToBoxAdapter(
              child: _TypeFilter(
                current: _filter,
                onChanged: (v) => setState(() => _filter = v),
              ),
            ),
            UnifiedTimelineSlivers(
              sections: sections,
              isSelectionMode: _selectionMode,
              selectedAssetIds: _selected,
              isOffline: cloudView.isOffline,
              errorMessage: cloudView.errorMessage,
              onRetryCloud: () => unawaited(_refreshAll()),
              tileBuilder: (context, item, isSelected, isSelectionMode) {
                return _buildTimelineTile(
                  item,
                  assetById: assetById,
                  isSelected: isSelected,
                  isSelectionMode: isSelectionMode,
                );
              },
            ),
            if (showLoading)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(child: EnpixCircularProgress()),
              ),
            if (showEmpty)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: EnpixEmptyState(
                  icon: Icons.photo_library_outlined,
                  title: '还没有照片',
                  subtitle: '拍摄照片后会显示在这里',
                ),
              ),
            if (_loading)
              const SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.all(AppSpacing.xl),
                  child: Center(child: EnpixCircularProgress()),
                ),
              ),
            if (!showEmpty && !showLoading)
              const SliverPadding(padding: EdgeInsets.only(bottom: 100)),
          ],
        ),
      ),
    );
  }

  Widget? _buildFab() {
    if (!_hasPermission || _selectionMode) return null;
    final task = ref.watch(backupManagerProvider);
    if (task.isRunning || task.isDone) {
      return _AnimatedBackupFab(task: task, onTap: _showBackupProgress);
    }
    if (_assets.isEmpty) return null;
    return FloatingActionButton(
      onPressed: _startBackup,
      backgroundColor: context.colors.brandBlue,
      child:
          const Icon(Icons.cloud_upload_rounded, color: Colors.white, size: 24),
    );
  }
}

// ── Data model ──

/// Watches only the auto-backup waiting slice so scheduler transitions do
/// not rebuild the entire gallery scaffold.
class _AutoBackupBannerSliver extends ConsumerWidget {
  const _AutoBackupBannerSliver();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(
      autoBackupSchedulerProvider.select(
        (s) => s.isWaiting ? s : const AutoBackupState(),
      ),
    );
    return SliverToBoxAdapter(child: AutoBackupBanner(state: state));
  }
}

// ── Type filter chips ──

class _TypeFilter extends StatelessWidget {
  final String current;
  final ValueChanged<String> onChanged;
  const _TypeFilter({required this.current, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    const filters = [
      ('all', '全部', Icons.grid_view_rounded),
      ('photos', '照片', Icons.photo_rounded),
      ('videos', '视频', Icons.videocam_rounded),
    ];
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.sm,
        ),
        children: filters.map((f) {
          final (key, label, icon) = f;
          final s = current == key;
          return Padding(
            padding: const EdgeInsets.only(right: AppSpacing.sm),
            child: FilterChip(
              selected: s,
              avatar: Icon(
                icon,
                size: 16,
                color: s
                    ? context.colors.brandBlue
                    : context.colors.labelSecondary,
              ),
              label: Text(label),
              onSelected: (_) => onChanged(key),
              selectedColor: context.colors.brandBlue.withAlpha(25),
              labelStyle: TextStyle(
                fontSize: 14,
                fontWeight: s ? FontWeight.w600 : FontWeight.w500,
                color:
                    s ? context.colors.brandBlue : context.colors.labelPrimary,
              ),
              showCheckmark: false,
              side: BorderSide.none,
            ),
          );
        }).toList(),
      ),
    );
  }
}

// ── Animated FAB ──

/// Floating action button with animated upload arrow + progress arc + completion bounce.
///
/// States:
/// - **idle**: blue FAB + cloud upload icon (handled by caller)
/// - **running**: **green** FAB + cloud icon + arrow sliding upward (continuous flow) + progress arc
/// - **completed**: green FAB + checkmark with elastic bounce-in
class _AnimatedBackupFab extends StatefulWidget {
  final BackupTask task;
  final VoidCallback onTap;
  const _AnimatedBackupFab({required this.task, required this.onTap});

  @override
  State<_AnimatedBackupFab> createState() => _AnimatedBackupFabState();
}

class _AnimatedBackupFabState extends State<_AnimatedBackupFab>
    with TickerProviderStateMixin {
  late AnimationController _arrowCtrl;
  late AnimationController _doneCtrl;
  late Animation<double> _doneScale;
  late Animation<double> _arrowOffset;
  late Animation<double> _arrowOpacity;
  bool _wasDone = false;
  bool _showCheckmark = false;

  @override
  void initState() {
    super.initState();

    // Arrow: slides from bottom of cloud to top, fading out, then resets.
    _arrowCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    _arrowOffset = Tween(begin: 10.0, end: -10.0).animate(
      CurvedAnimation(parent: _arrowCtrl, curve: Curves.easeOut),
    );
    _arrowOpacity = Tween(begin: 1.0, end: 0.0).animate(
      CurvedAnimation(
        parent: _arrowCtrl,
        curve: const Interval(0.3, 0.9, curve: Curves.easeOut),
      ),
    );

    // Done: elastic bounce-in
    _doneCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    );
    _doneScale = CurvedAnimation(parent: _doneCtrl, curve: Curves.easeOutBack);

    if (widget.task.isRunning) _arrowCtrl.repeat();
    _wasDone = widget.task.isDone;
    if (_wasDone && widget.task.status == BackupStatus.completed) {
      _showCheckmark = true;
      _doneCtrl.forward();
    }
  }

  @override
  void didUpdateWidget(_AnimatedBackupFab old) {
    super.didUpdateWidget(old);

    final justCompleted = !_wasDone &&
        widget.task.isDone &&
        widget.task.status == BackupStatus.completed;
    final justStarted = !_wasDone &&
        widget.task.isRunning &&
        (!old.task.isRunning || old.task.isDone);

    if (justCompleted) {
      _arrowCtrl.stop();
      _arrowCtrl.reset();
      _showCheckmark = true;
      _doneCtrl.forward(from: 0.0);
    } else if (justStarted) {
      _showCheckmark = false;
      _arrowCtrl.repeat();
    }

    _wasDone = widget.task.isDone;
  }

  @override
  void dispose() {
    _arrowCtrl.dispose();
    _doneCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isGreen = widget.task.isRunning || _showCheckmark;
    return FloatingActionButton(
      onPressed: widget.onTap,
      backgroundColor:
          isGreen ? context.colors.brandGreen : context.colors.brandBlue,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // ── Progress arc ring ──
          SizedBox(
            width: 36,
            height: 36,
            child: CircularProgressIndicator(
              value: widget.task.progress,
              strokeWidth: 2.5,
              strokeCap: StrokeCap.round,
              backgroundColor: Colors.white.withAlpha(35),
              valueColor: const AlwaysStoppedAnimation<Color>(Colors.white),
            ),
          ),

          // ── Running: cloud + animated upward arrow ──
          if (widget.task.isRunning)
            SizedBox(
              width: 22,
              height: 24,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  const Center(
                    child: Icon(
                      Icons.cloud_rounded,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                  // Arrow A — slides from bottom to top
                  Positioned.fill(
                    child: AnimatedBuilder(
                      animation: _arrowCtrl,
                      builder: (context, child) {
                        return Transform.translate(
                          offset: Offset(0, _arrowOffset.value),
                          child: Opacity(
                            opacity: _arrowOpacity.value,
                            child: const Icon(
                              Icons.arrow_upward_rounded,
                              color: Colors.white,
                              size: 12,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  // Arrow B — half-cycle offset for continuous feel
                  Positioned.fill(
                    child: AnimatedBuilder(
                      animation: _arrowCtrl,
                      builder: (context, child) {
                        // Phase-shifted: starts disappearing as A begins
                        final t = (_arrowCtrl.value + 0.5) % 1.0;
                        final offset = 10.0 - 20.0 * t;
                        final opacity = t < 0.3
                            ? 1.0
                            : (t < 0.9 ? 1.0 - (t - 0.3) / 0.6 : 0.0);
                        return Transform.translate(
                          offset: Offset(0, offset),
                          child: Opacity(
                            opacity: opacity,
                            child: const Icon(
                              Icons.arrow_upward_rounded,
                              color: Colors.white,
                              size: 12,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),

          // ── Completed: checkmark bounce ──
          if (_showCheckmark)
            AnimatedBuilder(
              animation: _doneScale,
              builder: (context, child) {
                return Transform.scale(
                  scale: _doneScale.value,
                  child: const Icon(
                    Icons.check_circle_rounded,
                    color: Colors.white,
                    size: 22,
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

class _SelectionCount extends StatelessWidget {
  final int count;
  const _SelectionCount({required this.count});
  @override
  Widget build(BuildContext context) => Center(
        child: Container(
          margin: const EdgeInsets.only(right: AppSpacing.sm),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.xxs,
          ),
          decoration: BoxDecoration(
            color: context.colors.brandBlue.withAlpha(25),
            borderRadius: BorderRadius.circular(AppRadius.sm),
          ),
          child: Text(
            '已选 $count',
            style: TextStyle(
              color: context.colors.brandBlue,
              fontWeight: FontWeight.w600,
              fontSize: 14,
            ),
          ),
        ),
      );
}
