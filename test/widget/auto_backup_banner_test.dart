import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/shared/widgets/auto_backup_banner.dart';
import 'package:enpix/services/upload/auto_backup_scheduler.dart';

Future<void> _pumpBanner(
  WidgetTester tester,
  AutoBackupState state,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.lightTheme,
      home: Scaffold(body: AutoBackupBanner(state: state)),
    ),
  );
}

void main() {
  testWidgets('shows waiting-for-Wi-Fi reason', (tester) async {
    await _pumpBanner(
      tester,
      const AutoBackupState(
        status: AutoBackupStatus.waiting,
        waitingForWifi: true,
      ),
    );

    expect(find.text('自动备份已暂停 · 等待 Wi-Fi'), findsOneWidget);
  });

  testWidgets('shows waiting-for-charging reason', (tester) async {
    await _pumpBanner(
      tester,
      const AutoBackupState(
        status: AutoBackupStatus.waiting,
        waitingForCharging: true,
      ),
    );

    expect(find.text('自动备份已暂停 · 等待充电'), findsOneWidget);
  });

  testWidgets('shows combined reason when both conditions are missing', (
    tester,
  ) async {
    await _pumpBanner(
      tester,
      const AutoBackupState(
        status: AutoBackupStatus.waiting,
        waitingForWifi: true,
        waitingForCharging: true,
      ),
    );

    expect(find.text('自动备份已暂停 · 等待 Wi-Fi 和充电'), findsOneWidget);
  });

  testWidgets('renders nothing when not waiting', (tester) async {
    for (final status in [
      AutoBackupStatus.disabled,
      AutoBackupStatus.idle,
      AutoBackupStatus.running,
    ]) {
      await _pumpBanner(tester, AutoBackupState(status: status));
      expect(find.byType(Text), findsNothing, reason: '$status');
    }
  });
}
