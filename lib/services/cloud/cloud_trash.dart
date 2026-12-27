import '../storage/s3_service.dart';
import 'cloud_media.dart';

/// How long deleted cloud objects stay recoverable in the recycle bin.
const Duration kTrashRetention = Duration(days: 30);

/// A cloud item currently stored under the Enpix trash namespace.
///
/// [media] keeps the original logical keys (without `.trash`), so restoring
/// simply copies the trashed keys back to those paths.
class TrashedCloudMedia {
  const TrashedCloudMedia({
    required this.media,
    required this.deletedAt,
    this.trashedKeys = const <String>{},
  });

  final CloudMedia media;

  /// Latest server `LastModified` across the item's trashed objects (UTC).
  final DateTime deletedAt;

  /// Trash object keys that belong to this item, as observed when listing.
  final Set<String> trashedKeys;

  String get fileId => media.fileId;
  String get trashThumbnailKey => trashKeyFor(media.thumbnailKey);
  String get trashOriginalKey => trashKeyFor(media.originalKey);
  String? get trashPreviewKey {
    final preview = media.previewKey;
    return preview == null ? null : trashKeyFor(preview);
  }

  DateTime get expiresAt => deletedAt.add(kTrashRetention);

  bool isExpiredAt(DateTime now) => !now.isBefore(expiresAt);

  /// Builds a trashed item from a single listed trash object.
  static TrashedCloudMedia? fromTrashObject(S3Object object) {
    final items = listFromObjects([object]);
    return items.isEmpty ? null : items.single;
  }

  /// Groups valid Enpix trash objects (thumbnail, original, preview) into
  /// logical items. Foreign or malformed keys and unparseable timestamps are
  /// ignored so purge never touches objects Enpix does not own.
  static List<TrashedCloudMedia> listFromObjects(Iterable<S3Object> objects) {
    final groups = <String, _TrashGroup>{};
    for (final object in objects) {
      final info = _parseTrashObject(object);
      if (info == null) continue;
      final group = groups.putIfAbsent(
        info.thumbnailKey,
        () => _TrashGroup(info),
      );
      group.trashedKeys.add(object.key);
      if (info.kind == _TrashKind.thumbnail) {
        group.thumbnailSize = object.size;
      }
      final previous = group.deletedAt;
      if (previous == null || info.lastModified.isAfter(previous)) {
        group.deletedAt = info.lastModified;
      }
    }

    final items = <TrashedCloudMedia>[];
    for (final group in groups.values) {
      final deletedAt = group.deletedAt;
      final originalKey = CloudMedia.originalKeyFor(group.thumbnailKey);
      if (deletedAt == null || originalKey == null) continue;
      items.add(
        TrashedCloudMedia(
          media: CloudMedia(
            fileId: group.key.fileId,
            thumbnailKey: group.thumbnailKey,
            originalKey: originalKey,
            deviceId: group.key.deviceId,
            createdAt: group.key.createdAt,
            thumbnailSize: group.thumbnailSize,
          ),
          deletedAt: deletedAt,
          trashedKeys: Set<String>.unmodifiable(group.trashedKeys),
        ),
      );
    }
    items.sort((a, b) {
      final byTime = b.deletedAt.compareTo(a.deletedAt);
      return byTime != 0 ? byTime : a.fileId.compareTo(b.fileId);
    });
    return List<TrashedCloudMedia>.unmodifiable(items);
  }
}

enum _TrashKind { thumbnail, original, preview }

class _TrashObjectInfo {
  const _TrashObjectInfo({
    required this.kind,
    required this.thumbnailKey,
    required this.key,
    required this.lastModified,
  });

  final _TrashKind kind;
  final String thumbnailKey;
  final CloudMediaKey key;
  final DateTime lastModified;
}

class _TrashGroup {
  _TrashGroup(_TrashObjectInfo info)
      : key = info.key,
        thumbnailKey = info.thumbnailKey;

  final CloudMediaKey key;
  final String thumbnailKey;
  final Set<String> trashedKeys = <String>{};
  int thumbnailSize = 0;
  DateTime? deletedAt;
}

_TrashObjectInfo? _parseTrashObject(S3Object object) {
  final logical = logicalKeyForTrash(object.key);
  if (logical == null) return null;
  final lastModified = DateTime.tryParse(object.lastModified)?.toUtc();
  if (lastModified == null) return null;

  final directThumbnail = CloudMediaKey.parse(logical);
  if (directThumbnail != null) {
    return _TrashObjectInfo(
      kind: _TrashKind.thumbnail,
      thumbnailKey: logical,
      key: directThumbnail,
      lastModified: lastModified,
    );
  }

  final segments = logical.split('/');
  if (segments.length < 4 || segments.first != kEnpixRoot) return null;
  final kindIndex = segments.length - 3;
  final kindSegment = segments[kindIndex];
  final fileName = segments.last;
  final _TrashKind kind;
  final String fileId;
  if (kindSegment == kOriginalsSegment && fileName.endsWith(kEncryptedSuffix)) {
    kind = _TrashKind.original;
    fileId = fileName.substring(
      0,
      fileName.length - kEncryptedSuffix.length,
    );
  } else if (kindSegment == kPreviewsSegment &&
      fileName.endsWith(kPreviewSuffix)) {
    kind = _TrashKind.preview;
    fileId = fileName.substring(0, fileName.length - kPreviewSuffix.length);
  } else {
    return null;
  }
  if (fileId.isEmpty) return null;

  final thumbnailKey = <String>[
    ...segments.sublist(0, kindIndex),
    kThumbnailsSegment,
    segments[kindIndex + 1],
    '$fileId$kThumbnailSuffix',
  ].join('/');
  final parsed = CloudMediaKey.parse(thumbnailKey);
  if (parsed == null) return null;
  final expectedLogical = kind == _TrashKind.original
      ? CloudMedia.originalKeyFor(thumbnailKey)
      : CloudMedia.previewKeyFor(thumbnailKey);
  if (expectedLogical != logical) return null;
  return _TrashObjectInfo(
    kind: kind,
    thumbnailKey: thumbnailKey,
    key: parsed,
    lastModified: lastModified,
  );
}

class CloudRestoreFailure {
  const CloudRestoreFailure({required this.media, required this.error});

  final TrashedCloudMedia media;
  final Object error;
}

class CloudRestoreReport {
  const CloudRestoreReport({
    required this.restored,
    required this.failures,
    this.restoredFileIds = const <String>[],
  });

  final int restored;
  final List<CloudRestoreFailure> failures;

  /// Content file ids that were successfully restored.
  final List<String> restoredFileIds;

  bool get hasFailures => failures.isNotEmpty;
}

class CloudTrashFailure {
  const CloudTrashFailure({required this.key, required this.error});

  final String key;
  final Object error;
}

class CloudPurgeReport {
  const CloudPurgeReport({
    required this.purged,
    required this.fileIds,
    required this.failures,
    this.remainingFileIds = const <String>[],
  });

  final int purged;

  /// Content file ids whose backups were permanently removed and have no
  /// active original remaining.
  final List<String> fileIds;

  /// File ids still in trash without an active original; startup
  /// reconciliation keeps their upload records marked trashed.
  final List<String> remainingFileIds;
  final List<CloudTrashFailure> failures;

  bool get hasFailures => failures.isNotEmpty;
}
