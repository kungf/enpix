import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/services/cloud/cloud_providers.dart';
import 'package:enpix/services/crypto/keystore_sync.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/services/thumbnail/thumbnail_loader.dart';
import 'package:enpix/presentation/shared/widgets/enpix_progress.dart';
import 'package:enpix/presentation/shared/widgets/enpix_section.dart';
import 'package:enpix/presentation/shared/widgets/enpix_list_tile.dart';
import 'package:enpix/presentation/screens/settings/dialogs/setup_password_dialog.dart';
import 'package:enpix/presentation/screens/settings/dialogs/unlock_and_reset_dialogs.dart';

/// Encryption and unlock settings.
///
/// Model:
/// - **Device key** (default): everyday biometric unlock. The Master Key is
///   wrapped by a device KEK stored in Keychain.
/// - **Encryption password**: wraps the Master Key with an Argon2id KEK and
///   syncs the keystore to S3 so the user can recover on a new device.
///
/// Password tile states:
/// - **未设置** + session active: a device-key session exists → offer 设置 to
///   add a password (re-wraps the existing Master Key; never regenerates).
/// - **未设置** + no session: no unlock material yet → offer 设置 / 从云端恢复.
/// - **已设置 · 未解锁**: password exists, session inactive → offer 解锁.
/// - **已解锁**: session active with password → offer 修改.
class SecuritySection extends ConsumerStatefulWidget {
  const SecuritySection({super.key});

  @override
  ConsumerState<SecuritySection> createState() => _SecuritySectionState();
}

class _SecuritySectionState extends ConsumerState<SecuritySection> {
  static final _log = Logger('SecuritySection');
  bool _loaded = false;
  bool _hasPassphrase = false;
  bool _hasDeviceKey = false;
  bool _deviceUnlockEnabled = false;
  Future<bool?> _syncQueue = Future.value(true);

  @override
  void initState() {
    super.initState();
    _refreshSecurityState();
  }

