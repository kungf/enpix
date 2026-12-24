import 'package:flutter/material.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';

/// Shared page layout for onboarding steps: scrollable content + pinned
/// footer action area.
class StepScaffold extends StatelessWidget {
  final Widget content;
  final Widget footer;

  const StepScaffold({super.key, required this.content, required this.footer});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
      child: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: AppSpacing.lg),
                  content,
                  const SizedBox(height: AppSpacing.lg),
                ],
              ),
            ),
          ),
          footer,
          const SizedBox(height: AppSpacing.lg),
        ],
      ),
    );
  }
}

/// Title + subtitle used at the top of each onboarding step.
class StepHeader extends StatelessWidget {
  final String title;
  final String subtitle;

  const StepHeader({super.key, required this.title, required this.subtitle});

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 28,
            fontWeight: FontWeight.w700,
            height: 1.25,
            color: colors.labelPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          subtitle,
          style: TextStyle(
            fontSize: 15,
            height: 1.45,
            color: colors.labelSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.xl),
      ],
    );
  }
}
