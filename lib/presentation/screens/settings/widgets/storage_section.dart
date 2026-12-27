import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/services/crypto/keystore_sync.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/storage/device_list_provider.dart';
import 'package:enpix/services/storage/remote_usage_provider.dart';
import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/services/storage/s3_connection_diagnostics.dart';
import 'package:enpix/services/storage/s3_provider_presets.dart';
import 'package:enpix/services/storage/s3_storage_change_guard.dart';
import 'package:enpix/presentation/shared/widgets/enpix_section.dart';
import 'package:enpix/presentation/shared/widgets/enpix_progress.dart';
import 'package:enpix/presentation/shared/widgets/s3_storage_widgets.dart';

/// S3 storage configuration — endpoint, bucket, credentials, connection test.
class StorageSection extends ConsumerStatefulWidget {
  const StorageSection({super.key});
  @override
  ConsumerState<StorageSection> createState() => _StorageSectionState();
}

class _StorageSectionState extends ConsumerState<StorageSection> {
  final _epCtrl = TextEditingController();
  final _bkCtrl = TextEditingController();
  final _rgCtrl = TextEditingController();
  final _akCtrl = TextEditingController();
  final _skCtrl = TextEditingController();
  final _skFocusNode = FocusNode();
  bool? _testResult;
  bool _testing = false;
  bool _saving = false;
  bool _obscureSk = true;

  /// Whether the Secret Key field is showing the placeholder (existing SK
  /// from Keychain rather than user-typed text).
  bool _skIsPlaceholder = false;

  /// Whether a Secret Key for the loaded endpoint + Access Key is currently
  /// persisted in Keychain and can be reused while the placeholder is shown.
  bool _hasStoredSecret = false;
  String? _loadedEndpoint;
  String? _loadedAccessKey;
  bool _usePathStyle = true;
  S3ProviderPreset? _selectedPreset;
  String? _autoEndpoint;
  S3ConnectionReport? _report;

  static const _skPlaceholder = '••••••••••••';

  bool get _busy => _testing || _saving;

  @override
  void initState() {
    super.initState();
    _skFocusNode.addListener(_onSkFocusChange);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _epCtrl.dispose();
    _bkCtrl.dispose();
    _rgCtrl.dispose();
    _akCtrl.dispose();
    _skCtrl.dispose();
    _skFocusNode.dispose();
    super.dispose();
  }

  void _onSkFocusChange() {
    if (_skFocusNode.hasFocus && _skIsPlaceholder) {
      _skCtrl.clear();
      setState(() {
        _skIsPlaceholder = false;
        _obscureSk = true;
      });
    } else if (!_skFocusNode.hasFocus &&
        _skCtrl.text.isEmpty &&
        !_skIsPlaceholder &&
        _hasStoredSecret) {
      // User left the field empty — restore placeholder if SK exists.
      _skCtrl.text = _skPlaceholder;
      setState(() {
        _skIsPlaceholder = true;
        _obscureSk = false;
      });
    }
  }

  Future<void> _load() async {
    final cred = ref.read(credentialServiceProvider);
    final ep = await cred.getS3Endpoint();
    final bk = await cred.getS3Bucket();
    final rg = await cred.getS3Region();
    final savedPathStyle = await cred.getS3UsePathStyle();
    final s3Creds = await cred.loadS3Credentials();
    if (!mounted) return;
    setState(() {
      _epCtrl.text = ep ?? '';
      _bkCtrl.text = bk ?? '';
      _rgCtrl.text = rg ?? '';
      _selectedPreset = null;
      _autoEndpoint = null;
      _usePathStyle = savedPathStyle ?? true;
      _testResult = null;
      _report = null;
      if (s3Creds != null) {
        _akCtrl.text = s3Creds.accessKey;
        _skCtrl.text = _skPlaceholder;
        _skIsPlaceholder = true;
        _obscureSk = false;
        _hasStoredSecret = true;
      } else {
        _akCtrl.clear();
        _skCtrl.clear();
        _skIsPlaceholder = false;
        _obscureSk = true;
        _hasStoredSecret = false;
      }
      _loadedEndpoint = ep;
      _loadedAccessKey = s3Creds?.accessKey;
    });
    if (ep == null || ep.isEmpty) return;
    S3ProviderMatch? match;
    try {
      final catalog = await ref.read(s3ProviderCatalogProvider.future);
      match = catalog.matchEndpoint(ep);
    } on Exception {
      match = null;
    }
    if (!mounted || match == null || _selectedPreset != null) return;
    setState(() {
      _selectedPreset = match!.preset;
      if (rg == null || rg.isEmpty) {
        _rgCtrl.text = match.region ?? match.preset.region;
      }
      final resolved = match.preset.resolveEndpoint(region: _rgCtrl.text);
      final normalizedSaved = _epCtrl.text.replaceAll(RegExp(r'/+$'), '');
      if (normalizedSaved == resolved) {
        _epCtrl.text = resolved;
        _autoEndpoint = resolved;
        _loadedEndpoint = resolved;
      } else {
        _autoEndpoint = null;
      }
    });
  }

