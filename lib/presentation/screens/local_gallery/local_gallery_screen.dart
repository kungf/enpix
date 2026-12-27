import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:enpix/core/constants/app_constants.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/presentation/shared/widgets/enpix_loading_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_empty_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_error_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_progress.dart';
import 'package:enpix/presentation/shared/widgets/photo_viewer.dart';
import 'package:enpix/presentation/shared/widgets/selection_action_bar.dart';
import 'package:enpix/presentation/shared/widgets/auto_backup_banner.dart';
import 'package:enpix/presentation/shared/widgets/backup_progress_widgets.dart';
import 'package:enpix/presentation/screens/settings/dialogs/unlock_and_reset_dialogs.dart';
import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/presentation/shared/utils/format_duration.dart';
import 'package:enpix/services/thumbnail/thumbnail_loader.dart';
import 'package:enpix/services/upload/auto_backup_providers.dart';
import 'package:enpix/services/upload/auto_backup_scheduler.dart';
import 'package:enpix/services/upload/backup_task.dart';

/// Local photo browser — device photos grouped by day.
///
/// Design decisions:
/// - Type filter chips at top for photos/videos/all
/// - Date headers with count indicator
/// - 3-column grid with selection and upload status
/// - Long-press selection with visual feedback
/// - Immersive photo viewer with EXIF info
/// - Skeleton loading states
class LocalGalleryScreen extends ConsumerStatefulWidget {
  final VoidCallback? onNavigateToSettings;

  const LocalGalleryScreen({super.key, this.onNavigateToSettings});

  @override
  ConsumerState<LocalGalleryScreen> createState() => _LocalGalleryScreenState();
}

