import 'package:flutter/material.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/services/upload/auto_backup_scheduler.dart';

/// Shows why automatic backup is paused (waiting for Wi-Fi / charging).
class AutoBackupBanner extends StatelessWidget {
  const AutoBackupBanner({super.key, required this.state});

  final AutoBackupState state;

  @override
  Widget build(BuildContext context) {
    final reason = state.waitingReason;
    if (reason == null) return const SizedBox.shrink();
    final color = context.colors.statusPending;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.sm,
        AppSpacing.lg,
        0,
      ),
      child: Row(
        children: [
          Icon(Icons.cloud_sync_outlined, size: 16, color: color),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              '自动备份已暂停 · $reason',
              style: TextStyle(
                fontSize: 13,
                color: color,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