  void _applyPreset(S3ProviderPreset? preset) {
    if (_busy) return;
    if (preset == null) {
      setState(() {
        _selectedPreset = null;
        _autoEndpoint = null;
        _report = null;
        _testResult = null;
      });
      return;
    }
    final endpoint = preset.resolveEndpoint();
    _invalidateStoredSecret(endpoint, _akCtrl.text.trim());
    setState(() {
      _selectedPreset = preset;
      _epCtrl.text = endpoint;
      _rgCtrl.text = preset.region;
      _usePathStyle = preset.usePathStyle;
      _autoEndpoint = endpoint;
      _report = null;
      _testResult = null;
    });
  }

  void _markEdited() {
    if (_testResult == null && _report == null) return;
    setState(() {
      _testResult = null;
      _report = null;
    });
  }

  /// Drop the stored-secret placeholder when the endpoint or Access Key no
  /// longer matches the target the stored Secret Key belongs to. Returns
  /// whether state changed.
  bool _invalidateStoredSecret(String endpoint, String accessKey) {
    if (!_hasStoredSecret) return false;
    if (endpoint == _loadedEndpoint && accessKey == _loadedAccessKey) {
      return false;
    }
    _hasStoredSecret = false;
    if (_skIsPlaceholder) {
      _skCtrl.clear();
      _skIsPlaceholder = false;
      _obscureSk = true;
    }
    return true;
  }

  bool _secretMatchesTarget(String endpoint, String accessKey) =>
      _hasStoredSecret &&
      _loadedEndpoint == endpoint &&
      _loadedAccessKey != null &&
      accessKey == _loadedAccessKey;

  void _onEndpointChanged(String value) {
    final invalidated = _invalidateStoredSecret(
      value.trim(),
      _akCtrl.text.trim(),
    );
    if (invalidated || _testResult != null || _report != null) {
      setState(() {
        _testResult = null;
        _report = null;
      });
    }
  }

  void _onAccessKeyChanged(String value) {
    final invalidated = _invalidateStoredSecret(
      _epCtrl.text.trim(),
      value.trim(),
    );
    if (invalidated || _testResult != null || _report != null) {
      setState(() {
        _testResult = null;
        _report = null;
      });
    }
  }

  void _onRegionChanged(String value) {
    final preset = _selectedPreset;
    if (preset != null &&
        preset.hasRegionPlaceholder &&
        _epCtrl.text == _autoEndpoint &&
        validateS3Region(value) == null) {
      final endpoint = preset.resolveEndpoint(region: value);
      if (endpoint != _epCtrl.text) {
        _epCtrl.text = endpoint;
        _autoEndpoint = endpoint;
      }
    }
    final invalidated = _invalidateStoredSecret(
      _epCtrl.text.trim(),
      _akCtrl.text.trim(),
    );
    if (invalidated) {
      setState(() {
        _testResult = null;
        _report = null;
      });
    } else {
      _markEdited();
    }
  }

  String _effectiveRegion(S3ProviderPreset? preset, String raw) {
    final trimmed = raw.trim();
    if (trimmed.isNotEmpty) return trimmed;
    if (preset != null && preset.hasRegionPlaceholder) return preset.region;
    return 'default';
  }

