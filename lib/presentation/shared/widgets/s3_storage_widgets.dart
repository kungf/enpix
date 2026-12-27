import 'package:flutter/material.dart';

import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/services/storage/s3_connection_diagnostics.dart';
import 'package:enpix/services/storage/s3_provider_presets.dart';
import 'package:enpix/services/storage/s3_storage_change_guard.dart';

/// Dropdown that fills endpoint/region/addressing style from a preset.
class S3ProviderSelector extends StatelessWidget {
  const S3ProviderSelector({
    super.key,
    required this.providers,
    required this.selectedId,
    required this.onSelected,
    this.enabled = true,
  });

  final List<S3ProviderPreset> providers;
  final String? selectedId;
  final ValueChanged<S3ProviderPreset?> onSelected;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final known = providers.any((p) => p.id == selectedId);
    final value = known ? selectedId! : '';
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Semantics(
        label: '存储服务商预设',
        container: true,
        child: InputDecorator(
          decoration: const InputDecoration(labelText: '存储服务商预设'),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: const Key('s3_provider_selector'),
              value: value,
              isExpanded: true,
              items: [
                const DropdownMenuItem(
                  value: '',
                  child: Text('自定义 / 其他 S3 兼容'),
                ),
                for (final preset in providers)
                  DropdownMenuItem(
                    value: preset.id,
                    child: Text(preset.name),
                  ),
              ],
              onChanged: !enabled
                  ? null
                  : (id) {
                      if (id == null) return;
                      onSelected(
                        id.isEmpty
                            ? null
                            : providers.firstWhere((preset) => preset.id == id),
                      );
                    },
            ),
          ),
        ),
      ),
    );
  }
}

/// Provider-specific setup hint shown after a preset is selected.
class S3SetupHint extends StatelessWidget {
  const S3SetupHint({super.key, required this.hint});

  final String hint;

  @override
  Widget build(BuildContext context) {
    if (hint.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Text(
        hint,
        key: const Key('s3_setup_hint'),
        style: TextStyle(
          fontSize: 12,
          color: context.colors.labelSecondary,
        ),
      ),
    );
  }
}

/// Path-style vs virtual-hosted addressing switch.
class S3PathStyleSwitch extends StatelessWidget {
  const S3PathStyleSwitch({
    super.key,
    required this.usePathStyle,
    required this.onChanged,
    this.enabled = true,
  });

  final bool usePathStyle;
  final ValueChanged<bool> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: SwitchListTile.adaptive(
        key: const Key('s3_use_path_style'),
        contentPadding: EdgeInsets.zero,
        title: const Text('Path-style 访问'),
        subtitle: Text(
          usePathStyle
              ? 'endpoint/bucket/key（MinIO 等自托管推荐）'
              : 'bucket.endpoint/key（AWS / OSS / COS / TOS 默认）',
          style: TextStyle(
            fontSize: 12,
            color: context.colors.labelSecondary,
          ),
        ),
        value: usePathStyle,
        onChanged: enabled ? onChanged : null,
      ),
    );
  }
}

/// Per-permission results from [S3ConnectionDiagnostics].
class S3DiagnosticsList extends StatelessWidget {
  const S3DiagnosticsList({super.key, required this.report});

  final S3ConnectionReport report;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Column(
      key: const Key('s3_diagnostics_list'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final check in report.checks)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Semantics(
              label: '${check.label}：${switch (check.state) {
                S3CheckState.passed => '通过',
                S3CheckState.failed => '失败',
                S3CheckState.skipped => '未执行',
              }}${check.detail.isEmpty ? '' : '，${check.detail}'}',
              excludeSemantics: true,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    switch (check.state) {
                      S3CheckState.passed => Icons.check_circle_rounded,
                      S3CheckState.failed => Icons.error_rounded,
                      S3CheckState.skipped =>
                        Icons.remove_circle_outline_rounded,
                    },
                    size: 15,
                    color: switch (check.state) {
                      S3CheckState.passed => colors.brandGreen,
                      S3CheckState.failed => colors.brandRed,
                      S3CheckState.skipped => colors.labelSecondary,
                    },
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Text(
                      check.detail.isEmpty
                          ? check.label
                          : '${check.label}：${check.detail}',
                      style: TextStyle(
                        fontSize: 12,
                        color: check.failed
                            ? colors.brandRed
                            : colors.labelSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// Prompts before saving a different bucket/endpoint, explaining keystore
/// migration consequences.
Future<bool> showStorageTargetChangeDialog(
  BuildContext context,
  S3StorageChangeAssessment assessment,
) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      scrollable: true,
      title: Text(assessment.warningTitle),
      content: Text(assessment.warningMessage),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('仍然切换'),
        ),
      ],
    ),
  );
  return result ?? false;
}
