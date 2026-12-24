import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/presentation/shared/widgets/enpix_list_tile.dart';
import 'package:enpix/presentation/shared/widgets/enpix_progress.dart';
import 'package:enpix/presentation/shared/widgets/enpix_section.dart';
import 'package:enpix/presentation/screens/onboarding/widgets/step_scaffold.dart';
import 'package:enpix/presentation/screens/settings/dialogs/setup_password_dialog.dart';
import 'package:enpix/presentation/screens/settings/dialogs/unlock_and_reset_dialogs.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/keystore_sync.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/storage/s3_config_service.dart';

/// Step 3 — set the encryption password and enable biometric unlock.
class PasswordStep extends ConsumerStatefulWidget {
  const PasswordStep({super.key, required this.onNext, this.onBusyChanged});

  final VoidCallback onNext;
  final ValueChanged<bool>? onBusyChanged;

  @override
  ConsumerState<PasswordStep> createState() => _PasswordStepState();
}

class _PasswordStepState extends ConsumerState<PasswordStep> {
  static final _log = Logger('OnboardingPasswordStep');
  bool _busy = false;
  String _error = '';

  void _setBusy(bool busy, {String? error}) {
    if (!mounted) return;
    setState(() {
      _busy = busy;
      if (error != null) _error = error;
    });
    widget.onBusyChanged?.call(busy);
  }

  Future<bool> _syncKeystoreBestEffort(CredentialService cred) async {
    try {
      await syncKeystoreToS3(cred: cred, s3: ref.read(s3ServiceProvider));
      return true;
    } on Exception catch (e) {
      _log.warning('Keystore sync failed: $e');
      return false;
    } on StateError catch (e) {
      _log.warning('Keystore sync failed (not configured): ${e.message}');
      return false;
    }
  }

  Future<void> _setPassword() async {
    final cred = ref.read(credentialServiceProvider);
    final s3 = ref.read(s3ServiceProvider);
    final configService = ref.read(s3ConfigServiceProvider);
    final messenger = ScaffoldMessenger.of(context);
    final pw = await showSetupPasswordDialog(context);
    if (pw == null || pw.isEmpty) return;
    if (!mounted) return;
    _setBusy(true, error: '');
    try {
      // Never overwrite an existing remote vault with a brand-new Master Key.
      if (!await cred.hasVaultMaterial()) {
        final hasRemote = await hasRemoteKeystore(
          s3: s3,
          configService: configService,
        );
        if (hasRemote) {
          _setBusy(false, error: '云端已有加密备份，请使用“从云端恢复”');
          return;
        }
      }
      if (cred.sessionMasterKey != null) {
        // Re-entering the step after setup/restore — re-wrap the same
        // Master Key instead of generating a new one.
        await cred.resetPassphrase(pw);
      } else {
        await cred.setupPassphrase(pw);
      }
      await cred.enableDeviceUnlockIfAvailable();
      final synced = await _syncKeystoreBestEffort(cred);
      if (!mounted) return;
      _setBusy(false);
      if (!synced) {
        messenger.showSnackBar(
          const SnackBar(content: Text('已设置加密密码，但云端恢复密钥同步失败，请稍后重试')),
        );
      }
      widget.onNext();
    } catch (e) {
      _setBusy(false, error: '设置失败: $e');
    }
  }

  Future<void> _restoreFromCloud() async {
    final cred = ref.read(credentialServiceProvider);
    final s3 = ref.read(s3ServiceProvider);
    final messenger = ScaffoldMessenger.of(context);
    final configResult =
        await ref.read(s3ConfigServiceProvider).ensureConfigured(force: true);
    if (!mounted) return;
    if (configResult != S3ConfigResult.configured) {
      setState(() => _error = '请先连接你的存储');
      return;
    }
    final pw = await showUnlockDialog(context, title: '输入加密密码以恢复');
    if (pw == null || pw.isEmpty) return;
    if (!mounted) return;
    _setBusy(true, error: '');
    try {
      final payload = await s3.getObject(keystorePath);
      await cred.restoreFromKeystore(pw, payload);
      await cred.enableDeviceUnlockIfAvailable();
      if (!mounted) return;
      _setBusy(false);
      messenger.showSnackBar(
        const SnackBar(content: Text('已恢复你的加密空间')),
      );
      widget.onNext();
    } on WrongPassphraseException {
      _setBusy(false, error: '密码错误');
    } on Exception catch (e) {
      _setBusy(false, error: '恢复失败: $e');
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
            title: '设置加密密码',
            subtitle: '这个密码用于加密你的照片，也是换机时找回照片的钥匙。请务必记牢。',
          ),
          EnpixSection(
            margin: EdgeInsets.zero,
            children: [
              const EnpixListTile(
                icon: Icons.lock_rounded,
                title: '端到端加密',
                subtitle: '照片在上传前加密，只有你的密码能解开',
              ),
              EnpixListTile(
                icon: Icons.fingerprint_rounded,
                iconColor: colors.brandPurple,
                title: '刷脸解锁',
                subtitle: '日常打开 App 用面容 ID 解锁，无需输入密码',
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.lg),
          Container(
            padding: const EdgeInsets.all(AppSpacing.md),
            decoration: BoxDecoration(
              color: colors.brandOrange.withAlpha(20),
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(color: colors.brandOrange.withAlpha(60)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.info_outline_rounded,
                  size: 20,
                  color: colors.brandOrange,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    '忘记密码且没有旧设备时，照片将无法恢复。'
                    '建议把密码存入密码管理器。',
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.45,
                      color: colors.labelSecondary,
                    ),
                  ),
                ),
              ],
            ),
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
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const Key('onboarding_set_password'),
              onPressed: _busy ? null : _setPassword,
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(50),
              ),
              child: _busy
                  ? const EnpixCircularProgress(size: 20)
                  : const Text('设置加密密码'),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          TextButton(
            key: const Key('onboarding_restore'),
            onPressed: _busy ? null : _restoreFromCloud,
            child: const Text('已有备份？从云端恢复'),
          ),
        ],
      ),
    );
  }
}
