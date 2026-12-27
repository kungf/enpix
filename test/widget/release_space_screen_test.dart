import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/settings/release_space_screen.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/release/space_release_service.dart';
import 'package:enpix/services/upload/upload_tracker.dart';

class _MockTracker extends Mock implements UploadTracker {}

class _FakeLibrary implements SpaceReleaseLibrary {
  _FakeLibrary(this.assets);

  List<SpaceReleaseAsset> assets;
  final List<List<String>> deleteRequests = [];

  @override
  Future<List<SpaceReleaseAsset>> listLocalAssets({
    Set<String>? onlyIds,
  }) async {
    if (onlyIds == null) return assets;
    return assets.where((asset) => onlyIds.contains(asset.id)).toList();
  }

  @override
  Future<bool> hasLocalAsset(String assetId) async =>
      assets.any((asset) => asset.id == assetId);

  @override
  Future<List<String>> deleteAssets(List<String> assetIds) async {
    deleteRequests.add(List<String>.of(assetIds));
    final deleted =
        assetIds.where((id) => assets.any((asset) => asset.id == id)).toList();
    assets = assets.where((a) => !deleted.contains(a.id)).toList();
    return deleted;
  }
}

void main() {
  late _MockTracker tracker;
  late _FakeLibrary library;
  late SpaceReleaseService service;

  setUp(() {
    tracker = _MockTracker();
    library = _FakeLibrary([
      SpaceReleaseAsset(
        id: 'old',
        createdAt: DateTime(2026, 1, 1),
        sizeBytes: 1024,
      ),
      SpaceReleaseAsset(
        id: 'new',
        createdAt: DateTime(2026, 3, 1),
        sizeBytes: 3072,
      ),
      SpaceReleaseAsset(
        id: 'unverified',
        createdAt: DateTime(2026, 2, 1),
        sizeBytes: 2048,
      ),
    ]);
    service = SpaceReleaseService(tracker: tracker, library: library);
    when(() => tracker.verifiedAssetIds)
        .thenAnswer((_) async => {'old', 'new'});
  });

  Future<void> pumpScreen(WidgetTester tester, {Widget? home}) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          spaceReleaseServiceProvider.overrideWithValue(service),
          spaceReleaseThumbnailProvider.overrideWithValue((_) async => null),
        ],
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: home ?? const ReleaseSpaceScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('lists only verified backups with total releasable size', (
    tester,
  ) async {
    await pumpScreen(tester);

    expect(find.textContaining('可释放 4.0 KB'), findsOneWidget);
    expect(find.textContaining('共 2 张'), findsOneWidget);
    expect(find.byKey(const Key('release_candidate_old')), findsOneWidget);
    expect(find.byKey(const Key('release_candidate_new')), findsOneWidget);
    expect(find.byKey(const Key('release_candidate_unverified')), findsNothing);
    expect(find.textContaining('4.0 KB'), findsWidgets);
  });

  testWidgets('requires confirmation and deletes only selected candidates', (
    tester,
  ) async {
    await pumpScreen(tester);

    // Deselect the 3.0 KB item, leaving the 1.0 KB one selected.
    await tester.tap(find.byKey(const Key('release_candidate_new')));
    await tester.pump();
    expect(find.text('释放所选（1.0 KB）'), findsOneWidget);

    await tester.tap(find.byKey(const Key('release_space_delete_button')));
    await tester.pumpAndSettle();
    expect(find.text('释放本地空间？'), findsOneWidget);
    expect(find.textContaining('选中的 1 张本地原图'), findsOneWidget);
    expect(find.textContaining('预计释放 1.0 KB'), findsOneWidget);
    expect(find.textContaining('云端备份和缩略图缓存会保留'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(library.deleteRequests, isEmpty);

    await tester.tap(find.byKey(const Key('release_space_delete_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认释放'));
    await tester.pumpAndSettle();

    expect(library.deleteRequests, [
      ['old'],
    ]);
    expect(find.textContaining('已释放 1.0 KB（1 张）'), findsOneWidget);
    expect(find.byKey(const Key('release_candidate_old')), findsNothing);
    expect(find.byKey(const Key('release_candidate_new')), findsOneWidget);
  });

  testWidgets('shows empty state when no verified backups exist', (
    tester,
  ) async {
    when(() => tracker.verifiedAssetIds).thenAnswer((_) async => const {});

    await pumpScreen(tester);

    expect(find.text('没有可释放的照片'), findsOneWidget);
    expect(find.byKey(const Key('release_space_delete_button')), findsNothing);
  });

  testWidgets('reports skipped items using actually deleted bytes', (
    tester,
  ) async {
    await pumpScreen(tester);
    // 'old' disappears between scan and confirm; 'new' remains deletable.
    library.assets = library.assets.where((a) => a.id != 'old').toList();
    await tester.tap(find.byKey(const Key('release_space_delete_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认释放'));
    await tester.pumpAndSettle();

    expect(find.textContaining('已释放 3.0 KB（1 张），1 张未释放'), findsOneWidget);
    expect(library.deleteRequests, [
      ['new'],
    ]);
  });

  testWidgets('settings section opens the preview screen', (tester) async {
    await pumpScreen(tester, home: const Scaffold(body: ReleaseSpaceSection()));

    expect(find.text('释放空间'), findsOneWidget);
    await tester.tap(find.byKey(const Key('open_release_space')));
    await tester.pumpAndSettle();

    expect(find.text('释放本地空间？'), findsNothing);
    expect(
      find.byKey(const Key('release_space_delete_button')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('release_candidate_old')), findsOneWidget);
  });
}
