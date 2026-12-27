import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/local_gallery/widgets/local_delete_confirm.dart';
import 'package:enpix/presentation/shared/widgets/selection_action_bar.dart';

/// Verifies the Phase 2.2 deliverable: the selection action bar shows the
/// selected count and fires onUpload / onCancel. The bar was extracted to a
/// public widget so this can be tested without pulling in photo_manager
/// (the gallery screen owns the AssetEntity list and wires onUpload to
/// BackupManager.start).
void main() {
  testWidgets('shows the selected count and fires onUpload / onCancel',
      (tester) async {
    var uploadCalls = 0;
    var cancelCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: SelectionActionBar(
            count: 3,
            onUpload: () async => uploadCalls++,
            onCancel: () => cancelCalls++,
          ),
        ),
      ),
    );

    expect(find.text('上传所选 (3)'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);

    await tester.tap(find.text('上传所选 (3)'));
    await tester.pump();
    expect(uploadCalls, 1);

    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(cancelCalls, 1);
    expect(find.byKey(const Key('selection_delete_local')), findsNothing);
  });

  testWidgets('shows delete-local action when provided', (tester) async {
    var deleteCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: SelectionActionBar(
            count: 2,
            onUpload: () async {},
            onCancel: () {},
            onDelete: () => deleteCalls++,
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(const Key('selection_delete_local')));
    await tester.pump();

    expect(deleteCalls, 1);
  });

  testWidgets('disables all actions while a delete is in progress', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: SelectionActionBar(
            count: 2,
            onUpload: () async {},
            onCancel: () {},
            onDelete: () {},
            isWorking: true,
          ),
        ),
      ),
    );

    final deleteButton = tester.widget<IconButton>(
      find.byKey(const Key('selection_delete_local')),
    );
    expect(deleteButton.onPressed, isNull);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '上传所选 (2)'))
          .onPressed,
      isNull,
    );
  });

  testWidgets('local delete confirmation warns about unverified backups', (
    tester,
  ) async {
    var result = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showLocalDeleteConfirmDialog(
                  context,
                  count: 3,
                  unverifiedCount: 1,
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.text('删除本地照片？'), findsOneWidget);
    expect(
      find.textContaining('其中 1 张尚未通过备份校验，删除后可能无法恢复'),
      findsOneWidget,
    );

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(result, isFalse);

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(result, isTrue);
  });

  testWidgets('local delete confirmation without warnings mentions cloud', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showLocalDeleteConfirmDialog(
                context,
                count: 2,
                unverifiedCount: 0,
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.textContaining('云端备份仍会保留'), findsOneWidget);
  });
}
