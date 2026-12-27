import 'package:flutter/material.dart';

import 'package:enpix/core/theme/context_ext.dart';

/// Confirmation dialog before deleting local originals from the photo library.
Future<bool> showLocalDeleteConfirmDialog(
  BuildContext context, {
  required int count,
  required int unverifiedCount,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('删除本地照片？'),
      content: Text(
        unverifiedCount > 0
            ? '将从设备相册删除选中的 $count 张照片，其中 $unverifiedCount 张尚未通过备份校验，删除后可能无法恢复。'
            : '将从设备相册删除选中的 $count 张照片，云端备份仍会保留。',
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
          child: const Text('删除'),
        ),
      ],
    ),
  );
  return confirmed == true;
}
