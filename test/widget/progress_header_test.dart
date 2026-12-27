import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/shared/widgets/backup_progress_widgets.dart';
import 'package:enpix/services/upload/backup_manager.dart';
import 'package:enpix/services/upload/backup_task.dart';

class _MockBackupManager extends Mock implements BackupManager {}

void main() {
  Future<void> pumpHeader(WidgetTester tester, BackupTask task) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(body: ProgressHeader(task: task)),
      ),
    );
  }

  BackupTask taskWith(BackupStatus status) => BackupTask(
        status: status,
        totalCount: 10,
        startedAt: DateTime(2026, 1, 1),
      );

  group('ProgressHeader', () {
    testWidgets('shows uploading state while running', (tester) async {
      await pumpHeader(tester, taskWith(BackupStatus.running));

      expect(find.text('正在备份...'), findsOneWidget);
      expect(find.byIcon(Icons.cloud_upload_rounded), findsOneWidget);
    });

    testWidgets('shows WiFi waiting state when paused for WiFi',
        (tester) async {
      await pumpHeader(tester, taskWith(BackupStatus.waitingForWifi));

      expect(find.text('等待 WiFi...'), findsOneWidget);
      expect(find.byIcon(Icons.wifi_off_rounded), findsOneWidget);
      expect(find.text('正在备份...'), findsNothing);
    });

    testWidgets('shows done state when completed', (tester) async {
      await pumpHeader(tester, taskWith(BackupStatus.completed));

      expect(find.text('备份完成'), findsOneWidget);
      expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
    });
  });

  group('ProgressActions retry failed', () {
    Future<void> pumpActions(
      WidgetTester tester,
      BackupTask task,
      _MockBackupManager manager,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: Scaffold(
            body: ProgressActions(task: task, manager: manager),
          ),
        ),
      );
    }

    testWidgets('shows retry button after failures and calls retryFailed',
        (tester) async {
      final manager = _MockBackupManager();
      when(() => manager.retryFailed()).thenAnswer((_) async {});
      final task = BackupTask(
        status: BackupStatus.completed,
        failedCount: 2,
        startedAt: DateTime(2026, 1, 1),
      );

      await pumpActions(tester, task, manager);
      expect(find.text('重试失败项'), findsOneWidget);

      await tester.tap(find.text('重试失败项'));
      verify(() => manager.retryFailed()).called(1);
    });

    testWidgets('hides retry button while a backup is running', (tester) async {
      final manager = _MockBackupManager();
      final task = BackupTask(
        status: BackupStatus.running,
        failedCount: 2,
        startedAt: DateTime(2026, 1, 1),
      );

      await pumpActions(tester, task, manager);
      expect(find.text('重试失败项'), findsNothing);
    });

    testWidgets('wraps actions without overflow at narrow width and large text',
        (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final manager = _MockBackupManager();
      final task = BackupTask(
        status: BackupStatus.completed,
        failedCount: 2,
        startedAt: DateTime(2026, 1, 1),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(2.0),
            ),
            child: Scaffold(
              body: ProgressActions(task: task, manager: manager),
            ),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      expect(find.text('重试失败项'), findsOneWidget);
      expect(find.text('停止'), findsOneWidget);
    });
  });
}
