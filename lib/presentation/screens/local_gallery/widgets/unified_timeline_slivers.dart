import 'package:flutter/material.dart';

import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/presentation/shared/widgets/offline_banner.dart';
import 'package:enpix/services/timeline/unified_timeline.dart';

/// Builds the tile widget for one unified-timeline item.
typedef TimelineTileBuilder = Widget Function(
  BuildContext context,
  TimelineItem item,
  bool isSelected,
  bool isSelectionMode,
);

/// Slivers for the unified local + cloud timeline: offline banner, day
/// headers, and 3-column photo grids.
class UnifiedTimelineSlivers extends StatelessWidget {
  const UnifiedTimelineSlivers({
    super.key,
    required this.sections,
    required this.isSelectionMode,
    required this.selectedAssetIds,
    required this.tileBuilder,
    this.isOffline = false,
    this.errorMessage = '',
    this.onRetryCloud,
  });

  final List<TimelineDaySection> sections;
  final bool isSelectionMode;
  final Set<String> selectedAssetIds;
  final TimelineTileBuilder tileBuilder;
  final bool isOffline;

  /// Cloud listing error to surface above the timeline (empty when none).
  final String errorMessage;
  final VoidCallback? onRetryCloud;

  @override
  Widget build(BuildContext context) {
    return SliverMainAxisGroup(
      slivers: [
        if (isOffline)
          SliverToBoxAdapter(
            child: OfflineBanner(
              message: '云端离线 · 显示缓存的云端缩略图',
              onRetry: onRetryCloud,
            ),
          )
        else if (errorMessage.isNotEmpty)
          SliverToBoxAdapter(
            child: OfflineBanner(
              message: '云端加载失败：$errorMessage',
              icon: Icons.error_outline_rounded,
              onRetry: onRetryCloud,
            ),
          ),
        for (final section in sections) ...[
          SliverToBoxAdapter(child: _DayHeader(section: section)),
          SliverGrid(
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              crossAxisSpacing: AppSpacing.xxs,
              mainAxisSpacing: AppSpacing.xxs,
            ),
            delegate: _sectionDelegate(section),
          ),
        ],
      ],
    );
  }

  SliverChildBuilderDelegate _sectionDelegate(TimelineDaySection section) {
    final indexByKey = <String, int>{
      for (var i = 0; i < section.items.length; i++) section.items[i].key: i,
    };
    return SliverChildBuilderDelegate(
      (context, index) {
        final item = section.items[index];
        final assetId = item.assetId;
        final isSelected =
            assetId != null && selectedAssetIds.contains(assetId);
        return KeyedSubtree(
          key: ValueKey<String>(item.key),
          child: tileBuilder(context, item, isSelected, isSelectionMode),
        );
      },
      findChildIndexCallback: (key) {
        if (key is ValueKey<String>) return indexByKey[key.value];
        return null;
      },
      childCount: section.items.length,
    );
  }
}

class _DayHeader extends StatelessWidget {
  const _DayHeader({required this.section});

  final TimelineDaySection section;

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
              '${section.items.length}',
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
