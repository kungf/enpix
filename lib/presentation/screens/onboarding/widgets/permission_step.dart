import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/presentation/shared/widgets/enpix_list_tile.dart';
import 'package:enpix/presentation/shared/widgets/enpix_progress.dart';
import 'package:enpix/presentation/shared/widgets/enpix_section.dart';
import 'package:enpix/presentation/screens/onboarding/widgets/step_scaffold.dart';
import 'package:enpix/services/providers.dart';

/// Step 4 — grant photo access and kick off the first backup.
class PermissionStep extends ConsumerStatefulWidget {
  const PermissionStep({
    super.key,
    required this.onFinish,
    this.onBusyChanged,
  });

  /// Persists onboarding completion. Returns false when saving failed.
  final Future<bool> Function() onFinish;
  final ValueChanged<bool>? onBusyChanged;

  @override
  ConsumerState<PermissionStep> createState() => _PermissionStepState();
}

class _PermissionStepState extends ConsumerState<PermissionStep> {
  static final _log = Logger('OnboardingPermissionStep');
  bool _busy = false;
  bool _denied = false;
  String _error = '';

  void _setBusy(bool busy, {String? error, bool? denied}) {
    if (!mounted) return;
    setState(() {
      _busy = busy;
      if (error != null) _error = error;
      if (denied != null) _denied = denied;
    });
    widget.onBusyChanged?.call(busy);
  }

  Future<void> _startBackup() async {
    _setBusy(true, error: '', denied: false);
    final bool granted;
    try {
      granted = await ref.read(photoPermissionServiceProvider).request();
    } catch (e) {
      _log.warning('Photo permission request failed: $e');
      _setBusy(false, error: '无法请求相册权限: $e');
      return;
    }
    if (!mounted) return;
    if (!granted) {
      _setBusy(
        false,
        error: '未获得相册权限。请在系统设置中允许 Enpix 访问照片，然后返回重试。',
        denied: true,
      );
      return;
    }
    final starter = ref.read(backupStarterProvider);
    _setBusy(false);
    // Persist completion *before* launching backup so a crash during startup
    // cannot leave onboarding finished in memory but not on disk.
    final saved = await widget.onFinish();
    if (!saved || !mounted) return;
    unawaited(starter());
  }

  Future<void> _finishLater() async {
    _setBusy(true, error: '');
    await widget.onFinish();
    if (mounted) _setBusy(false);
  }

  Future<void> _openSettings() async {
    try {
      await ref.read(photoPermissionServiceProvider).openSettings();
    } catch (e) {
      _log.warning('Open system settings failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return StepScaffold(
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const StepHeader(
            title: '备份你的照片',
            subtitle: '允许访问相册后，Enpix 会把你的照片加密备份到云端，并在新设备上恢复。',
          ),
          EnpixSection(
            margin: EdgeInsets.zero,
            children: [
              const EnpixListTile(
                icon: Icons.photo_library_rounded,
                title: '仅用于备份',
                subtitle: '照片只会在你的设备上加密，然后上传到你的存储',
              ),
              EnpixListTile(
                icon: Icons.backup_rounded,
                iconColor: colors.brandGreen,
                title: '自动开始首次备份',
                subtitle: '授权后立即上传，进度可在照片页查看',
              ),
            ],
          ),
        ],
      ),
      footer: Column(
        children: [
          if (_error.isNotEmpty) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                _error,
                style: TextStyle(color: colors.brandRed, fontSize: 13),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
          ],
          if (_denied) ...[
            TextButton(
              key: const Key('onboarding_open_settings'),
              onPressed: _busy ? null : _openSettings,
              child: const Text('去系统设置'),
            ),
            const SizedBox(height: AppSpacing.xs),
          ],
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const Key('onboarding_start_backup'),
              onPressed: _busy ? null : _startBackup,
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(50),
              ),
              child: _busy
                  ? const EnpixCircularProgress(size: 20)
                  : const Text('授权并开始备份'),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          TextButton(
            onPressed: _busy ? null : _finishLater,
            child: const Text('稍后再说'),
          ),
        ],
      ),
    );
  }
}
