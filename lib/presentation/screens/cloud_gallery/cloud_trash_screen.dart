import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/presentation/shared/widgets/enpix_empty_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_error_state.dart';
import 'package:enpix/presentation/shared/widgets/enpix_loading_state.dart';
import 'package:enpix/services/cloud/cloud_providers.dart';
import 'package:enpix/services/cloud/cloud_trash.dart';
import 'package:enpix/services/providers.dart';

/// Cloud recycle bin — deleted items are retained for 30 days and can be
/// restored to the active cloud gallery.
class CloudTrashScreen extends ConsumerStatefulWidget {
  const CloudTrashScreen({super.key});

  @override
  ConsumerState<CloudTrashScreen> createState() => _CloudTrashScreenState();
}

class _CloudTrashScreenState extends ConsumerState<CloudTrashScreen> {
  final Logger _log = Logger('CloudTrashScreen');
  bool _loading = true;
  String _error = '';
  List<TrashedCloudMedia> _items = const [];
  final Set<String> _restoring = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  Future<void> _load() async {
    if (!mounted) return;
    if (!ref.read(credentialServiceProvider).isSessionActive) {
      setState(() {
        _loading = false;
        _items = const [];
        _error = kCloudSessionLockedMessage;
      });
      return;
    }
    final gateway = ref.read(cloudTrashGatewayProvider);
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final items = await gateway.listTrash();
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } on StorageNotConfiguredException {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '尚未配置 S3 存储，请前往设置完成配置';
      });
    } on Exception catch (e) {
      _log.warning('Load trash failed: $e');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取回收站失败，请稍后重试';
      });
    }
  }

  Future<void> _restore(TrashedCloudMedia item) async {
    final restoringKey = item.trashOriginalKey;
    if (_restoring.contains(restoringKey)) return;
    if (!ref.read(credentialServiceProvider).isSessionActive) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text(kCloudSessionLockedMessage)),
      );
      return;
    }
    setState(() => _restoring.add(restoringKey));
    final gateway = ref.read(cloudTrashGatewayProvider);
    final tracker = ref.read(uploadTrackerProvider);
    final timelineTick = ref.read(timelineRefreshTickProvider.notifier);
    final messenger = ScaffoldMessenger.of(context);
    final red = context.colors.brandRed;
    try {
      final report = await gateway.restoreAll([item]);
      if (report.restored > 0) {
        final restoredIds = report.restoredFileIds.isNotEmpty
            ? report.restoredFileIds
            : <String>[item.fileId];
        try {
          await tracker.markRestoredByFileIds(restoredIds);
        } on Exception catch (e) {
          _log.warning('Failed to restore tracker links: $e');
        }
        timelineTick.state++;
        if (mounted) {
          final restoredSet = restoredIds.toSet();
          setState(() {
            _items = List<TrashedCloudMedia>.unmodifiable(
              _items.where(
                (candidate) => !restoredSet.contains(candidate.fileId),
              ),
            );
          });
        }
      }
      if (!mounted) return;
      final failed = report.failures.isNotEmpty || report.restored == 0;
      messenger.showSnackBar(
        SnackBar(
          content: Text(failed ? '恢复失败，请稍后重试' : '已恢复到云端'),
          backgroundColor: failed ? red : null,
        ),
      );
    } on Exception catch (e) {
      _log.warning('Restore failed: $e');
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: const Text('恢复失败，请稍后重试'),
          backgroundColor: red,
        ),
      );
    } finally {
      if (mounted) setState(() => _restoring.remove(restoringKey));
    }
  }

  static String _formatDate(DateTime date) {
    final local = date.toLocal();
    return '${local.year}-${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(sessionTickProvider, (previous, next) {
      if (previous == next) return;
      if (!ref.read(credentialServiceProvider).isSessionActive) {
        if (mounted) {
          setState(() {
            _items = const [];
            _loading = false;
            _error = kCloudSessionLockedMessage;
          });
        }
        return;
      }
      unawaited(_load());
    });
    return Scaffold(
      backgroundColor: context.colors.backgroundPrimary,
      appBar: AppBar(title: const Text('回收站')),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const EnpixLoadingState(message: '正在读取回收站...');
    }
    if (_error.isNotEmpty) {
      final locked = _error == kCloudSessionLockedMessage;
      return EnpixErrorState(
        title: locked ? '会话已锁定' : '无法加载回收站',
        subtitle: _error,
        onRetry: _load,
      );
    }
    if (_items.isEmpty) {
      return const EnpixEmptyState(
        icon: Icons.restore_from_trash_rounded,
        title: '回收站为空',
        subtitle: '删除的云端照片会在这里保留 30 天，期间可恢复',
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.lg,
            AppSpacing.md,
            AppSpacing.lg,
            AppSpacing.sm,
          ),
          child: Text(
            '回收站中的照片会保留 30 天，到期后自动永久清理。',
            style: TextStyle(
              fontSize: 13,
              color: context.colors.labelSecondary,
            ),
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.only(bottom: AppSpacing.xl),
            itemCount: _items.length,
            itemBuilder: (context, index) {
              final item = _items[index];
              final working = _restoring.contains(item.trashOriginalKey);
              final kind = item.media.isVideo ? '云端视频' : '云端照片';
              final deleted = _formatDate(item.deletedAt);
              final expires = _formatDate(item.expiresAt);
              return ListTile(
                key: Key('trash_item_${item.media.originalKey}'),
                leading: Icon(
                  Icons.delete_outline_rounded,
                  color: context.colors.labelSecondary,
                ),
                title: Text(
                  kind,
                  semanticsLabel: '$kind，删除于 $deleted，保留至 $expires',
                ),
                subtitle: Text('删除于 $deleted · 保留至 $expires'),
                trailing: Tooltip(
                  message: '恢复到云端',
                  child: TextButton(
                    key: Key('trash_restore_${item.media.originalKey}'),
                    onPressed: working ? null : () => unawaited(_restore(item)),
                    child: Text(working ? '恢复中…' : '恢复'),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
