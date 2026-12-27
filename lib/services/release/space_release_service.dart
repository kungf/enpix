import 'package:photo_manager/photo_manager.dart';

import '../upload/upload_tracker.dart';

/// Thrown when the system photo-library permission is not granted.
class SpaceReleasePermissionException implements Exception {
  const SpaceReleasePermissionException();

  @override
  String toString() => 'photo library permission denied';
}

/// One local asset that can be released from the device.
class SpaceReleaseAsset {
  const SpaceReleaseAsset({
    required this.id,
    required this.createdAt,
    required this.sizeBytes,
  });

  final String id;
  final DateTime createdAt;
  final int sizeBytes;
}

/// A local original whose cloud backup passed upload verification.
class SpaceReleaseCandidate {
  const SpaceReleaseCandidate({
    required this.id,
    required this.createdAt,
    required this.sizeBytes,
  });

  final String id;
  final DateTime createdAt;
  final int sizeBytes;
}

/// List of local originals safe to remove because verified cloud backups
/// exist for every one of them.
class SpaceReleasePlan {
  const SpaceReleasePlan(this.candidates);

  final List<SpaceReleaseCandidate> candidates;

  int get count => candidates.length;
  bool get isEmpty => candidates.isEmpty;
  bool get isNotEmpty => candidates.isNotEmpty;
  int get totalBytes =>
      candidates.fold<int>(0, (sum, candidate) => sum + candidate.sizeBytes);
}

/// Result of releasing selected local originals.
class SpaceReleaseDeleteResult {
  const SpaceReleaseDeleteResult({
    required this.deletedIds,
    required this.failedIds,
    required this.skippedIds,
  });

  final List<String> deletedIds;
  final List<String> failedIds;

  /// Requested ids that were not eligible (unverified, not local, or gone).
  final List<String> skippedIds;

  int get deleted => deletedIds.length;
  bool get hasFailures => failedIds.isNotEmpty;
  bool get hasSkipped => skippedIds.isNotEmpty;
}

/// Platform boundary for local photo-library scanning and deletion.
abstract interface class SpaceReleaseLibrary {
  /// Lists locally available assets, optionally restricted to [onlyIds].
  Future<List<SpaceReleaseAsset>> listLocalAssets({Set<String>? onlyIds});

  /// Whether [assetId] is still present and locally available.
  Future<bool> hasLocalAsset(String assetId);

  Future<List<String>> deleteAssets(List<String> assetIds);
}

/// Production library backed by `photo_manager`.
class PhotoManagerSpaceReleaseLibrary implements SpaceReleaseLibrary {
  const PhotoManagerSpaceReleaseLibrary();

  Future<void> _ensurePermission() async {
    final permission = await PhotoManager.requestPermissionExtend();
    if (!permission.isAuth) {
      throw const SpaceReleasePermissionException();
    }
  }

  @override
  Future<List<SpaceReleaseAsset>> listLocalAssets({
    Set<String>? onlyIds,
  }) async {
    if (onlyIds != null && onlyIds.isEmpty) return const <SpaceReleaseAsset>[];
    await _ensurePermission();
    final albums = await PhotoManager.getAssetPathList(
      type: RequestType.common,
      hasAll: true,
    );
    if (albums.isEmpty) return const <SpaceReleaseAsset>[];

    // albums.first is the "All" album; scanning it once avoids duplicates.
    final album = albums.first;
    final result = <SpaceReleaseAsset>[];
    const pageSize = 200;
    var page = 0;
    while (true) {
      final batch = await album.getAssetListPaged(page: page, size: pageSize);
      if (batch.isEmpty) break;
      for (final asset in batch) {
        if (onlyIds != null && !onlyIds.contains(asset.id)) continue;
        final bool isLocal;
        try {
          isLocal = await asset.isLocallyAvailable();
        } on Exception {
          continue;
        }
        if (!isLocal) continue;
        try {
          final file = await asset.originFile;
          if (file == null) continue;
          final size = await file.length();
          result.add(
            SpaceReleaseAsset(
              id: asset.id,
              createdAt: asset.createDateTime,
              sizeBytes: size,
            ),
          );
        } on Exception {
          // Skip assets whose local file cannot be read.
          continue;
        }
      }
      if (batch.length < pageSize) break;
      page++;
    }
    return result;
  }

