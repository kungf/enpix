import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/presentation/shared/widgets/enpix_progress.dart';
import 'package:enpix/presentation/shared/widgets/s3_storage_widgets.dart';
import 'package:enpix/presentation/screens/onboarding/widgets/step_scaffold.dart';
import 'package:enpix/services/crypto/keystore_sync.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/storage/s3_connection_diagnostics.dart';
import 'package:enpix/services/storage/s3_provider_presets.dart';
import 'package:enpix/services/storage/s3_storage_change_guard.dart';

/// Step 2 — connect an S3-compatible storage bucket.
class StorageStep extends ConsumerStatefulWidget {
  const StorageStep({super.key, required this.onNext, this.onBusyChanged});

  final VoidCallback onNext;
  final ValueChanged<bool>? onBusyChanged;

  @override
  ConsumerState<StorageStep> createState() => _StorageStepState();
}

class _StorageStepState extends ConsumerState<StorageStep> {
  final _epCtrl = TextEditingController();
  final _bkCtrl = TextEditingController();
  final _rgCtrl = TextEditingController();
  final _akCtrl = TextEditingController();
  final _skCtrl = TextEditingController();
  final _skFocusNode = FocusNode();
  bool _obscureSk = true;
  bool _testing = false;
  bool _confirming = false;
  bool _skIsPlaceholder = false;
  bool _hasStoredSecret = false;
  String? _loadedEndpoint;
  String? _loadedAccessKey;
  bool _usePathStyle = true;
  S3ProviderPreset? _selectedPreset;
  String? _autoEndpoint;
  S3ConnectionReport? _report;
  String _error = '';

  static const _skPlaceholder = '••••••••••••';

  @override
  void initState() {
    super.initState();
    _skFocusNode.addListener(_onSkFocusChange);
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadExisting());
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

