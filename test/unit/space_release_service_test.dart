import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/services/release/space_release_service.dart';
import 'package:enpix/services/upload/upload_tracker.dart';

class _MockUploadTracker extends Mock implements UploadTracker {}

class _FakeLibrary implements SpaceReleaseLibrary {
  _FakeLibrary(this.assets);

  List<SpaceReleaseAsset> assets;
  final List<List<String>> deleteRequests = [];
  final Set<String> failToDelete = {};
  final Set<String> actuallyDeleted = {};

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
    final deleted = <String>[];
    for (final id in assetIds) {
      if (failToDelete.contains(id)) continue;
      actuallyDeleted.add(id);
      assets = assets.where((a) => a.id != id).toList();
      deleted.add(id);
    }
    return deleted;
  }
}

SpaceReleaseAsset _asset(String id, DateTime createdAt, int bytes) =>
    SpaceReleaseAsset(id: id, createdAt: createdAt, sizeBytes: bytes);

void main() {
  late _MockUploadTracker tracker;
  late _FakeLibrary library;
  late SpaceReleaseService service;

  setUp(() {
    tracker = _MockUploadTracker();
    library = _FakeLibrary([
      _asset('verified-old', DateTime(2026, 1, 1), 100),
      _asset('verified-new', DateTime(2026, 3, 1), 300),
      _asset('unverified', DateTime(2026, 2, 1), 200),
      _asset('remote-only', DateTime(2026, 2, 2), 400),
    ]);
    service = SpaceReleaseService(tracker: tracker, library: library);
  });

  void stubVerified(Set<String> ids) {
    when(() => tracker.verifiedAssetIds).thenAnswer((_) async => ids);
  }

  group('scan', () {
    test('returns only verified local assets, newest first, with sizes',
        () async {
      stubVerified({'verified-old', 'verified-new', 'gone-local'});

      final plan = await service.scan();

      expect(
        plan.candidates.map((c) => c.id),
        ['verified-new', 'verified-old'],
      );
      expect(plan.count, 2);
      expect(plan.totalBytes, 400);
      expect(plan.isNotEmpty, isTrue);
    });

    test('returns empty plan without scanning local library', () async {
      stubVerified(const {});

      final plan = await service.scan();

      expect(plan.isEmpty, isTrue);
      expect(plan.totalBytes, 0);
    });
  });

  group('delete', () {
    test('deletes only verified requested ids and reports skipped', () async {
      stubVerified({'verified-old', 'verified-new'});

      final result = await service.delete({
        'verified-old',
        'unverified',
        'missing-local',
      });

      expect(library.deleteRequests, [
        ['verified-old'],
      ]);
      expect(result.deleted, 1);
      expect(result.deletedIds, ['verified-old']);
      expect(result.failedIds, isEmpty);
      expect(result.skippedIds, ['missing-local', 'unverified']);
    });

    test('skips verified records whose asset is no longer local', () async {
      stubVerified({'verified-old', 'remote-only'});
      library.assets =
          library.assets.where((asset) => asset.id != 'remote-only').toList();

      final result = await service.delete({'remote-only'});

      expect(library.deleteRequests, isEmpty);
      expect(result.deleted, 0);
      expect(result.skippedIds, ['remote-only']);
    });

    test('never calls the library for unverified-only selection', () async {
      stubVerified({'verified-old'});

      final result = await service.delete({'unverified', 'remote-only'});

      expect(library.deleteRequests, isEmpty);
      expect(result.deleted, 0);
      expect(result.skippedIds, ['remote-only', 'unverified']);
    });

    test('reports failed ids while keeping successful deletes', () async {
      stubVerified({'verified-old', 'verified-new'});
      library.failToDelete.add('verified-new');

      final result = await service.delete({
        'verified-old',
        'verified-new',
      });

      expect(result.deleted, 1);
      expect(result.failedIds, ['verified-new']);
      expect(result.hasFailures, isTrue);
    });

    test('leaves upload tracker untouched after release', () async {
      stubVerified({'verified-old'});

      await service.delete({'verified-old'});

      verifyNever(() => tracker.remove(any()));
      verifyNever(() => tracker.removeByFileIds(any()));
      verifyNever(() => tracker.save());
    });

    test('empty selection is a no-op', () async {
      final result = await service.delete(const {});

      expect(result.deleted, 0);
      expect(result.skippedIds, isEmpty);
      verifyNever(() => tracker.verifiedAssetIds);
      expect(library.deleteRequests, isEmpty);
    });
  });

  test('deleteLocalAssets deletes explicit ids without verification', () async {
    final deleted = await service.deleteLocalAssets({'unverified'});

    expect(deleted, ['unverified']);
    expect(library.deleteRequests, [
      ['unverified'],
    ]);
    verifyNever(() => tracker.verifiedAssetIds);
  });
}
