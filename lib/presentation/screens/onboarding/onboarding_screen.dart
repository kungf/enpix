import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/presentation/screens/onboarding/widgets/password_step.dart';
import 'package:enpix/presentation/screens/onboarding/widgets/permission_step.dart';
import 'package:enpix/presentation/screens/onboarding/widgets/storage_step.dart';
import 'package:enpix/presentation/screens/onboarding/widgets/welcome_step.dart';
import 'package:enpix/services/providers.dart';

/// First-run onboarding wizard:
/// 1. Value proposition
/// 2. Connect S3-compatible storage
/// 3. Set the encryption password (biometric unlock enabled by default)
/// 4. Grant photo access and start the first backup
class OnboardingScreen extends ConsumerStatefulWidget {
  const OnboardingScreen({super.key, required this.onFinished});

  /// Called after the completion flag has been persisted.
  final VoidCallback onFinished;

  @override
  ConsumerState<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends ConsumerState<OnboardingScreen> {
  static const int _stepCount = 4;
  final ValueNotifier<bool> _busy = ValueNotifier(false);
  int _step = 0;

  @override
  void dispose() {
    _busy.dispose();
    super.dispose();
  }

  void _goTo(int step) {
    if (step < 0 || step >= _stepCount) return;
    setState(() => _step = step);
  }

  void _setBusy(bool busy) {
    _busy.value = busy;
  }

  Future<bool> _complete() async {
    try {
      await ref.read(onboardingServiceProvider).complete();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('保存设置失败，请重试')),
        );
      }
      return false;
    }
    if (mounted) widget.onFinished();
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || _busy.value) return;
        if (_step > 0) _goTo(_step - 1);
      },
      child: Scaffold(
        backgroundColor: context.colors.backgroundPrimary,
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.sm,
                  vertical: AppSpacing.xs,
                ),
                child: ValueListenableBuilder<bool>(
                  valueListenable: _busy,
                  builder: (context, busy, _) => Row(
                    children: [
                      SizedBox(
                        width: 112,
                        child: _step > 0
                            ? Align(
                                alignment: Alignment.centerLeft,
                                child: TextButton.icon(
                                  key: const Key('onboarding_back'),
                                  onPressed:
                                      busy ? null : () => _goTo(_step - 1),
                                  icon: const Icon(
                                    Icons.chevron_left_rounded,
                                    size: 20,
                                  ),
                                  label: const Text('上一步'),
                                ),
                              )
                            : null,
                      ),
                      Expanded(
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: List.generate(
                            _stepCount,
                            (i) => _StepDot(
                              active: i == _step,
                              done: i < _step,
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 112,
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: TextButton(
                            key: const Key('onboarding_skip'),
                            onPressed: busy ? null : _complete,
                            child: const Text('跳过'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: IndexedStack(
                  index: _step,
                  children: [
                    WelcomeStep(onNext: () => _goTo(1)),
                    StorageStep(
                      onNext: () => _goTo(2),
                      onBusyChanged: _setBusy,
                    ),
                    PasswordStep(
                      onNext: () => _goTo(3),
                      onBusyChanged: _setBusy,
                    ),
                    PermissionStep(
                      onFinish: _complete,
                      onBusyChanged: _setBusy,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StepDot extends StatelessWidget {
  const _StepDot({required this.active, required this.done});

  final bool active;
  final bool done;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return AnimatedContainer(
      duration: AppDuration.fast,
      margin: const EdgeInsets.symmetric(horizontal: 3),
      width: active ? 20 : 7,
      height: 7,
      decoration: BoxDecoration(
        color: active || done ? colors.brandBlue : colors.separatorOpaque,
        borderRadius: BorderRadius.circular(AppRadius.full),
      ),
    );
  }
}