  void _showSnack(String message, {required bool error}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor:
            error ? context.colors.brandRed : context.colors.brandGreen,
      ),
    );
  }

  Future<void> _test() async {
    if (_busy) return;
    final ep = _epCtrl.text.trim();
    final bk = _bkCtrl.text.trim();
    final rgRaw = _rgCtrl.text.trim();
    final akInput = _akCtrl.text.trim();
    final skInput = _skCtrl.text.trim();
    final usePathStyle = _usePathStyle;
    final preset = _selectedPreset;
    final needStoredSk = _hasStoredSecret &&
        _skIsPlaceholder &&
        skInput == _skPlaceholder &&
        _secretMatchesTarget(ep, akInput);

    if (ep.isEmpty || bk.isEmpty) {
      _markEdited();
      _showSnack('请填写 Endpoint 和 Bucket', error: true);
      return;
    }
    if (akInput.isEmpty ||
        ((skInput.isEmpty || skInput == _skPlaceholder) && !needStoredSk)) {
      _markEdited();
      _showSnack('请填写 Access Key 和 Secret Key', error: true);
      return;
    }
    final endpointError = validateS3Endpoint(ep);
    if (endpointError != null) {
      _markEdited();
      _showSnack(endpointError, error: true);
      return;
    }
    final regionError = validateS3Region(rgRaw);
    if (regionError != null) {
      _markEdited();
      _showSnack(regionError, error: true);
      return;
    }
    final bucketError = validateS3BucketForAddressing(
      bucket: bk,
      usePathStyle: usePathStyle,
      endpoint: ep,
    );
    if (bucketError != null) {
      _markEdited();
      _showSnack(bucketError, error: true);
      return;
    }
    setState(() {
      _testing = true;
      _testResult = null;
      _report = null;
    });
    try {
      final ak = akInput;
      var sk = skInput;
      if (needStoredSk) {
        final cred = ref.read(credentialServiceProvider);
        final existing = await cred.loadS3Credentials();
        if (existing == null || existing.accessKey != ak) {
          if (!mounted) return;
          setState(() {
            _testResult = false;
            _testing = false;
          });
          _showSnack('请填写 Secret Key', error: true);
          return;
        }
        sk = existing.secretKey;
      }
      final probe = ref.read(s3ClientFactoryProvider)();
      final S3ConnectionReport report;
      try {
        probe.configure(
          StorageConfig(
            endpointUrl: ep,
            bucketName: bk,
            region: _effectiveRegion(preset, rgRaw),
            accessKey: ak,
            secretKey: sk,
            usePathStyle: usePathStyle,
            updatedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        report = await probe.diagnoseConnection();
      } finally {
        probe.close();
      }
      if (!mounted) return;
      setState(() {
        _report = report;
        _testResult = report.allOk;
        _testing = false;
      });
      _showSnack(
        report.allOk ? '连接成功，权限正常' : report.failureSummary,
        error: !report.allOk,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _testResult = false;
        _testing = false;
        _report = null;
      });
      final msg = e is StorageException ? e.message : '连接失败: $e';
      _showSnack(msg, error: true);
    }
  }

  Future<void> _save() async {
    if (_busy) return;
    final cred = ref.read(credentialServiceProvider);
    final ep = _epCtrl.text.trim();
    final bk = _bkCtrl.text.trim();
    final rgRaw = _rgCtrl.text.trim();
    final usePathStyle = _usePathStyle;
    final preset = _selectedPreset;
    final region = _effectiveRegion(preset, rgRaw);
    final akInput = _akCtrl.text.trim();
    final skInput = _skCtrl.text.trim();
    final needStoredSk = _hasStoredSecret &&
        _skIsPlaceholder &&
        skInput == _skPlaceholder &&
        _secretMatchesTarget(ep, akInput);

    if (ep.isEmpty || bk.isEmpty) {
      _markEdited();
      _showSnack('Endpoint URL 和 Bucket 不能为空', error: true);
      return;
    }
    if (akInput.isEmpty ||
        ((skInput.isEmpty || skInput == _skPlaceholder) && !needStoredSk)) {
      _markEdited();
      _showSnack('Access Key 和 Secret Key 不能为空', error: true);
      return;
    }
    final endpointError = validateS3Endpoint(ep);
    if (endpointError != null) {
      _markEdited();
      _showSnack(endpointError, error: true);
      return;
    }
    final regionError = validateS3Region(rgRaw);
    if (regionError != null) {
      _markEdited();
      _showSnack(regionError, error: true);
      return;
    }
    final bucketError = validateS3BucketForAddressing(
      bucket: bk,
      usePathStyle: usePathStyle,
      endpoint: ep,
    );
    if (bucketError != null) {
      _markEdited();
      _showSnack(bucketError, error: true);
      return;
    }

    setState(() => _saving = true);
    try {
      final ak = akInput;
      var sk = skInput;
      // Preserve existing SK only when the placeholder is untouched and the
      // Access Key still matches the one stored with it.
      if (needStoredSk) {
        final existing = await cred.loadS3Credentials();
        if (existing == null || existing.accessKey != ak) {
          if (mounted) _showSnack('请填写 Secret Key', error: true);
          return;
        }
        sk = existing.secretKey;
      }
      if (!mounted) return;
      if (ak.isEmpty || sk.isEmpty || sk == _skPlaceholder) {
        _showSnack('Access Key 和 Secret Key 不能为空', error: true);
        return;
      }
      final nextConfig = StorageConfig(
        endpointUrl: ep,
        bucketName: bk,
        region: region,
        accessKey: ak,
        secretKey: sk,
        usePathStyle: usePathStyle,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      final S3StorageChangeAssessment assessment;
      try {
        assessment =
            await ref.read(s3StorageChangeGuardProvider).assess(nextConfig);
      } on StorageException catch (e) {
        if (mounted) _showSnack(e.message, error: true);
        return;
      } on Exception catch (e) {
        if (mounted) _showSnack('无法校验存储变更: $e', error: true);
        return;
      }
      if (!mounted) return;
      if (assessment.blocksSave) {
        _showSnack(assessment.blockedMessage, error: true);
        return;
      }
      if (assessment.targetChanged) {
        final confirmed =
            await showStorageTargetChangeDialog(context, assessment);
        if (!confirmed || !mounted) return;
        try {
          await ref.read(uploadTrackerProvider).downgradeAllVerified();
        } on Exception {
          if (mounted) _showSnack('无法重置备份校验状态，请稍后重试', error: true);
          return;
        }
        if (!mounted) return;
      }

      // Set the overwrite guard before persisting the new target so a crash
      // can never leave a foreign-keystore target without its guard flag.
      final wasBlocked = await cred.isKeystoreOverwriteBlocked();
      final shouldBlock = assessment.shouldBlockKeystoreOverwrite;
      if (shouldBlock) await cred.markKeystoreOverwriteBlocked();
      try {
        await cred.saveS3Endpoint(ep);
        await cred.saveS3Bucket(bk);
        await cred.saveS3Region(region);
        await cred.saveS3UsePathStyle(usePathStyle);
        await cred.saveS3Credentials(ak, sk);
      } catch (_) {
        if (shouldBlock) {
          if (wasBlocked) {
            await cred.markKeystoreOverwriteBlocked();
          } else {
            await cred.clearKeystoreOverwriteBlocked();
          }
        }
        rethrow;
      }
      if (!shouldBlock) await cred.clearKeystoreOverwriteBlocked();
      _hasStoredSecret = true;
      _loadedEndpoint = ep;
      _loadedAccessKey = ak;
      // Apply the new bucket/credentials to the shared client so subsequent
      // restore/sync calls use them (ensureConfigured is otherwise cached).
      await ref.read(s3ConfigServiceProvider).ensureConfigured(force: true);
      ref.invalidate(s3ConfiguredProvider);
      if (assessment.targetChanged) {
        ref.invalidate(remoteUsageProvider);
        ref.invalidate(deviceListProvider);
        ref.read(timelineRefreshTickProvider.notifier).state++;
      }

      var message = 'S3 凭证已保存';
      var messageIsError = false;
      if (assessment.shouldBlockKeystoreOverwrite) {
        message = 'S3 配置已保存（新存储已有恢复密钥，未自动覆盖）';
      } else if (assessment.canAutoMigrate) {
        try {
          await syncKeystoreToS3(
            cred: cred,
            s3: ref.read(s3ServiceProvider),
            skipIfRemoteExists: true,
          );
          message = 'S3 配置已保存，恢复密钥已迁移到新存储';
        } on KeystoreOverwriteBlockedException {
          await cred.markKeystoreOverwriteBlocked();
          message = 'S3 配置已保存（新存储已有恢复密钥，未自动覆盖）';
        } on StateError {
          message = 'S3 配置已保存（本机没有可迁移的密码恢复密钥）';
        } on Exception {
          message = 'S3 配置已保存，但恢复密钥迁移失败，请稍后重试';
          messageIsError = true;
        }
      } else if (assessment.shouldSyncMatchedVault) {
        try {
          await syncKeystoreToS3(
            cred: cred,
            s3: ref.read(s3ServiceProvider),
          );
          message = 'S3 配置已保存，恢复密钥已同步';
        } on StateError {
          message = 'S3 配置已保存（恢复密钥同步被阻止）';
          messageIsError = true;
        } on Exception {
          message = 'S3 配置已保存，但恢复密钥同步失败，请稍后重试';
          messageIsError = true;
        }
      }
      if (mounted) {
        setState(() {
          _report = null;
          _testResult = null;
        });
        _showSnack(message, error: messageIsError);
      }
    } catch (e) {
      if (mounted) _showSnack('保存失败: $e', error: true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(settingsVisibleTickProvider, (previous, next) {
      if (previous != next) unawaited(_load());
    });
    final catalogAsync = ref.watch(s3ProviderCatalogProvider);
    final providers =
        catalogAsync.valueOrNull?.providers ?? const <S3ProviderPreset>[];
    final selectedPreset = _selectedPreset;
    final busy = _busy;
    return EnpixSection(
      header: 'S3 存储配置',
      children: [
        Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Column(
            children: [
              S3ProviderSelector(
                providers: providers,
                selectedId: selectedPreset?.id,
                onSelected: _applyPreset,
                enabled: !busy,
              ),
              S3SetupHint(hint: selectedPreset?.setupHint ?? ''),
              if (catalogAsync.hasError)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '预设加载失败，可手动填写存储配置',
                      style: TextStyle(
                        fontSize: 12,
                        color: context.colors.brandRed,
                      ),
                    ),
                  ),
                ),
              TextField(
                controller: _epCtrl,
                enabled: !busy,
                onChanged: _onEndpointChanged,
                decoration: const InputDecoration(labelText: 'Endpoint URL'),
              ),
              const SizedBox(height: AppSpacing.md),
              TextField(
                controller: _bkCtrl,
                enabled: !busy,
                onChanged: (_) => _markEdited(),
                decoration: const InputDecoration(labelText: 'Bucket'),
              ),
              const SizedBox(height: AppSpacing.md),
              TextField(
                controller: _rgCtrl,
                enabled: !busy,
                onChanged: _onRegionChanged,
                decoration: const InputDecoration(labelText: 'Region'),
              ),
              S3PathStyleSwitch(
                usePathStyle: _usePathStyle,
                enabled: !busy,
                onChanged: (value) => setState(() {
                  _usePathStyle = value;
                  _report = null;
                  _testResult = null;
                }),
              ),
              TextField(
                controller: _akCtrl,
                enabled: !busy,
                onChanged: _onAccessKeyChanged,
                decoration: const InputDecoration(labelText: 'Access Key'),
              ),
              const SizedBox(height: AppSpacing.md),
              TextField(
                controller: _skCtrl,
                focusNode: _skFocusNode,
                enabled: !busy,
                onChanged: (_) => _markEdited(),
                obscureText: _obscureSk,
                decoration: InputDecoration(
                  labelText: 'Secret Key',
                  suffixIcon: IconButton(
                    icon: Icon(
                      _obscureSk
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                    ),
                    onPressed: busy
                        ? null
                        : () => setState(() => _obscureSk = !_obscureSk),
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.lg),
              Row(
                children: [
                  OutlinedButton.icon(
                    onPressed: busy ? null : _test,
                    icon: _testing
                        ? const EnpixCircularProgress(size: 18)
                        : Icon(
                            _testResult == true
                                ? Icons.check_circle_rounded
                                : _testResult == false
                                    ? Icons.error_rounded
                                    : Icons.wifi_find_rounded,
                            size: 18,
                            color: _testResult == true
                                ? context.colors.brandGreen
                                : _testResult == false
                                    ? context.colors.brandRed
                                    : null,
                          ),
                    label: Text(
                      _testResult == true
                          ? '连接成功'
                          : _testResult == false
                              ? '连接失败'
                              : '测试连接',
                    ),
                  ),
                  const Spacer(),
                  FilledButton.icon(
                    onPressed: busy ? null : _save,
                    icon: const Icon(Icons.save_rounded, size: 18),
                    label: const Text('保存'),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '更换 Bucket / Endpoint 前会校验新存储中的恢复密钥；'
                  '其他 S3 兼容服务可选择“自定义”。最小权限策略见 docs/s3-minimal-permissions.md。',
                  style: TextStyle(
                    fontSize: 11,
                    color: context.colors.labelSecondary,
                  ),
                ),
              ),
              if (_report != null)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.sm),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: S3DiagnosticsList(report: _report!),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