class _LocalGalleryScreenState extends ConsumerState<LocalGalleryScreen>
    with SingleTickerProviderStateMixin {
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

  // ── Filter ──
  String _filter = 'all';
  final Set<String> _uploadedIds = {};

  // ── Sectioned data ──
  late List<_DaySection> _sections = [];

  @override
  void initState() {
    super.initState();
    _requestPermission();
    // Reset backup state when task completes — avoids side-effect in build().
    ref.listenManual(backupManagerProvider, (prev, next) {
      if (prev?.isDone != true && next.isDone) {
        // Delay reset so the completion animation plays.
        Future.delayed(const Duration(milliseconds: 2500), () {
          if (mounted) ref.read(backupManagerProvider.notifier).reset();
        });
      }
    });
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  // ── Permission ──

  Future<void> _requestPermission() async {
    setState(() => _loadingPermission = true);
    try {
      if (AppConstants.isIntegrationTest) {
        _hasPermission = true;
        await _loadUploadedIds();
        setState(() => _loadingPermission = false);
        return;
      }

      final state = await PhotoManager.requestPermissionExtend();
      _hasPermission = state.isAuth || state.hasAccess;
      if (_hasPermission) {
        await _loadAlbum();
        await _loadUploadedIds();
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

  Future<void> _loadMore() async {
    if (_loading || !_hasMore || _album == null) return;
    setState(() => _loading = true);
    try {
      final assets = await _album!.getAssetListPaged(
        page: _page,
        size: _pageSize,
      );
      if (assets.isEmpty || assets.length < _pageSize) _hasMore = false;
      _assets.addAll(assets);
      _page++;
      _rebuildSections();
    } on Exception catch (e) {
      _error = true;
      _errorMsg = e.toString();
    }
    if (mounted) setState(() => _loading = false);
  }

  // ── Upload tracker ──

  Future<void> _loadUploadedIds() async {
    final ids = await ref.read(uploadTrackerProvider).uploadedAssetIds;
    if (mounted) setState(() => _uploadedIds.addAll(ids));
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
    final ids = await ref.read(uploadTrackerProvider).uploadedAssetIds;
    if (mounted) setState(() => _uploadedIds.addAll(ids));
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
    final ids = await ref.read(uploadTrackerProvider).uploadedAssetIds;
    if (mounted) setState(() => _uploadedIds.addAll(ids));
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

  void _rebuildSections() {
    final Map<String, List<AssetEntity>> groups = {};
    for (final asset in _filteredAssets) {
      final date = asset.createDateTime;
      final key =
          '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
      groups.putIfAbsent(key, () => []);
      groups[key]!.add(asset);
    }
    final sortedKeys = groups.keys.toList()..sort((a, b) => b.compareTo(a));
    _sections = [];
    for (final key in sortedKeys) {
      final assets = groups[key]!;
      _sections.add(
        _DaySection(
          dateKey: key,
          label: _formatDateLabel(key),
          assets: assets,
        ),
      );
    }
  }

  String _formatDateLabel(String key) {
    final parts = key.split('-');
    final date =
        DateTime(int.parse(parts[0]), int.parse(parts[1]), int.parse(parts[2]));
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = today.subtract(const Duration(days: 1));
    final d = DateTime(date.year, date.month, date.day);
    if (d == today) return '今天';
    if (d == yesterday) return '昨天';
    return '${date.year}年${date.month}月${date.day}日';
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
      body: _buildBody(),
      floatingActionButton: _buildFab(),
      bottomNavigationBar: _selectionMode && _selected.isNotEmpty
          ? SelectionActionBar(
              count: _selected.length,
              onUpload: _uploadSelected,
              onCancel: _exitSelection,
            )
          : null,
    );
  }

  Widget _buildBody() {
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
    if (_assets.isEmpty && !_loading) {
      return const EnpixEmptyState(
        icon: Icons.photo_library_outlined,
        title: '还没有照片',
        subtitle: '拍摄照片后会显示在这里',
      );
    }

    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n is ScrollEndNotification &&
            n.metrics.pixels >= n.metrics.maxScrollExtent - 500) {
          _loadMore();
        }
        return false;
      },
      child: CustomScrollView(
        controller: _scrollCtrl,
        slivers: [
          const _AutoBackupBannerSliver(),
          SliverToBoxAdapter(
            child: _TypeFilter(
              current: _filter,
              onChanged: (v) {
                setState(() => _filter = v);
                _rebuildSections();
              },
            ),
          ),
          for (final section in _sections) ...[
            SliverToBoxAdapter(child: _DayHeader(section: section)),
            SliverGrid(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                crossAxisSpacing: 2,
                mainAxisSpacing: 2,
              ),
              delegate: SliverChildBuilderDelegate(
                (context, index) {
                  final asset = section.assets[index];
                  return _AssetThumb(
                    asset: asset,
                    selected: _selected.contains(asset.id),
                    isUploaded: _uploadedIds.contains(asset.id),
                    onTap: () => _selectionMode
                        ? _toggleSelection(asset.id)
                        : _openViewer(asset),
                    onLongPress: () => _toggleSelection(asset.id),
                  );
                },
                childCount: section.assets.length,
              ),
            ),
          ],
          if (_loading)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.all(AppSpacing.xl),
                child: Center(child: EnpixCircularProgress()),
              ),
            ),
          const SliverPadding(padding: EdgeInsets.only(bottom: 100)),
        ],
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

class _DaySection {
  final String dateKey;
  final String label;
  final List<AssetEntity> assets;
  const _DaySection({
    required this.dateKey,
    required this.label,
    required this.assets,
  });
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

// ── Section header ──

class _DayHeader extends StatelessWidget {
  final _DaySection section;
  const _DayHeader({required this.section});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.xl,
        AppSpacing.lg,
        AppSpacing.sm,
      ),
      child: Row(
        children: [
          Text(
            section.label,
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w700,
              color: context.colors.labelPrimary,
              letterSpacing: -0.5,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xxs,
            ),
            decoration: BoxDecoration(
              color: context.colors.fillSecondary,
              borderRadius: BorderRadius.circular(AppRadius.sm),
            ),
            child: Text(
              '${section.assets.length}',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: context.colors.labelSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ── Thumbnail widget ──

class _AssetThumb extends ConsumerStatefulWidget {
  final AssetEntity asset;
  final bool selected;
  final bool isUploaded;
  final VoidCallback? onTap, onLongPress;
  const _AssetThumb({
    required this.asset,
    this.selected = false,
    this.isUploaded = false,
    this.onTap,
    this.onLongPress,
  });
  @override
  ConsumerState<_AssetThumb> createState() => _AssetThumbState();
}

class _AssetThumbState extends ConsumerState<_AssetThumb> {
  Uint8List? _thumb;

  @override
  void initState() {
    super.initState();
    _loadThumb();
  }

  Future<void> _loadThumb() async {
    final data = await ref.read(localThumbnailLoaderProvider).load(
          widget.asset.id,
          () => widget.asset.thumbnailDataWithSize(
            const ThumbnailSize(256, 256),
            format: ThumbnailFormat.jpeg,
          ),
        );
    if (mounted) setState(() => _thumb = data);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.xxs),
            child: _thumb != null
                ? Image.memory(_thumb!, fit: BoxFit.cover)
                : Container(color: context.colors.fillSecondary),
          ),
          if (widget.asset.type == AssetType.video)
            Positioned(
              bottom: 4,
              left: 4,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(3),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.play_arrow_rounded,
                      size: 14,
                      color: Colors.white,
                    ),
                    Text(
                      formatDuration(widget.asset.duration),
                      style: const TextStyle(color: Colors.white, fontSize: 10),
                    ),
                  ],
                ),
              ),
            ),
          if (widget.isUploaded && !widget.selected)
            Positioned(
              top: 4,
              right: 4,
              child: Container(
                width: 16,
                height: 16,
                decoration: BoxDecoration(
                  color: context.colors.brandGreen,
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.cloud_done_rounded,
                  size: 10,
                  color: Colors.white,
                ),
              ),
            ),
          if (widget.selected)
            Container(
              decoration: BoxDecoration(
                color: context.colors.brandBlue.withAlpha(60),
                border: Border.all(color: context.colors.brandBlue, width: 2),
                borderRadius: BorderRadius.circular(AppRadius.xxs),
              ),
              child: Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.check_circle_rounded,
                    color: context.colors.brandBlue,
                    size: 22,
                  ),
                ),
              ),
            ),
        ],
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
