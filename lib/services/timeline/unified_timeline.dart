import 'package:enpix/core/utils/date_label.dart';
import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/cloud/cloud_media.dart';

/// Where a unified-timeline photo lives.
enum TimelineItemStatus {
  /// Local photo whose backup is recorded by the upload tracker or a link.
  backedUp,

  /// Local photo that has not been backed up yet.
  localOnly,

  /// Photo that only exists in the cloud (its local original is gone).
  cloudOnly,
}

/// Type filter applied to the unified local + cloud timeline.
enum TimelineTypeFilter { all, photos, videos }

/// Keeps cloud media matching [filter] (photos vs videos vs all).
List<CloudMedia> filterCloudMediaForTimeline(
  Iterable<CloudMedia> items,
  TimelineTypeFilter filter,
) {
  return switch (filter) {
    TimelineTypeFilter.all => List<CloudMedia>.of(items),
    TimelineTypeFilter.photos =>
      List<CloudMedia>.of(items.where((item) => !item.isVideo)),
    TimelineTypeFilter.videos =>
      List<CloudMedia>.of(items.where((item) => item.isVideo)),
  };
}

/// Minimal local-library input needed to merge with cloud media.
class TimelineLocalPhoto {
  const TimelineLocalPhoto({
    required this.assetId,
    required this.createdAt,
    this.isVideo = false,
  });

  final String assetId;
  final DateTime createdAt;
  final bool isVideo;
}

/// One row of the merged local + cloud timeline.
class TimelineItem {
  const TimelineItem({
    required this.key,
    required this.createdAt,
    required this.status,
    this.assetId,
    this.cloudMedia,
    this.isVideo = false,
  });

  /// Stable identity: `local:<assetId>` or `cloud:<fileId>`.
  final String key;
  final DateTime createdAt;
  final TimelineItemStatus status;

  /// Local asset ID when the photo exists in the device library.
  final String? assetId;

  /// Cloud object when the photo is backed up or cloud-only.
  final CloudMedia? cloudMedia;
  final bool isVideo;

  bool get isLocal => assetId != null;
  bool get isBackedUp => status == TimelineItemStatus.backedUp;
  bool get isCloudOnly => status == TimelineItemStatus.cloudOnly;
}

/// One day's worth of unified timeline items.
class TimelineDaySection {
  const TimelineDaySection({
    required this.dateKey,
    required this.label,
    required this.items,
  });

  final String dateKey;
  final String label;
  final List<TimelineItem> items;
}

/// Builds assetId → fileId links from cached thumbnail records and upload
/// records. Tracked uploads win when both know a link.
Map<String, String> buildTimelineLinks({
  required List<ThumbnailRecord> records,
  required Map<String, String> trackedFileIdsByAssetId,
}) {
  final links = <String, String>{};
  for (final record in records) {
    final assetId = record.assetId;
    if (assetId == null || assetId.isEmpty) continue;
    links[assetId] = record.fileId;
  }
  for (final entry in trackedFileIdsByAssetId.entries) {
    if (entry.key.isEmpty || entry.value.isEmpty) continue;
    links[entry.key] = entry.value;
  }
  return Map<String, String>.unmodifiable(links);
}

/// Merges device photos and cloud media into one day-grouped timeline.
///
/// A local photo whose file id matches a cloud object is rendered once as
/// [TimelineItemStatus.backedUp]; the matching cloud object is consumed so it
/// does not appear again as cloud-only. [localAssetIds] must contain every
/// asset id in the device library (not just the paged-in [localPhotos]) so a
/// cloud object whose local original exists but is not loaded yet is
/// suppressed instead of being mislabelled as cloud-only. Cloud objects whose
/// linked local asset no longer exists (or has no link) are kept as
/// [TimelineItemStatus.cloudOnly].
List<TimelineDaySection> buildUnifiedTimeline({
  required List<TimelineLocalPhoto> localPhotos,
  required Set<String> localAssetIds,
  required Set<String> uploadedAssetIds,
  required List<CloudMedia> cloudMedia,
  Map<String, String> linkedFileIdByAssetId = const {},
  DateTime? now,
}) {
  final cloudByFileId = <String, CloudMedia>{};
  for (final media in cloudMedia) {
    cloudByFileId.putIfAbsent(media.fileId, () => media);
  }
  final assetIdsByFileId = <String, Set<String>>{};
  for (final entry in linkedFileIdByAssetId.entries) {
    if (entry.value.isEmpty) continue;
    assetIdsByFileId.putIfAbsent(entry.value, () => <String>{}).add(entry.key);
  }

  final consumedFileIds = <String>{};
  final items = <TimelineItem>[];

  for (final photo in localPhotos) {
    final linkedFileId = linkedFileIdByAssetId[photo.assetId];
    final cloud = linkedFileId == null ? null : cloudByFileId[linkedFileId];
    if (linkedFileId != null && cloud != null) {
      consumedFileIds.add(linkedFileId);
    }
    final isUploaded =
        uploadedAssetIds.contains(photo.assetId) || linkedFileId != null;
    items.add(
      TimelineItem(
        key: 'local:${photo.assetId}',
        createdAt: photo.createdAt,
        status: isUploaded
            ? TimelineItemStatus.backedUp
            : TimelineItemStatus.localOnly,
        assetId: photo.assetId,
        cloudMedia: cloud,
        isVideo: photo.isVideo,
      ),
    );
  }

  for (final entry in cloudByFileId.entries) {
    if (consumedFileIds.contains(entry.key)) continue;
    final linkedAssetIds = assetIdsByFileId[entry.key];
    if (linkedAssetIds != null && linkedAssetIds.any(localAssetIds.contains)) {
      // The local original exists but its page is not loaded yet; it will
      // appear as a local item when paginated in.
      continue;
    }
    final media = entry.value;
    items.add(
      TimelineItem(
        key: 'cloud:${media.fileId}',
        createdAt: media.createdAt,
        status: TimelineItemStatus.cloudOnly,
        cloudMedia: media,
        isVideo: media.isVideo,
      ),
    );
  }

  items.sort((a, b) {
    final byTime = b.createdAt.compareTo(a.createdAt);
    if (byTime != 0) return byTime;
    return a.key.compareTo(b.key);
  });

  final labelsNow = now ?? DateTime.now();
  final groups = <String, List<TimelineItem>>{};
  for (final item in items) {
    groups.putIfAbsent(formatDateKey(item.createdAt), () => []).add(item);
  }
  final keys = groups.keys.toList()..sort((a, b) => b.compareTo(a));
  return List<TimelineDaySection>.unmodifiable([
    for (final key in keys)
      TimelineDaySection(
        dateKey: key,
        label: formatDayLabel(DateTime.parse(key), now: labelsNow),
        items: List<TimelineItem>.unmodifiable(groups[key]!),
      ),
  ]);
}
