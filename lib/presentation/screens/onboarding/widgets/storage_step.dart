import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/presentation/shared/widgets/enpix_progress.dart';
import 'package:enpix/presentation/screens/onboarding/widgets/step_scaffold.dart';
import 'package:enpix/services/providers.dart';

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
  bool _skIsPlaceholder = false;
  bool _hasStoredSecret = false;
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
    final s3Creds = await cred.loadS3Credentials();
    if (!mounted) return;
    setState(() {
      if (ep != null) _epCtrl.text = ep;
      if (bk != null) _bkCtrl.text = bk;
      if (rg != null) _rgCtrl.text = rg;
      if (s3Creds != null) {
        // Never expose the stored Secret Key in a revealable field.
        _akCtrl.text = s3Creds.accessKey;
        _skCtrl.text = _skPlaceholder;
        _skIsPlaceholder = true;
        _obscureSk = false;
        _hasStoredSecret = true;
      }
    });
  }

  /// Validate the endpoint URL: must be HTTPS, except localhost HTTP for
  /// local MinIO testing.
  String? _validateEndpoint(String endpoint) {
    final uri = Uri.tryParse(endpoint);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return 'Endpoint 格式不正确';
    }
    final isLocal =
        uri.host == 'localhost' || uri.host == '127.0.0.1' || uri.host == '::1';
    if (uri.scheme != 'https' && !(uri.scheme == 'http' && isLocal)) {
      return 'Endpoint 必须使用 HTTPS（本地 MinIO 可使用 HTTP）';
    }
    return null;
  }

  Future<void> _submit() async {
    final ep = _epCtrl.text.trim();
    final bk = _bkCtrl.text.trim();
    final rg = _rgCtrl.text.trim();
    final ak = _akCtrl.text.trim();
    var sk = _skCtrl.text.trim();
    final hasStoredSk =
        _hasStoredSecret && _skIsPlaceholder && sk == _skPlaceholder;
    if (ep.isEmpty ||
        bk.isEmpty ||
        ak.isEmpty ||
        (sk.isEmpty && !hasStoredSk)) {
      setState(() => _error = '请填写 Endpoint、Bucket、Access Key 和 Secret Key');
      return;
    }
    final endpointError = _validateEndpoint(ep);
    if (endpointError != null) {
      setState(() => _error = endpointError);
      return;
    }
    setState(() {
      _testing = true;
      _error = '';
    });
    widget.onBusyChanged?.call(true);
    final s3 = ref.read(s3ServiceProvider);
    var configured = false;
    try {
      if (hasStoredSk) {
        final existing =
            await ref.read(credentialServiceProvider).loadS3Credentials();
        if (existing == null) {
          if (!mounted) return;
          _setTesting(false, error: '请填写 Secret Key');
          return;
        }
        sk = existing.secretKey;
      }
      final region = rg.isNotEmpty ? rg : 'default';
      s3.configure(
        StorageConfig(
          endpointUrl: ep,
          bucketName: bk,
          region: region,
          accessKey: ak,
          secretKey: sk,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      configured = true;
      await s3.testConnection();
      if (!mounted) return;
      final cred = ref.read(credentialServiceProvider);
      await cred.saveS3Endpoint(ep);
      await cred.saveS3Bucket(bk);
      await cred.saveS3Region(region);
      await cred.saveS3Credentials(ak, sk);
      _hasStoredSecret = true;
      if (!mounted) return;
      _setTesting(false);
      widget.onNext();
    } catch (e) {
      if (configured) s3.reset();
      if (!mounted) return;
      _setTesting(false, error: e is StorageException ? e.message : '连接失败: $e');
    }
  }

  void _setTesting(bool testing, {String? error}) {
    setState(() {
      _testing = testing;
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
    Widget? suffix,
    FocusNode? focusNode,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: TextField(
        key: key,
        controller: controller,
        focusNode: focusNode,
        obscureText: obscure,
        autocorrect: false,
        enableSuggestions: false,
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
    return StepScaffold(
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const StepHeader(
            title: '连接你的存储',
            subtitle:
                '照片会加密后存到你自己的 S3 兼容存储。支持 AWS S3、Cloudflare R2、Backblaze B2、MinIO 等。',
          ),
          _field(
            key: const Key('onboarding_endpoint'),
            controller: _epCtrl,
            label: 'Endpoint URL',
            hint: 'https://s3.example.com',
          ),
          _field(
            key: const Key('onboarding_bucket'),
            controller: _bkCtrl,
            label: 'Bucket',
            hint: '存储桶名称',
          ),
          _field(
            key: const Key('onboarding_region'),
            controller: _rgCtrl,
            label: 'Region（可选）',
            hint: '默认 default',
          ),
          _field(
            key: const Key('onboarding_access_key'),
            controller: _akCtrl,
            label: 'Access Key',
          ),
          _field(
            key: const Key('onboarding_secret_key'),
            controller: _skCtrl,
            focusNode: _skFocusNode,
            label: 'Secret Key',
            obscure: _obscureSk,
            suffix: IconButton(
              icon: Icon(
                _obscureSk
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
              ),
              onPressed: () => setState(() => _obscureSk = !_obscureSk),
            ),
          ),
          if (_error.isNotEmpty)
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
          child: _testing
              ? const EnpixCircularProgress(size: 20)
              : const Text('测试并继续'),
        ),
      ),
    );
  }
}
