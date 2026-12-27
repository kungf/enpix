import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/settings/widgets/ttl_section.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/ttl/ttl_config.dart';
import 'package:enpix/services/ttl/ttl_engine.dart';

class _MockTtlEngine extends Mock implements TtlEngine {}

void main() {
  late _MockTtlEngine engine;
  late List<TtlConfig> saved;

  setUpAll(() {
    registerFallbackValue(const TtlConfig());
  });

  setUp(() {
    engine = _MockTtlEngine();
    saved = [];
    when(() => engine.config).thenReturn(const TtlConfig());
    when(() => engine.ensureLoaded()).thenAnswer((_) async {});
    when(() => engine.updateConfig(any())).thenAnswer((inv) async {
      saved.add(inv.positionalArguments.first as TtlConfig);
    });
  });

  Future<void> pumpSection(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [ttlEngineProvider.overrideWithValue(engine)],
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: const Scaffold(body: TtlSection()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('is presented as advanced auto-release and defaults to off', (
    tester,
  ) async {
    await pumpSection(tester);

    expect(find.text('自动释放（高级）'), findsOneWidget);
    final time = tester.widget<SwitchListTile>(
      find.byKey(const Key('ttl_time_switch')),
    );
    final size = tester.widget<SwitchListTile>(
      find.byKey(const Key('ttl_size_switch')),
    );
    expect(time.value, isFalse);
    expect(size.value, isFalse);
    expect(saved, isEmpty);
  });

  testWidgets('enabling time auto-release requires confirmation', (
    tester,
  ) async {
    await pumpSection(tester);

    await tester.tap(find.byKey(const Key('ttl_time_switch')));
    await tester.pumpAndSettle();
    expect(find.text('开启自动释放？'), findsOneWidget);
    expect(find.textContaining('自动删除“已校验备份”的本地原图'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    final time = tester.widget<SwitchListTile>(
      find.byKey(const Key('ttl_time_switch')),
    );
    expect(time.value, isFalse);
    expect(saved, isEmpty);

    await tester.tap(find.byKey(const Key('ttl_time_switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开启'));
    await tester.pumpAndSettle();

    expect(saved, hasLength(1));
    expect(saved.single.timeEnabled, isTrue);
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(const Key('ttl_time_switch')))
          .value,
      isTrue,
    );
  });

  testWidgets('enabling size auto-release requires confirmation', (
    tester,
  ) async {
    await pumpSection(tester);

    await tester.tap(find.byKey(const Key('ttl_size_switch')));
    await tester.pumpAndSettle();
    expect(find.text('开启自动释放？'), findsOneWidget);
    await tester.tap(find.text('开启'));
    await tester.pumpAndSettle();

    expect(saved, hasLength(1));
    expect(saved.single.sizeEnabled, isTrue);
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(const Key('ttl_size_switch')))
          .value,
      isTrue,
    );
  });

  testWidgets('reverts the switch when saving config fails', (tester) async {
    when(() => engine.updateConfig(any())).thenThrow(Exception('storage'));
    await pumpSection(tester);

    await tester.tap(find.byKey(const Key('ttl_time_switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开启'));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<SwitchListTile>(find.byKey(const Key('ttl_time_switch')))
          .value,
      isFalse,
    );
    expect(find.text('保存失败，请稍后重试'), findsOneWidget);
  });

  testWidgets('disabling auto-release does not ask for confirmation', (
    tester,
  ) async {
    when(() => engine.config).thenReturn(
      const TtlConfig(timeEnabled: true, timeDays: 30),
    );
    await pumpSection(tester);
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(const Key('ttl_time_switch')))
          .value,
      isTrue,
    );

    await tester.tap(find.byKey(const Key('ttl_time_switch')));
    await tester.pumpAndSettle();

    expect(find.text('开启自动释放？'), findsNothing);
    expect(saved.single.timeEnabled, isFalse);
  });
}
