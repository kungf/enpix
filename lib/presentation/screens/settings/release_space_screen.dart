import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/core/utils/format_bytes.dart';
import 'package:enpix/presentation/shared/widgets/enpix_empty_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_error_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_list_tile.dart';
import 'package:enpix/presentation/shared/widgets/enpix_loading_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_section.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/release/space_release_service.dart';
import 'package:enpix/services/thumbnail/thumbnail_loader.dart';

/// Preview-and-confirm flow for removing local originals that already have a
/// verified cloud backup. Cloud copies and the thumbnail cache stay intact.
class ReleaseSpaceScreen extends ConsumerStatefulWidget {
  const ReleaseSpaceScreen({super.key});

  @override
  ConsumerState<ReleaseSpaceScreen> createState() => _ReleaseSpaceScreenState();
}

class _ReleaseSpaceScreenState extends ConsumerState<ReleaseSpaceScreen> {
  final Logger _log = Logger('ReleaseSpaceScreen');
  bool _loading = true;
  bool _deleting = false;
  String _error = '';
  SpaceReleasePlan _plan = const SpaceReleasePlan([]);
  final Set<String> _selected = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  Future<void> _load() async {
    if (!mounted) return;
    final service = ref.read(spaceReleaseServiceProvider);
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final plan = await service.scan();
      if (!mounted) return;
      setState(() {
        _plan = plan;
        _selected
          ..clear()
          ..addAll(plan.candidates.map((candidate) => candidate.id));
        _loading = false;
      });
    } on SpaceReleasePermissionException {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '未授予相册权限，请在系统设置中允许访问照片';
      });
    } on Exception catch (e) {
      _log.warning('Scan failed: $e');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '扫描本地照片失败，请稍后重试';
      });
    }
  }

  int get _selectedBytes => _plan.candidates
      .where((candidate) => _selected.contains(candidate.id))
      .fold<int>(0, (sum, candidate) => sum + candidate.sizeBytes);

  void _toggle(String id) {
    if (_deleting) return;
    setState(() {
      if (!_selected.add(id)) _selected.remove(id);
    });
  }

  void _toggleAll() {
    if (_deleting) return;
    setState(() {
      if (_selected.length == _plan.count) {
        _selected.clear();
      } else {
        _selected
          ..clear()
          ..addAll(_plan.candidates.map((candidate) => candidate.id));
      }
    });
  }

  Future<void> _confirmRelease() async {
    if (_selected.isEmpty || _deleting) return;
    final selectedIds = Set<String>.of(_selected);
    final bytes = _selectedBytes;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('释放本地空间？'),
        content: Text(
          '将从设备相册删除选中的 ${selectedIds.length} 张本地原图'
          '（预计释放 ${formatBytes(bytes)}）。\n\n'
          '云端备份和缩略图缓存会保留，删除后仍可在云端查看。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: TextButton.styleFrom(
              foregroundColor: dialogContext.colors.brandRed,
            ),
            child: const Text('确认释放'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final service = ref.read(spaceReleaseServiceProvider);
    final timelineTick = ref.read(timelineRefreshTickProvider.notifier);
    final libraryTick = ref.read(localLibraryRefreshTickProvider.notifier);
    final messenger = ScaffoldMessenger.of(context);
    final colors = context.colors;
    setState(() => _deleting = true);
    try {
      final result = await service.delete(selectedIds);
      timelineTick.state++;
      libraryTick.state++;
      final deletedSet = result.deletedIds.toSet();
      final freedBytes = _plan.candidates
          .where((candidate) => deletedSet.contains(candidate.id))
          .fold<int>(0, (sum, candidate) => sum + candidate.sizeBytes);
      if (!mounted) return;
      final unreleased = result.failedIds.length + result.skippedIds.length;
      final String message;
      final Color color;
      if (result.deleted == 0) {
        message = '未释放任何照片，请稍后重试';
        color = colors.brandRed;
      } else if (unreleased > 0) {
        message = '已释放 ${formatBytes(freedBytes)}（${result.deleted} 张），'
            '$unreleased 张未释放';
        color = colors.brandOrange;
      } else {
        message = '已释放 ${formatBytes(freedBytes)}（${result.deleted} 张）';
        color = colors.brandGreen;
      }
      messenger.showSnackBar(
        SnackBar(content: Text(message), backgroundColor: color),
      );
      await _load();
    } on Exception catch (e) {
      _log.warning('Release failed: $e');
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: const Text('释放失败，请稍后重试'),
          backgroundColor: colors.brandRed,
        ),
      );
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final selectedBytes = _selectedBytes;
    final allSelected = _plan.isNotEmpty && _selected.length == _plan.count;
    return Scaffold(
      backgroundColor: context.colors.backgroundPrimary,
      appBar: AppBar(
        title: const Text('释放空间'),
        actions: [
          if (!_loading && _error.isEmpty && _plan.isNotEmpty)
            TextButton(
              key: const Key('release_space_toggle_all'),
              onPressed: _deleting ? null : _toggleAll,
              child: Text(allSelected ? '取消全选' : '全选'),
            ),
        ],
      ),
      body: _buildBody(),
      bottomNavigationBar: _loading || _error.isNotEmpty || _plan.isEmpty
          ? null
          : SafeArea(
              top: false,
              child: Container(
                color: context.colors.backgroundSecondary,
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.lg,
                  vertical: AppSpacing.sm,
                ),
                child: FilledButton.icon(
                  key: const Key('release_space_delete_button'),
                  onPressed:
                      _selected.isEmpty || _deleting ? null : _confirmRelease,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                  ),
                  icon: const Icon(Icons.cleaning_services_rounded, size: 18),
                  label: Text(
                    _deleting ? '正在释放…' : '释放所选（${formatBytes(selectedBytes)}）',
                  ),
                ),
              ),
            ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const EnpixLoadingState(message: '正在查找已校验备份的照片...');
    }
    if (_error.isNotEmpty) {
      return EnpixErrorState(
        title: '无法扫描照片',
        subtitle: _error,
        onRetry: _load,
      );
    }
    if (_plan.isEmpty) {
      return const EnpixEmptyState(
        icon: Icons.cleaning_services_rounded,
        title: '没有可释放的照片',
        subtitle: '只有已下载到本机且通过上传校验的云端备份，才会出现在这里',
      );
    }
    return Column(
      children: [
        Container(
          margin: const EdgeInsets.all(AppSpacing.lg),
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: BoxDecoration(
            color: context.colors.backgroundSecondary,
            borderRadius: BorderRadius.circular(AppRadius.md),
          ),
          child: Row(
            children: [
              Icon(
                Icons.cloud_done_rounded,
                color: context.colors.brandGreen,
                size: 22,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '可释放 ${formatBytes(_plan.totalBytes)}',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: context.colors.labelPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '共 ${_plan.count} 张已校验备份，已选 ${_selected.length} 张',
                      style: TextStyle(
                        fontSize: 13,
                        color: context.colors.labelSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.only(bottom: AppSpacing.lg),
            itemCount: _plan.candidates.length,
            itemBuilder: (context, index) {
              final candidate = _plan.candidates[index];
              final selected = _selected.contains(candidate.id);
              return CheckboxListTile(
                key: Key('release_candidate_${candidate.id}'),
                value: selected,
                onChanged: _deleting ? null : (_) => _toggle(candidate.id),
                secondary: ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.xs),
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: _ReleaseThumbnail(assetId: candidate.id),
                  ),
                ),
                title: Text(
                  '${candidate.createdAt.year}-'
                  '${candidate.createdAt.month.toString().padLeft(2, '0')}-'
                  '${candidate.createdAt.day.toString().padLeft(2, '0')} 拍摄',
                ),
                subtitle: Text(formatBytes(candidate.sizeBytes)),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _ReleaseThumbnail extends ConsumerStatefulWidget {
  final String assetId;

  const _ReleaseThumbnail({required this.assetId});

  @override
  ConsumerState<_ReleaseThumbnail> createState() => _ReleaseThumbnailState();
}

class _ReleaseThumbnailState extends ConsumerState<_ReleaseThumbnail> {
  late Future<Uint8List?> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  @override
  void didUpdateWidget(covariant _ReleaseThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.assetId != widget.assetId) {
      _future = _load();
    }
  }

  Future<Uint8List?> _load() {
    final localLoader = ref.read(localThumbnailLoaderProvider);
    final releaseLoader = ref.read(spaceReleaseThumbnailProvider);
    return localLoader.load(
      widget.assetId,
      () => releaseLoader(widget.assetId),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List?>(
      future: _future,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null || bytes.isEmpty) {
          return ExcludeSemantics(
            child: Container(
              width: 48,
              height: 48,
              color: context.colors.fillSecondary,
              child: Icon(
                Icons.photo_outlined,
                color: context.colors.labelTertiary,
              ),
            ),
          );
        }
        return ExcludeSemantics(
          child: Image.memory(
            bytes,
            width: 48,
            height: 48,
            fit: BoxFit.cover,
            gaplessPlayback: true,
          ),
        );
      },
    );
  }
}

/// Settings entry point to [ReleaseSpaceScreen].
class ReleaseSpaceSection extends ConsumerWidget {
  const ReleaseSpaceSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return EnpixSection(
      header: '释放空间',
      footer: '只列出已下载到本机且通过上传校验的备份照片，删除前可预览确认；云端备份和缩略图缓存保留。',
      children: [
        EnpixListTile(
          icon: Icons.cleaning_services_rounded,
          title: '释放本地空间',
          subtitle: '删除已校验备份的本地原图，云端照片仍可查看',
          trailing: TextButton(
            key: const Key('open_release_space'),
            onPressed: () => unawaited(
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const ReleaseSpaceScreen(),
                ),
              ),
            ),
            child: const Text('预览'),
          ),
        ),
      ],
    );
  }
}