  @override
  Future<bool> hasLocalAsset(String assetId) async {
    await _ensurePermission();
    try {
      final asset = await AssetEntity.fromId(assetId);
      if (asset == null) return false;
      return await asset.isLocallyAvailable();
    } on Exception {
      return false;
    }
  }

  @override
  Future<List<String>> deleteAssets(List<String> assetIds) async {
    if (assetIds.isEmpty) return const <String>[];
    final deleted = await PhotoManager.editor.deleteWithIds(assetIds);
    return List<String>.of(deleted);
  }
}

/// Plans and performs manual local-original release ("释放空间").
///
/// Only locally available assets whose upload record is active and passed
/// verification are eligible. Deleting local originals deliberately leaves
/// upload-tracker records and the app thumbnail cache intact so the cloud
/// timeline keeps working.
class SpaceReleaseService {
  SpaceReleaseService({
    required UploadTracker tracker,
    SpaceReleaseLibrary? library,
  })  : _tracker = tracker,
        _library = library ?? const PhotoManagerSpaceReleaseLibrary();

  final UploadTracker _tracker;
  final SpaceReleaseLibrary _library;

  Future<SpaceReleasePlan> scan() async {
    final verifiedIds = await _tracker.verifiedAssetIds;
    if (verifiedIds.isEmpty) return const SpaceReleasePlan([]);
    final assets = await _library.listLocalAssets(onlyIds: verifiedIds);
    final candidates = <SpaceReleaseCandidate>[
      for (final asset in assets)
        if (verifiedIds.contains(asset.id))
          SpaceReleaseCandidate(
            id: asset.id,
            createdAt: asset.createdAt,
            sizeBytes: asset.sizeBytes,
          ),
    ]..sort((a, b) {
        final byDate = b.createdAt.compareTo(a.createdAt);
        return byDate != 0 ? byDate : a.id.compareTo(b.id);
      });
    return SpaceReleasePlan(
      List<SpaceReleaseCandidate>.unmodifiable(candidates),
    );
  }

  /// Deletes only requested ids that are both verified and locally
  /// available. Unverified, remote-only, or stale ids are skipped defensively.
  Future<SpaceReleaseDeleteResult> delete(Set<String> assetIds) async {
    if (assetIds.isEmpty) {
      return const SpaceReleaseDeleteResult(
        deletedIds: [],
        failedIds: [],
        skippedIds: [],
      );
    }
    final verifiedIds = await _tracker.verifiedAssetIds;
    final verifiedRequested = assetIds.where(verifiedIds.contains).toSet();
    final allowed = <String>{};
    for (final id in verifiedRequested.toList()..sort()) {
      if (await _library.hasLocalAsset(id)) allowed.add(id);
    }
    final skipped = assetIds.difference(allowed).toList()..sort();
    if (allowed.isEmpty) {
      return SpaceReleaseDeleteResult(
        deletedIds: const [],
        failedIds: const [],
        skippedIds: List<String>.unmodifiable(skipped),
      );
    }
    final sortedAllowed = allowed.toList()..sort();
    final deletedIds = (await _library.deleteAssets(sortedAllowed))
        .where(allowed.contains)
        .toSet()
        .toList()
      ..sort();
    final failedIds = allowed.difference(deletedIds.toSet()).toList()..sort();
    return SpaceReleaseDeleteResult(
      deletedIds: List<String>.unmodifiable(deletedIds),
      failedIds: List<String>.unmodifiable(failedIds),
      skippedIds: List<String>.unmodifiable(skipped),
    );
  }

  /// Explicit user-confirmed local deletion (e.g. gallery selection). Does
  /// not require a verified backup; confirmation copy warns when missing.
  Future<List<String>> deleteLocalAssets(Set<String> assetIds) async {
    if (assetIds.isEmpty) return const <String>[];
    final ids = assetIds.toList()..sort();
    final deleted = await _library.deleteAssets(ids);
    return List<String>.unmodifiable(deleted);
  }
}