  Future<void> _loadExisting() async {
    final cred = ref.read(credentialServiceProvider);
    final ep = await cred.getS3Endpoint();
    final bk = await cred.getS3Bucket();
    final rg = await cred.getS3Region();
    final savedPathStyle = await cred.getS3UsePathStyle();
    final s3Creds = await cred.loadS3Credentials();
    if (!mounted) return;
    setState(() {
      if (ep != null) _epCtrl.text = ep;
      if (bk != null) _bkCtrl.text = bk;
      if (rg != null) _rgCtrl.text = rg;
      _selectedPreset = null;
      _autoEndpoint = null;
      _usePathStyle = savedPathStyle ?? true;
      if (s3Creds != null) {
        // Never expose the stored Secret Key in a revealable field.
        _akCtrl.text = s3Creds.accessKey;
        _skCtrl.text = _skPlaceholder;
        _skIsPlaceholder = true;
        _obscureSk = false;
        _hasStoredSecret = true;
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
    if (_testing) return;
    if (preset == null) {
      setState(() {
        _selectedPreset = null;
        _autoEndpoint = null;
        _report = null;
        _error = '';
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
      _error = '';
    });
  }

  void _onFieldEdited() {
    if (_report == null && _error.isEmpty) return;
    setState(() {
      _report = null;
      _error = '';
    });
  }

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
    final invalidated =
        _invalidateStoredSecret(value.trim(), _akCtrl.text.trim());
    if (invalidated) {
      setState(() {
        _report = null;
        _error = '';
      });
    } else {
      _onFieldEdited();
    }
  }

  void _onAccessKeyChanged(String value) {
    final invalidated =
        _invalidateStoredSecret(_epCtrl.text.trim(), value.trim());
    if (invalidated) {
      setState(() {
        _report = null;
        _error = '';
      });
    } else {
      _onFieldEdited();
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
    final invalidated =
        _invalidateStoredSecret(_epCtrl.text.trim(), _akCtrl.text.trim());
    if (invalidated) {
      setState(() {
        _report = null;
        _error = '';
      });
    } else {
      _onFieldEdited();
    }
  }

  String _effectiveRegion(S3ProviderPreset? preset, String raw) {
    final trimmed = raw.trim();
    if (trimmed.isNotEmpty) return trimmed;
    if (preset != null && preset.hasRegionPlaceholder) return preset.region;
    return 'default';
  }

  Future<void> _submit() async {
    if (_testing) return;
    final ep = _epCtrl.text.trim();
    final bk = _bkCtrl.text.trim();
    final rgRaw = _rgCtrl.text.trim();
    final akInput = _akCtrl.text.trim();
    final skInput = _skCtrl.text.trim();
    final usePathStyle = _usePathStyle;
    final preset = _selectedPreset;
    final hasStoredSk = _hasStoredSecret &&
        _skIsPlaceholder &&
        skInput == _skPlaceholder &&
        _secretMatchesTarget(ep, akInput);
    if (ep.isEmpty ||
        bk.isEmpty ||
        akInput.isEmpty ||
        ((skInput.isEmpty || skInput == _skPlaceholder) && !hasStoredSk)) {
      setState(() {
        _report = null;
        _error = '请填写 Endpoint、Bucket、Access Key 和 Secret Key';
      });
      return;
    }
    final endpointError = validateS3Endpoint(ep);
    if (endpointError != null) {
      setState(() {
        _report = null;
        _error = endpointError;
      });
      return;
    }
    final regionError = validateS3Region(rgRaw);
    if (regionError != null) {
      setState(() {
        _report = null;
        _error = regionError;
      });
      return;
    }
    final bucketError = validateS3BucketForAddressing(
      bucket: bk,
      usePathStyle: usePathStyle,
      endpoint: ep,
    );
    if (bucketError != null) {
      setState(() {
        _report = null;
        _error = bucketError;
      });
      return;
    }
    setState(() {
      _testing = true;
      _error = '';
      _report = null;
    });
    widget.onBusyChanged?.call(true);
    final s3 = ref.read(s3ServiceProvider);
    var configured = false;
    try {
      final ak = akInput;
      var sk = skInput;
      if (hasStoredSk) {
        final existing =
            await ref.read(credentialServiceProvider).loadS3Credentials();
        if (existing == null || existing.accessKey != ak) {
          if (!mounted) return;
          _report = null;
          _setTesting(false, error: '请填写 Secret Key');
          return;
        }
        sk = existing.secretKey;
      }
      final region = _effectiveRegion(preset, rgRaw);
      final nextConfig = StorageConfig(
        endpointUrl: ep,
        bucketName: bk,
        region: region,
        accessKey: ak,
        secretKey: sk,
        usePathStyle: usePathStyle,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      s3.configure(nextConfig);
      configured = true;
      final report = await s3.diagnoseConnection();
      if (!report.allOk) {
        if (configured) s3.reset();
        if (!mounted) return;
        setState(() {
          _testing = false;
          _report = report;
          _error = '';
        });
        widget.onBusyChanged?.call(false);
        return;
      }
      if (!mounted) return;
      final assessment =
          await ref.read(s3StorageChangeGuardProvider).assess(nextConfig);
      if (!mounted) return;
      if (assessment.blocksSave) {
        if (configured) s3.reset();
        if (!mounted) return;
        _report = null;
        _setTesting(false, error: assessment.blockedMessage);
        return;
      }
      if (assessment.targetChanged) {
        setState(() => _confirming = true);
        final confirmed =
            await showStorageTargetChangeDialog(context, assessment);
        if (!confirmed) {
          if (configured) s3.reset();
          if (!mounted) return;
          _report = null;
          _setTesting(false);
          return;
        }
        if (!mounted) return;
      }
      final cred = ref.read(credentialServiceProvider);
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
      if (!assessment.shouldBlockKeystoreOverwrite) {
        if (assessment.canAutoMigrate) {
          try {
            await syncKeystoreToS3(
              cred: cred,
              s3: s3,
              skipIfRemoteExists: true,
            );
          } on KeystoreOverwriteBlockedException {
            await cred.markKeystoreOverwriteBlocked();
          } on StateError {
            // No password-wrapped keystore to migrate yet.
          } on Exception {
            // Pending marker lets the next unlock/startup retry.
          }
        } else if (assessment.shouldSyncMatchedVault) {
          try {
            await syncKeystoreToS3(cred: cred, s3: s3);
          } on StateError {
            // No password-wrapped keystore to sync.
          } on Exception {
            // Pending marker lets the next unlock/startup retry.
          }
        }
      }
      _hasStoredSecret = true;
      _loadedEndpoint = ep;
      _loadedAccessKey = ak;
      if (!mounted) return;
      _report = null;
      _setTesting(false);
      widget.onNext();
    } catch (e) {
      if (configured) s3.reset();
      if (!mounted) return;
      _report = null;
      _setTesting(
        false,
        error: e is StorageException ? e.message : '连接失败: $e',
      );
    }
  }

  void _setTesting(bool testing, {String? error}) {
    setState(() {
      _testing = testing;
      if (!testing) _confirming = false;
      if (error != null) _error = error;
    });
    widget.onBusyChanged?.call(testing);
  }

  Widget _field({
    required Key key,
    required TextEditingController controller,
    required String label,
    String? hint,
    bool obscure = false,
    bool enabled = true,
    Widget? suffix,
    FocusNode? focusNode,
    ValueChanged<String>? onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: TextField(
        key: key,
        controller: controller,
        focusNode: focusNode,
        enabled: enabled,
        obscureText: obscure,
        autocorrect: false,
        enableSuggestions: false,
        onChanged: onChanged,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          suffixIcon: suffix,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final catalogAsync = ref.watch(s3ProviderCatalogProvider);
    final providers =
        catalogAsync.valueOrNull?.providers ?? const <S3ProviderPreset>[];
    final selectedPreset = _selectedPreset;
    final enabled = !_testing;
    return StepScaffold(
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const StepHeader(
            title: '连接你的存储',
            subtitle:
                '照片会加密后存到你自己的 S3 兼容存储。支持 MinIO、AWS S3、阿里云 OSS、腾讯云 COS、火山引擎 TOS。',
          ),
          S3ProviderSelector(
            providers: providers,
            selectedId: selectedPreset?.id,
            onSelected: _applyPreset,
            enabled: enabled,
          ),
          S3SetupHint(hint: selectedPreset?.setupHint ?? ''),
          if (catalogAsync.hasError)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: Text(
                '预设加载失败，可手动填写存储配置',
                style: TextStyle(fontSize: 12, color: colors.brandRed),
              ),
            ),
          _field(
            key: const Key('onboarding_endpoint'),
            controller: _epCtrl,
            label: 'Endpoint URL',
            hint: 'https://s3.example.com',
            enabled: enabled,
            onChanged: _onEndpointChanged,
          ),
          _field(
            key: const Key('onboarding_bucket'),
            controller: _bkCtrl,
            label: 'Bucket',
            hint: '存储桶名称',
            enabled: enabled,
            onChanged: (_) => _onFieldEdited(),
          ),
          _field(
            key: const Key('onboarding_region'),
            controller: _rgCtrl,
            onChanged: _onRegionChanged,
            label: 'Region（可选）',
            hint: '默认 default',
            enabled: enabled,
          ),
          S3PathStyleSwitch(
            usePathStyle: _usePathStyle,
            enabled: enabled,
            onChanged: (value) => setState(() {
              _usePathStyle = value;
              _report = null;
              _error = '';
            }),
          ),
          _field(
            key: const Key('onboarding_access_key'),
            controller: _akCtrl,
            label: 'Access Key',
            enabled: enabled,
            onChanged: _onAccessKeyChanged,
          ),
          _field(
            key: const Key('onboarding_secret_key'),
            controller: _skCtrl,
            focusNode: _skFocusNode,
            label: 'Secret Key',
            obscure: _obscureSk,
            enabled: enabled,
            onChanged: (_) => _onFieldEdited(),
            suffix: IconButton(
              icon: Icon(
                _obscureSk
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
              ),
              onPressed: enabled
                  ? () => setState(() => _obscureSk = !_obscureSk)
                  : null,
            ),
          ),
          Text(
            '其他 S3 兼容服务可选择“自定义”手动填写。配置说明与最小权限策略见 docs/s3-minimal-permissions.md。',
            style: TextStyle(fontSize: 11, color: colors.labelSecondary),
          ),
          if (_report != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.sm),
              child: S3DiagnosticsList(report: _report!),
            ),
          if (_report == null && _error.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Text(
                _error,
                style: TextStyle(color: colors.brandRed, fontSize: 13),
              ),
            ),
        ],
      ),
      footer: SizedBox(
        width: double.infinity,
        child: FilledButton(
          key: const Key('onboarding_storage_submit'),
          onPressed: _testing ? null : _submit,
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(50),
          ),
          child: _testing && !_confirming
              ? const EnpixCircularProgress(size: 20)
              : const Text('测试并继续'),
        ),
      ),
    );
  }
}
