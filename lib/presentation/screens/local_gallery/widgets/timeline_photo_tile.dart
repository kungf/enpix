import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/presentation/shared/utils/format_duration.dart';
import 'package:enpix/services/timeline/unified_timeline.dart';

/// One photo tile in the unified local + cloud timeline.
///
/// Shows a status badge (已备份 / 仅本地 / 仅云端) unless the photo is
/// selectable and selection mode is active. Cloud-only photos are not
/// selectable for local upload; they still open the cloud viewer on tap.
class TimelinePhotoTile extends StatefulWidget {
  const TimelinePhotoTile({
    super.key,
    required this.item,
    required this.loadThumbnail,
    this.isSelected = false,
    this.isSelectionMode = false,
    this.selectable = true,
    this.duration,
    this.onTap,
    this.onLongPress,
  });

  final TimelineItem item;
  final Future<Uint8List?> Function() loadThumbnail;
  final bool isSelected;
  final bool isSelectionMode;
  final bool selectable;
  final Duration? duration;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  State<TimelinePhotoTile> createState() => _TimelinePhotoTileState();
}

class _TimelinePhotoTileState extends State<TimelinePhotoTile> {
  Uint8List? _thumb;
  bool _loading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant TimelinePhotoTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.key != widget.item.key) {
      _thumb = null;
      _loading = true;
      _failed = false;
      _load();
    }
  }

  Future<void> _load() async {
    final key = widget.item.key;
    Uint8List? data;
    try {
      data = await widget.loadThumbnail();
    } on Exception catch (_) {
      data = null;
    }
    // Drop results for an item this state no longer represents (tiles are
    // recycled by index when sections change).
    if (!mounted || widget.item.key != key) return;
    setState(() {
      _thumb = data;
      _loading = false;
      _failed = data == null;
    });
  }

  void _retry() {
    setState(() {
      _loading = true;
      _failed = false;
    });
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final failed = !_loading && _failed;
    return GestureDetector(
      onTap: widget.onTap,
      onLongPress: widget.selectable ? widget.onLongPress : null,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _buildImage(context),
          if (widget.item.isVideo) _buildVideoOverlay(),
          if (failed) _buildRetryButton(),
          if (widget.isSelectionMode && widget.selectable)
            _buildSelectionOverlay(context)
          else
            _StatusBadge(status: widget.item.status),
        ],
      ),
    );
  }

  Widget _buildRetryButton() {
    return Positioned(
      top: AppSpacing.xs,
      left: AppSpacing.xs,
      child: Semantics(
        button: true,
        label: '重试加载缩略图',
        child: GestureDetector(
          onTap: _retry,
          child: Container(
            width: 24,
            height: 24,
            decoration: const BoxDecoration(
              color: Colors.black54,
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.refresh_rounded,
              size: 14,
              color: Colors.white,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildImage(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.xxs),
      child: _loading
          ? Container(color: context.colors.fillSecondary)
          : _thumb != null
              ? Image.memory(_thumb!, fit: BoxFit.cover)
              : Container(
                  color: context.colors.fillSecondary,
                  child: Icon(
                    Icons.broken_image_outlined,
                    color: context.colors.brandGray,
                    size: 28,
                  ),
                ),
    );
  }

  Widget _buildVideoOverlay() {
    final duration = widget.duration ?? Duration.zero;
    return Positioned(
      bottom: AppSpacing.xs,
      left: AppSpacing.xs,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        decoration: BoxDecoration(
          color: Colors.black54,
          borderRadius: BorderRadius.circular(3),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.play_arrow_rounded, size: 14, color: Colors.white),
            Text(
              formatDuration(duration.inSeconds),
              style: const TextStyle(color: Colors.white, fontSize: 10),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSelectionOverlay(BuildContext context) {
    final selected = widget.isSelected;
    return Container(
      decoration: BoxDecoration(
        color: selected ? Colors.black38 : Colors.transparent,
        border: selected
            ? Border.all(color: context.colors.brandBlue, width: 3)
            : null,
        borderRadius: BorderRadius.circular(AppRadius.xxs),
      ),
      child: Align(
        alignment: Alignment.topRight,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xs),
          child: Icon(
            selected
                ? Icons.check_circle_rounded
                : Icons.radio_button_unchecked_rounded,
            size: 22,
            color: selected ? context.colors.brandBlue : Colors.white,
          ),
        ),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.status});

  final TimelineItemStatus status;

  @override
  Widget build(BuildContext context) {
    final background = switch (status) {
      TimelineItemStatus.backedUp => context.colors.brandGreen,
      TimelineItemStatus.localOnly => context.colors.brandOrange,
      TimelineItemStatus.cloudOnly => context.colors.brandPurple,
    };
    final icon = switch (status) {
      TimelineItemStatus.backedUp => Icons.cloud_done_rounded,
      TimelineItemStatus.localOnly => Icons.cloud_upload_rounded,
      TimelineItemStatus.cloudOnly => Icons.cloud_rounded,
    };
    final label = switch (status) {
      TimelineItemStatus.backedUp => '已备份',
      TimelineItemStatus.localOnly => '仅本地',
      TimelineItemStatus.cloudOnly => '仅云端',
    };
    return Positioned(
      top: AppSpacing.xs,
      right: AppSpacing.xs,
      child: Semantics(
        label: label,
        child: Container(
          width: 18,
          height: 18,
          decoration: BoxDecoration(
            color: background,
            shape: BoxShape.circle,
          ),
          child: Icon(icon, size: 11, color: Colors.white),
        ),
      ),
    );
  }
}