  Future<void> _refreshSecurityState() async {
    final cred = ref.read(credentialServiceProvider);
    try {
      final hasPassphrase = await cred.hasPassphrase();
      final hasDeviceKey = await cred.hasDeviceKey();
      final deviceUnlockEnabled =
          hasDeviceKey && await cred.isDeviceUnlockEnabled();
      if (!mounted) return;
      setState(() {
        _hasPassphrase = hasPassphrase;
        _hasDeviceKey = hasDeviceKey;
        _deviceUnlockEnabled = deviceUnlockEnabled;
        _loaded = true;
      });
    } on Exception catch (e) {
      _log.warning('Security state refresh failed: $e');
      if (!mounted) return;
      setState(() => _loaded = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(sessionTickProvider);
    ref.listen<int>(
      sessionTickProvider,
      (_, __) => _refreshSecurityState(),
    );
    final cred = ref.watch(credentialServiceProvider);
    final isActive = cred.isSessionActive;

    return EnpixSection(
      header: '数据加密',
      children: [
        EnpixListTile(
          icon: Icons.lock_rounded,
          iconColor:
              isActive ? context.colors.brandGreen : context.colors.brandGray,
          title: '加密密码',
          subtitle: _loaded ? _passwordSubtitle(isActive) : '加载中...',
          trailing: _loaded
              ? _passwordAction(isActive)
              : const EnpixCircularProgress(size: 18),
        ),
        if (_loaded && (_hasPassphrase || _hasDeviceKey))
          EnpixListTile(
            icon: Icons.fingerprint_rounded,
            iconColor: context.colors.brandPurple,
            title: '刷脸解锁',
            subtitle: _deviceUnlockEnabled
                ? '已开启 · 打开 App 刷脸即可解锁照片'
                : '已关闭 · 重启后需输入加密密码解锁',
            trailing: Switch(
              value: _deviceUnlockEnabled,
              onChanged: _setDeviceUnlock,
            ),
          ),
        if (_loaded && !_hasPassphrase && _hasDeviceKey && !isActive)
          EnpixListTile(
            icon: Icons.cloud_download_rounded,
            iconColor: context.colors.brandBlue,
            title: '从云端恢复',
            subtitle: '刷脸解锁不可用时，用加密密码恢复加密空间',
            trailing: TextButton(
              onPressed: _restoreFromCloud,
              child: const Text(
                '恢复',
                style: TextStyle(fontSize: 15),
              ),
            ),
          ),
        if (_loaded && (_hasPassphrase || _hasDeviceKey) && !isActive)
          EnpixListTile(
            icon: Icons.delete_forever_rounded,
            iconColor: context.colors.brandRed,
            title: '重置加密数据',
            subtitle: '删除所有密钥和密码。云端已加密照片将无法解密。',
            trailing: TextButton(
              onPressed: _resetAll,
              child: Text(
                '重置',
                style: TextStyle(fontSize: 15, color: context.colors.brandRed),
              ),
            ),
          ),
      ],
    );
  }

  String _passwordSubtitle(bool isActive) {
    if (isActive) return _hasPassphrase ? '已解锁' : '未设置';
    if (_hasPassphrase) return '已设置 · 未解锁';
    return '未设置';
  }

  Widget _passwordAction(bool isActive) {
    if (isActive && _hasPassphrase) {
      return TextButton(
        onPressed: _changePassphrase,
        child: const Text('修改', style: TextStyle(fontSize: 15)),
      );
    }
    if (isActive) {
      // Device-key session without a password — setting one re-wraps the
      // existing Master Key so the user can recover on a new device.
      return FilledButton.tonal(
        onPressed: _setupPassphrase,
        child: const Text('设置'),
      );
    }
    if (_hasPassphrase) {
      if (_hasDeviceKey && _deviceUnlockEnabled) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextButton(
              onPressed: _unlockWithBiometrics,
              child: const Text('刷脸解锁', style: TextStyle(fontSize: 15)),
            ),
            TextButton(
              onPressed: _unlock,
              child: const Text('解锁', style: TextStyle(fontSize: 15)),
            ),
          ],
        );
      }
      return TextButton(
        onPressed: _unlock,
        child: const Text('解锁', style: TextStyle(fontSize: 15)),
      );
    }
    if (_hasDeviceKey) {
      return TextButton(
        onPressed: _unlockWithBiometrics,
        child: const Text('刷脸解锁', style: TextStyle(fontSize: 15)),
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextButton(
          onPressed: _restoreFromCloud,
          child: const Text(
            '从云端恢复',
            style: TextStyle(fontSize: 15),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton.tonal(
          onPressed: _setupPassphrase,
          child: const Text('设置'),
        ),
      ],
    );
  }

  void _showSnack(String message, {required bool isError}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor:
            isError ? context.colors.brandRed : context.colors.brandGreen,
      ),
    );
  }

  /// Toggle biometric (device-key) unlock. Enabling confirms the security
  /// trade-off first; disabling is immediate but requires a password
  /// fallback so the user can never lock themselves out.
  Future<void> _setDeviceUnlock(bool value) async {
    final cred = ref.read(credentialServiceProvider);
    if (value && !cred.isSessionActive) {
      _showSnack('请先解锁后再开启刷脸解锁', isError: true);
      return;
    }
    if (value && !await _confirmEnableDeviceUnlock()) return;

    try {
      if (value) {
        await cred.enableDeviceUnlock();
      } else {
        await cred.disableDeviceUnlock();
      }
    } on StateError catch (e) {
      _showSnack(e.message, isError: true);
      return;
    } on Exception catch (e) {
      _showSnack('操作失败: $e', isError: true);
      return;
    }
    await _refreshSecurityState();
    if (mounted) ref.read(sessionTickProvider.notifier).state++;
  }

  Future<bool> _confirmEnableDeviceUnlock() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('开启刷脸解锁？'),
        content: const Text(
          '开启后，打开 App 时刷脸即可解锁加密会话，无需输入密码。\n\n'
          '能解锁你手机的人也将能够查看你的云端照片。'
          '建议确保设备已录入面容 ID 或指纹。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('开启'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _setupPassphrase() async {
    final cred = ref.read(credentialServiceProvider);
    final pw = await showSetupPasswordDialog(context);
    if (pw == null || pw.isEmpty) return;
    if (await cred.hasPassphrase()) {
      await _refreshSecurityState();
      _showSnack('加密密码已存在，请使用「修改」', isError: true);
      return;
    }
    final isActiveSession = cred.sessionMasterKey != null;
    // Keep the try-catch tight around the crypto operation so that UI
    // updates are not reported as "setup failed" errors.
    try {
      if (!isActiveSession && !(await cred.hasVaultMaterial())) {
        final hasRemote = await hasRemoteKeystore(
          s3: ref.read(s3ServiceProvider),
          configService: ref.read(s3ConfigServiceProvider),
        );
        if (!mounted) return;
        if (hasRemote) {
          _showSnack('云端已有加密备份，请使用「从云端恢复」', isError: true);
          return;
        }
      }
      if (isActiveSession) {
        // A device-key session already holds the Master Key — re-wrap it
        // with the password instead of generating a new one.
        await cred.resetPassphrase(pw);
      } else {
        await cred.setupPassphrase(pw);
        await cred.enableDeviceUnlockIfAvailable();
      }
    } catch (e) {
      _showSnack('设置失败: $e', isError: true);
      return;
    }
    if (!mounted) return;
    ref.read(sessionTickProvider.notifier).state++;
    await _refreshSecurityState();
    final synced = await _syncKeystore();
    if (!mounted) return;
    if (synced == true) {
      _showSnack('加密密码已设置', isError: false);
    } else if (synced == null) {
      _showSnack('加密密码已设置，但尚未配置 S3 存储，无法云端恢复', isError: true);
    } else {
      _showSnack('加密密码已设置，但云端恢复密钥同步失败，请稍后重试', isError: true);
    }
  }

  /// Unlock an existing password — entry point for "已设置 · 未解锁".
  Future<void> _unlock() async {
    final cred = ref.read(credentialServiceProvider);
    final pw = await showUnlockDialog(context);
    if (pw == null || pw.isEmpty) return;
    try {
      await cred.unlockWithPassphrase(pw);
      await cred.enableDeviceUnlockIfNeverConfigured();
      if (!mounted) return;
      ref.read(sessionTickProvider.notifier).state++;
      // Ensure keystore is synced to S3 (migration + keep current).
      final synced = await _syncKeystore();
      if (synced == false) {
        _showSnack('已解锁，但云端恢复密钥同步失败，请检查存储设置', isError: true);
      }
    } on WrongPassphraseException {
      _showSnack('密码错误', isError: true);
    } on Exception catch (e) {
      _showSnack('解锁失败: $e', isError: true);
    }
    if (mounted) await _refreshSecurityState();
  }

  /// Unlock a device-key session with biometrics from the settings screen.
  Future<void> _unlockWithBiometrics() async {
    final cred = ref.read(credentialServiceProvider);
    final bool unlocked;
    try {
      unlocked = await cred.autoUnlock();
    } on Exception catch (e) {
      _showSnack('刷脸解锁失败: $e', isError: true);
      return;
    }
    if (!mounted) return;
    if (!unlocked) {
      _showSnack('刷脸解锁未完成', isError: true);
      return;
    }
    ref.read(sessionTickProvider.notifier).state++;
    await _refreshSecurityState();
  }

  Future<void> _changePassphrase() async {
    final cred = ref.read(credentialServiceProvider);
    final oldPw = await showUnlockDialog(context);
    if (oldPw == null || oldPw.isEmpty) return;

    if (!mounted) return;
    final newPw = await showSetupPasswordDialog(context);
    if (newPw == null || newPw.isEmpty) return;

    // Changing the password briefly ends the in-memory session; stop any
    // running backup first so it cannot wrap DEKs while keys are cleared.
    await ref.read(backupManagerProvider.notifier).stopAndWait();
    try {
      // changePassphrase verifies the old password internally and keeps the
      // session active with the new KEK.
      await cred.changePassphrase(oldPw, newPw);
    } on WrongPassphraseException {
      _showSnack('原密码错误', isError: true);
      return;
    } catch (e) {
      _showSnack('修改失败: $e', isError: true);
      return;
    }
    if (!mounted) return;
    ref.read(sessionTickProvider.notifier).state++;
    // Re-sync keystore with the new KEK before reporting success.
    final synced = await _syncKeystore();
    if (!mounted) return;
    if (synced == true) {
      _showSnack('密码已更新', isError: false);
    } else if (synced == null) {
      _showSnack('密码已更新，但尚未配置 S3 存储，无法云端恢复', isError: true);
    } else {
      _showSnack('密码已更新，但云端恢复密钥同步失败，请检查存储后重新修改密码重试', isError: true);
    }
  }

  Future<void> _resetAll() async {
    final cred = ref.read(credentialServiceProvider);
    final confirmed = await showResetDialog(context);
    if (confirmed != true) return;

    try {
      // Purge plaintext caches and the upload manifest before destroying the
      // keys — otherwise the next vault skips photos recorded as uploaded.
      await ref.read(backupManagerProvider.notifier).stopAndWait();
      await ref.read(thumbnailStoreProvider).clear();
      clearCloudSession(ref);
      await ref.read(uploadTrackerProvider).clear();
    } on Exception catch (e) {
      _log.warning('Local cache clear failed: $e');
      _showSnack('清理本地缓存失败，请重试: $e', isError: true);
      return;
    }
    try {
      await cred.resetAll();
      ref.read(s3ServiceProvider).reset();
      if (!mounted) return;
      ref
          .read(cloudGalleryControllerProvider.notifier)
          .clearSessionData(message: '加密数据已重置');
      ref.read(settingsVisibleTickProvider.notifier).state++;
      ref.read(sessionTickProvider.notifier).state++;
      await _refreshSecurityState();
      _showSnack('加密数据已重置', isError: false);
    } catch (e) {
      _showSnack('重置失败: $e', isError: true);
    }
  }

  /// Upload keystore to S3 so the user can recover with their password on a
  /// new device. Serialized so overlapping syncs cannot overwrite a newer
  /// keystore with stale key material. Returns true on success, false on
  /// failure, or null when S3 is not configured.
  Future<bool?> _syncKeystore() {
    final next = _syncQueue.then((_) => _doSyncKeystore());
    _syncQueue = next.catchError((_) => false);
    return next;
  }

  Future<bool?> _doSyncKeystore() async {
    final cred = ref.read(credentialServiceProvider);
    final s3 = ref.read(s3ServiceProvider);
    try {
      final result =
          await ref.read(s3ConfigServiceProvider).ensureConfigured(force: true);
      if (result != S3ConfigResult.configured) {
        _log.warning('Keystore sync skipped: S3 not configured ($result)');
        return null;
      }
      await syncKeystoreToS3(cred: cred, s3: s3);
      _log.info('Keystore synced to S3');
      return true;
    } on StateError catch (e) {
      _log.warning('Keystore sync failed: ${e.message}');
      return false;
    } on Exception catch (e) {
      _log.warning('Keystore sync failed: $e');
      return false;
    }
  }

  /// Restore the Master Key from the keystore on S3 using the password.
  /// This is the entry point for existing users setting up a new device.
  Future<void> _restoreFromCloud() async {
    final cred = ref.read(credentialServiceProvider);
    final s3 = ref.read(s3ServiceProvider);
    final store = ref.read(thumbnailStoreProvider);
    final tracker = ref.read(uploadTrackerProvider);
    final loader = ref.read(cloudThumbnailLoaderProvider);
    final cloudController = ref.read(cloudGalleryControllerProvider.notifier);

    final s3Result =
        await ref.read(s3ConfigServiceProvider).ensureConfigured(force: true);
    if (!mounted) return;
    if (s3Result != S3ConfigResult.configured) {
      final message = switch (s3Result) {
        S3ConfigResult.missingCredentials =>
          '请先填写 S3 Access Key 和 Secret Key 并保存',
        S3ConfigResult.missingEndpoint => '请先配置 S3 Endpoint 和 Bucket',
        S3ConfigResult.configured => '',
      };
      _showSnack(message, isError: true);
      return;
    }

    final pw = await showUnlockDialog(
      context,
      title: '输入密码以从云端恢复',
    );
    if (pw == null || pw.isEmpty) return;

    try {
      final payload = await s3.getObject(keystorePath);
      await cred.restoreFromKeystore(pw, payload);
      // Readable caches belong to the previous vault/session; drop them so
      // the restored key never serves stale thumbnails or upload records.
      try {
        await store.clear();
      } on Exception catch (e) {
        _log.warning('Thumbnail cache clear after restore failed: $e');
      }
      loader.clear();
      cloudController.clearSessionData();
      try {
        await tracker.clear();
      } on Exception catch (e) {
        _log.warning('Upload tracker clear after restore failed: $e');
      }
      await cred.enableDeviceUnlockIfAvailable();
      if (!mounted) return;
      ref.read(timelineRefreshTickProvider.notifier).state++;
      ref.read(sessionTickProvider.notifier).state++;
      _showSnack('已从云端恢复', isError: false);
    } on WrongPassphraseException {
      _showSnack('密码错误', isError: true);
    } on Exception catch (e) {
      _showSnack('恢复失败: $e', isError: true);
    }
    if (mounted) await _refreshSecurityState();
  }
}
