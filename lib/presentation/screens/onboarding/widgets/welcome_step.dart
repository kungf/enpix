import 'package:flutter/material.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/presentation/shared/widgets/enpix_list_tile.dart';
import 'package:enpix/presentation/shared/widgets/enpix_section.dart';
import 'package:enpix/presentation/screens/onboarding/widgets/step_scaffold.dart';

/// Step 1 — value proposition.
class WelcomeStep extends StatelessWidget {
  const WelcomeStep({super.key, required this.onNext});

  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return StepScaffold(
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: AppSpacing.lg),
          Center(
            child: Container(
              width: 88,
              height: 88,
              decoration: BoxDecoration(
                color: colors.brandBlue.withAlpha(30),
                borderRadius: BorderRadius.circular(AppRadius.xxl),
              ),
              child: Icon(
                Icons.lock_rounded,
                size: 42,
                color: colors.brandBlue,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.xl),
          Text(
            '只有你能打开的\n家庭云相册',
            style: TextStyle(
              fontSize: 30,
              fontWeight: FontWeight.w700,
              height: 1.25,
              color: colors.labelPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            '端到端加密备份你的照片，手机丢了也能找回。',
            style: TextStyle(
              fontSize: 16,
              height: 1.45,
              color: colors.labelSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.xl),
          const EnpixSection(
            margin: EdgeInsets.zero,
            children: [
              EnpixListTile(
                icon: Icons.lock_rounded,
                title: '端到端加密',
                subtitle: '照片在上传前就已加密，服务端看不到内容',
              ),
              EnpixListTile(
                icon: Icons.cloud_upload_rounded,
                title: '安全备份',
                subtitle: '一键备份全部照片，换机随时恢复',
              ),
              EnpixListTile(
                icon: Icons.photo_library_rounded,
                title: '释放手机空间',
                subtitle: '确认备份完成后，可安全清理本地照片',
              ),
            ],
          ),
        ],
      ),
      footer: Column(
        children: [
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const Key('onboarding_start'),
              onPressed: onNext,
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(50),
              ),
              child: const Text('开始设置'),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            '约 1 分钟即可完成',
            style: TextStyle(fontSize: 12, color: colors.labelSecondary),
          ),
        ],
      ),
    );
  }
}
