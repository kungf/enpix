import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/presentation/shared/utils/format_bytes.dart';
import 'package:enpix/presentation/shared/widgets/enpix_list_tile.dart';
import 'package:enpix/presentation/shared/widgets/enpix_section.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/thumbnail/thumbnail_loader.dart';

/// Cloud thumbnail cache management — shows on-disk size and clears it.
class CacheSection extends ConsumerStatefulWidget {
  const CacheSection({super.key});

  @override
  ConsumerState<CacheSection> createState() => _CacheSectionState();
}

class _CacheSectionState extends ConsumerState<CacheSection> {
  static final _log = Logger('CacheSection');
  int? _sizeBytes;
  bool _clearing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshSize());
  }

  Future<void> _refreshSize() async {
    try {
      final bytes = await ref.read(thumbnailStoreProvider).sizeInBytes();
      if (mounted) setState(() => _sizeBytes = bytes);
    } on Exception catch (e) {
      _log.warning('Reading thumbnail cache size failed: $e');
    }
  }

  Future<void> _confirmClear() async {
    final size = _sizeBytes ?? 0;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清除缩略图缓存'),
        content: Text(
          '将删除本地缓存的云端缩略图（${formatBytes(size)}）。'
          '再次浏览云端照片时会重新下载并解密。',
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
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _clearing = true);
    final store = ref.read(thumbnailStoreProvider);
    try {
      await store.clear();
      ref.read(cloudThumbnailLoaderProvider).clear();
      final bytes = await store.sizeInBytes();
      if (!mounted) return;
      setState(() {
        _sizeBytes = bytes;
        _clearing = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('缩略图缓存已清除')),
      );
    } on Exception catch (e) {
      _log.warning('Clearing thumbnail cache failed: $e');
      if (!mounted) return;
      setState(() => _clearing = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('清除失败: $e'),
          backgroundColor: context.colors.brandRed,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(settingsVisibleTickProvider, (previous, next) {
      if (previous != next) unawaited(_refreshSize());
    });
    final size = _sizeBytes;
    final canClear = size != null && size > 0 && !_clearing;
    return EnpixSection(
      header: '缓存',
      footer: '云端照片的本地缩略图缓存，仅用于加速浏览；清除后再次查看会重新下载并解密。',
      children: [
        EnpixListTile(
          icon: Icons.photo_library_outlined,
          title: '云端缩略图缓存',
          subtitle: size == null ? '计算中…' : formatBytes(size),
          trailing: TextButton(
            onPressed: canClear ? _confirmClear : null,
            child: Text(_clearing ? '清除中…' : '清除'),
          ),
        ),
      ],
    );
  }
}
