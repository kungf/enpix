import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/settings/widgets/cache_section.dart';
import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/cache/thumbnail_store.dart';
import 'package:enpix/services/providers.dart';

class _FakeStore implements ThumbnailStore {
  int size;
  int clearCalls = 0;
  bool failClear = false;

  _FakeStore(this.size);

  @override
  Future<Uint8List?> load(String fileId) async => null;

  @override
  Future<void> save(ThumbnailRecord record, Uint8List jpeg) async {}

  @override
  Future<void> delete(String fileId) async {}

  @override
  Future<void> clear() async {
    clearCalls++;
    if (failClear) throw Exception('clear failed');
    size = 0;
  }

  @override
  Future<List<ThumbnailRecord>> records() async => const [];

  @override
  Future<int> sizeInBytes() async => size;

  @override
  Future<void> flush() async {}
}

Future<ProviderContainer> _pumpSection(
  WidgetTester tester,
  _FakeStore store,
) async {
  final container = ProviderContainer(
    overrides: [thumbnailStoreProvider.overrideWithValue(store)],
  );
  addTearDown(container.dispose);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.lightTheme,
        home: const Scaffold(body: CacheSection()),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return container;
}

void main() {
  testWidgets('shows the formatted cache size', (tester) async {
    final store = _FakeStore(5 * 1024 * 1024);
    await _pumpSection(tester, store);

    expect(find.text('云端缩略图缓存'), findsOneWidget);
    expect(find.text('5.0 MB'), findsOneWidget);
  });

  testWidgets('clears the cache after confirmation', (tester) async {
    final store = _FakeStore(1536);
    await _pumpSection(tester, store);

    await tester.tap(find.widgetWithText(TextButton, '清除'));
    await tester.pumpAndSettle();
    expect(find.text('清除缩略图缓存'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, '清除').last);
    await tester.pumpAndSettle();

    expect(store.clearCalls, 1);
    expect(find.text('0 B'), findsOneWidget);
    expect(find.text('缩略图缓存已清除'), findsOneWidget);
  });

  testWidgets('cancelling the dialog keeps the cache', (tester) async {
    final store = _FakeStore(2048);
    await _pumpSection(tester, store);

    await tester.tap(find.widgetWithText(TextButton, '清除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();

    expect(store.clearCalls, 0);
    expect(find.text('2.0 KB'), findsOneWidget);
  });

  testWidgets('disables clearing when the cache is empty', (tester) async {
    final store = _FakeStore(0);
    await _pumpSection(tester, store);

    final button = tester.widget<TextButton>(
      find.widgetWithText(TextButton, '清除'),
    );
    expect(button.onPressed, isNull);
    expect(find.text('0 B'), findsOneWidget);
  });

  testWidgets('refreshes the size when the Settings tab becomes visible',
      (tester) async {
    final store = _FakeStore(0);
    final container = await _pumpSection(tester, store);
    expect(find.text('0 B'), findsOneWidget);

    store.size = 3 * 1024 * 1024;
    container.read(settingsVisibleTickProvider.notifier).state++;
    await tester.pumpAndSettle();

    expect(find.text('3.0 MB'), findsOneWidget);
  });
}
