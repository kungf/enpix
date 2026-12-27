import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/local_gallery/widgets/unified_timeline_slivers.dart';
import 'package:enpix/services/timeline/unified_timeline.dart';

TimelineItem _item(
  String key, {
  String? assetId,
  TimelineItemStatus status = TimelineItemStatus.localOnly,
}) =>
    TimelineItem(
      key: key,
      createdAt: DateTime(2026, 3, 9),
      status: status,
      assetId: assetId,
    );

void main() {
  testWidgets('renders day headers and delegates every tile to the builder',
      (tester) async {
    final sections = [
      TimelineDaySection(
        dateKey: '2026-03-09',
        label: '昨天',
        items: [
          _item('local:a', assetId: 'a'),
          _item(
            'cloud:c',
            status: TimelineItemStatus.cloudOnly,
          ),
        ],
      ),
      TimelineDaySection(
        dateKey: '2026-03-08',
        label: '2026年3月8日',
        items: [_item('local:b', assetId: 'b')],
      ),
    ];
    final seen = <String>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              UnifiedTimelineSlivers(
                sections: sections,
                isSelectionMode: false,
                selectedAssetIds: const {},
                tileBuilder: (context, item, isSelected, isSelectionMode) {
                  seen.add('${item.key}:$isSelected:$isSelectionMode');
                  return Text(item.key);
                },
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('昨天'), findsOneWidget);
    expect(find.text('2026年3月8日'), findsOneWidget);
    expect(find.text('local:a'), findsOneWidget);
    expect(find.text('cloud:c'), findsOneWidget);
    expect(find.text('local:b'), findsOneWidget);
    expect(seen, [
      'local:a:false:false',
      'cloud:c:false:false',
      'local:b:false:false',
    ]);
  });

  testWidgets('passes selection flags only for local asset ids',
      (tester) async {
    final sections = [
      TimelineDaySection(
        dateKey: '2026-03-09',
        label: '昨天',
        items: [
          _item('local:a', assetId: 'a'),
          _item('cloud:c', status: TimelineItemStatus.cloudOnly),
        ],
      ),
    ];
    final selectedFlags = <bool>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              UnifiedTimelineSlivers(
                sections: sections,
                isSelectionMode: true,
                selectedAssetIds: const {'a'},
                tileBuilder: (context, item, isSelected, isSelectionMode) {
                  selectedFlags.add(isSelected);
                  expect(isSelectionMode, isTrue);
                  return Text(item.key);
                },
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(selectedFlags, [true, false]);
  });

  testWidgets('shows the offline banner and retries from it', (tester) async {
    var retries = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              UnifiedTimelineSlivers(
                sections: const [],
                isSelectionMode: false,
                selectedAssetIds: const {},
                isOffline: true,
                onRetryCloud: () => retries++,
                tileBuilder: (context, item, _, __) => const SizedBox(),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('云端离线 · 显示缓存的云端缩略图'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '重试'));
    expect(retries, 1);
  });

  testWidgets('shows cloud listing errors with retry', (tester) async {
    var retries = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              UnifiedTimelineSlivers(
                sections: const [],
                isSelectionMode: false,
                selectedAssetIds: const {},
                errorMessage: 'boom',
                onRetryCloud: () => retries++,
                tileBuilder: (context, item, _, __) => const SizedBox(),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('云端加载失败：boom'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '重试'));
    expect(retries, 1);
  });

  testWidgets('hides the offline banner when online', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              UnifiedTimelineSlivers(
                sections: const [],
                isSelectionMode: false,
                selectedAssetIds: const {},
                tileBuilder: (context, item, _, __) => const SizedBox(),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('云端离线 · 显示缓存的云端缩略图'), findsNothing);
  });
}
