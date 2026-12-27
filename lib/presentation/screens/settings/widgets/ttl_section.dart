import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/ttl/ttl_config.dart';
import 'package:enpix/presentation/shared/widgets/enpix_section.dart';

/// Advanced automatic-release configuration (time / size based). Disabled
/// by default; enabling requires explicit confirmation because it deletes
/// local originals automatically.
class TtlSection extends ConsumerStatefulWidget {
  const TtlSection({super.key});
  @override
  ConsumerState<TtlSection> createState() => _TtlSectionState();
}

class _TtlSectionState extends ConsumerState<TtlSection> {
  bool _timeEnabled = false;
  double _timeDays = 30;
  bool _sizeEnabled = false;
  double _sizeGb = 100;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    if (!mounted) return;
    final ttl = ref.read(ttlEngineProvider);
    try {
      await ttl.ensureLoaded();
    } on Exception {
      return;
    }
    final cfg = ttl.config;
    if (mounted) {
      setState(() {
        _timeEnabled = cfg.timeEnabled;
        _timeDays = cfg.timeDays.toDouble();
        _sizeEnabled = cfg.sizeEnabled;
        _sizeGb = cfg.sizeGb.toDouble();
      });
    }
  }

  Future<void> _save() async {
    await ref.read(ttlEngineProvider).updateConfig(
          TtlConfig(
            timeEnabled: _timeEnabled,
            timeDays: _timeDays.toInt(),
            sizeEnabled: _sizeEnabled,
            sizeGb: _sizeGb.toInt(),
          ),
        );
  }

  Future<bool> _confirmEnable() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('开启自动释放？'),
        content: const Text(
          '开启后，应用会在启动时自动删除“已校验备份”的本地原图（云端备份保留）。'
          '自动删除不可恢复，建议优先使用“释放空间”手动预览确认。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('开启'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _onTimeChanged(bool value) async {
    if (value && !await _confirmEnable()) return;
    if (!mounted) return;
    final previous = _timeEnabled;
    setState(() => _timeEnabled = value);
    await _saveOrRevert(() => setState(() => _timeEnabled = previous));
  }

  Future<void> _onSizeChanged(bool value) async {
    if (value && !await _confirmEnable()) return;
    if (!mounted) return;
    final previous = _sizeEnabled;
    setState(() => _sizeEnabled = value);
    await _saveOrRevert(() => setState(() => _sizeEnabled = previous));
  }

  Future<void> _saveOrRevert(VoidCallback revert) async {
    try {
      await _save();
    } on Exception {
      if (!mounted) return;
      revert();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('保存失败，请稍后重试')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return EnpixSection(
      header: '自动释放（高级）',
      footer: '默认关闭；开启前会再次确认。仅清理已校验备份的本地原图，云端备份保留。',
      children: [
        SwitchListTile(
          key: const Key('ttl_time_switch'),
          title: const Text('按时间自动释放'),
          subtitle: Text(
            _timeEnabled ? '删除 ${_timeDays.toInt()} 天前且已校验备份的本地原图' : '已禁用',
          ),
          value: _timeEnabled,
          onChanged: _onTimeChanged,
        ),
        if (_timeEnabled) _buildTimeSlider(),
        const Divider(indent: AppSpacing.lg),
        SwitchListTile(
          key: const Key('ttl_size_switch'),
          title: const Text('按空间自动释放'),
          subtitle: Text(
            _sizeEnabled ? '本地空间超过 ${_sizeGb.toInt()} GB 时释放旧原图' : '已禁用',
          ),
          value: _sizeEnabled,
          onChanged: _onSizeChanged,
        ),
        if (_sizeEnabled) _buildSizeSlider(),
      ],
    );
  }

  Widget _buildTimeSlider() => Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          0,
          AppSpacing.lg,
          AppSpacing.md,
        ),
        child: Row(
          children: [
            Text(
              '${_timeDays.toInt()} 天前',
              style: TextStyle(
                fontSize: 13,
                color: context.colors.labelSecondary,
              ),
            ),
            Expanded(
              child: Slider(
                value: _timeDays,
                min: 1,
                max: 365,
                divisions: 50,
                onChanged: (v) => setState(() => _timeDays = v),
                onChangeEnd: (_) => _save(),
              ),
            ),
            SizedBox(
              width: 50,
              child: Text(
                '${_timeDays.toInt()}天',
                style: TextStyle(
                  fontSize: 13,
                  color: context.colors.labelSecondary,
                ),
              ),
            ),
          ],
        ),
      );

  Widget _buildSizeSlider() => Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          0,
          AppSpacing.lg,
          AppSpacing.md,
        ),
        child: Row(
          children: [
            Text(
              '上限: ',
              style: TextStyle(
                fontSize: 13,
                color: context.colors.labelSecondary,
              ),
            ),
            Expanded(
              child: Slider(
                value: _sizeGb,
                min: 5,
                max: 500,
                divisions: 99,
                onChanged: (v) => setState(() => _sizeGb = v),
                onChangeEnd: (_) => _save(),
              ),
            ),
            SizedBox(
              width: 50,
              child: Text(
                '${_sizeGb.toInt()}GB',
                style: TextStyle(
                  fontSize: 13,
                  color: context.colors.labelSecondary,
                ),
              ),
            ),
          ],
        ),
      );
}
