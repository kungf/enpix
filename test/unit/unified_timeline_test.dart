import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/timeline/unified_timeline.dart';

CloudMedia _cloud(
  String fileId, {
  required DateTime createdAt,
  String? thumbnailKey,
}) {
  final date = '${createdAt.year}'
      '${createdAt.month.toString().padLeft(2, '0')}'
      '${createdAt.day.toString().padLeft(2, '0')}';
  return CloudMedia(
    fileId: fileId,
    thumbnailKey: thumbnailKey ?? 'enpix/dev/thumbs/$date/${fileId}_thumb.enc',
    originalKey: 'enpix/dev/files/$date/$fileId.enc',
    deviceId: 'dev',
    createdAt: createdAt,
    thumbnailSize: 100,
  );
}

ThumbnailRecord _record({required String fileId, String? assetId}) =>
    ThumbnailRecord(
      fileId: fileId,
      assetId: assetId,
      thumbnailSize: 10,
      cachedAtMs: 0,
      lastAccessedAtMs: 0,
    );

void main() {
  final now = DateTime(2026, 3, 10, 12);

  group('buildUnifiedTimeline', () {
    test('carries cloud-only video flags into timeline items', () {
      final cloud = CloudMedia(
        fileId: 'vid',
        thumbnailKey: 'enpix/dev/thumbs/20260307/vid_thumb.enc',
        originalKey: 'enpix/dev/files/20260307/vid.enc',
        deviceId: 'dev',
        createdAt: DateTime(2026, 3, 7),
        thumbnailSize: 100,
        mimeType: 'video/quicktime',
        isVideo: true,
      );

      final sections = buildUnifiedTimeline(
        localPhotos: const [],
        localAssetIds: const {},
        uploadedAssetIds: const {},
        cloudMedia: [cloud],
        now: now,
      );

      expect(sections.single.items.single.isVideo, isTrue);
      expect(sections.single.items.single.status, TimelineItemStatus.cloudOnly);
    });

    test('merges local and cloud photos into one timeline, newest first', () {
      final sections = buildUnifiedTimeline(
        localPhotos: [
          TimelineLocalPhoto(
            assetId: 'a',
            createdAt: DateTime(2026, 3, 9, 10),
          ),
          TimelineLocalPhoto(
            assetId: 'b',
            createdAt: DateTime(2026, 3, 8, 9),
          ),
        ],
        localAssetIds: const {'a', 'b'},
        uploadedAssetIds: const {'a'},
        cloudMedia: [
          _cloud('c', createdAt: DateTime(2026, 3, 9, 8)),
          _cloud('d', createdAt: DateTime(2026, 3, 7)),
        ],
        now: now,
      );

      expect(
        sections.map((s) => s.dateKey),
        ['2026-03-09', '2026-03-08', '2026-03-07'],
      );
      expect(sections[0].label, '昨天');
      expect(sections[0].items.map((i) => i.key), ['local:a', 'cloud:c']);
      expect(sections[0].items.first.status, TimelineItemStatus.backedUp);
      expect(sections[0].items.last.status, TimelineItemStatus.cloudOnly);
      expect(sections[1].items.single.status, TimelineItemStatus.localOnly);
      expect(sections[1].items.single.isLocal, isTrue);
      expect(sections[2].items.single.status, TimelineItemStatus.cloudOnly);
      expect(sections[2].label, '2026年3月7日');
    });

    test('uses local day labels for today and yesterday', () {
      final sections = buildUnifiedTimeline(
        localPhotos: [
          TimelineLocalPhoto(
            assetId: 'today',
            createdAt: DateTime(2026, 3, 10, 9),
          ),
          TimelineLocalPhoto(
            assetId: 'yesterday',
            createdAt: DateTime(2026, 3, 9, 23),
          ),
        ],
        localAssetIds: const {'today', 'yesterday'},
        uploadedAssetIds: const {},
        cloudMedia: const [],
        now: now,
      );

      expect(sections.map((s) => s.label), ['今天', '昨天']);
    });

    test('dedupes a backed-up local photo with its cloud counterpart', () {
      final cloud = _cloud('hash1', createdAt: DateTime(2026, 3, 9));
      final sections = buildUnifiedTimeline(
        localPhotos: [
          TimelineLocalPhoto(
            assetId: 'a',
            createdAt: DateTime(2026, 3, 9, 10),
          ),
        ],
        localAssetIds: const {'a'},
        uploadedAssetIds: const {'a'},
        cloudMedia: [cloud],
        linkedFileIdByAssetId: const {'a': 'hash1'},
        now: now,
      );

      final items = sections.expand((s) => s.items).toList();
      expect(items, hasLength(1));
      final item = items.single;
      expect(item.key, 'local:a');
      expect(item.assetId, 'a');
      expect(item.status, TimelineItemStatus.backedUp);
      expect(item.cloudMedia, same(cloud));
      expect(item.isCloudOnly, isFalse);
    });

    test('treats a linked asset as backed up even without the upload set', () {
      final sections = buildUnifiedTimeline(
        localPhotos: [
          TimelineLocalPhoto(
            assetId: 'a',
            createdAt: DateTime(2026, 3, 9, 10),
          ),
        ],
        localAssetIds: const {'a'},
        uploadedAssetIds: const {},
        cloudMedia: [_cloud('hash1', createdAt: DateTime(2026, 3, 9))],
        linkedFileIdByAssetId: const {'a': 'hash1'},
        now: now,
      );

      final items = sections.single.items;
      expect(items, hasLength(1));
      expect(items.single.status, TimelineItemStatus.backedUp);
    });

    test('keeps cloud items whose local asset is not present as cloud-only',
        () {
      final cloud = _cloud('hash1', createdAt: DateTime(2026, 3, 9));
      final sections = buildUnifiedTimeline(
        localPhotos: const [],
        localAssetIds: const {},
        uploadedAssetIds: const {},
        cloudMedia: [cloud],
        linkedFileIdByAssetId: const {'gone': 'hash1'},
        now: now,
      );

      final item = sections.single.items.single;
      expect(item.status, TimelineItemStatus.cloudOnly);
      expect(item.assetId, isNull);
      expect(item.cloudMedia, same(cloud));
      expect(item.isCloudOnly, isTrue);
    });

    test('dedupes duplicate cloud objects with the same content file id', () {
      final first = _cloud(
        'hash1',
        createdAt: DateTime(2026, 3, 9),
        thumbnailKey: 'enpix/dev-a/thumbs/20260309/hash1_thumb.enc',
      );
      final second = _cloud(
        'hash1',
        createdAt: DateTime(2026, 3, 9),
        thumbnailKey: 'enpix/dev-b/thumbs/20260309/hash1_thumb.enc',
      );
      final sections = buildUnifiedTimeline(
        localPhotos: const [],
        localAssetIds: const {},
        uploadedAssetIds: const {},
        cloudMedia: [first, second],
        now: now,
      );

      final items = sections.single.items;
      expect(items, hasLength(1));
      expect(items.single.cloudMedia, same(first));
    });

    test('keeps duplicate local photos while consuming their cloud object', () {
      final sections = buildUnifiedTimeline(
        localPhotos: [
          TimelineLocalPhoto(
            assetId: 'a1',
            createdAt: DateTime(2026, 3, 9, 10),
          ),
          TimelineLocalPhoto(
            assetId: 'a2',
            createdAt: DateTime(2026, 3, 9, 11),
          ),
        ],
        localAssetIds: const {'a1', 'a2'},
        uploadedAssetIds: const {'a1', 'a2'},
        cloudMedia: [_cloud('hash1', createdAt: DateTime(2026, 3, 9))],
        linkedFileIdByAssetId: const {'a1': 'hash1', 'a2': 'hash1'},
        now: now,
      );

      final items = sections.single.items;
      expect(items.map((i) => i.key), ['local:a2', 'local:a1']);
      expect(
        items.every((i) => i.status == TimelineItemStatus.backedUp),
        isTrue,
      );
      expect(items.every((i) => i.cloudMedia != null), isTrue);
    });

    test('orders equal timestamps deterministically by key', () {
      final at = DateTime(2026, 3, 9, 10);
      final sections = buildUnifiedTimeline(
        localPhotos: [
          TimelineLocalPhoto(assetId: 'z', createdAt: at),
        ],
        localAssetIds: const {'z'},
        uploadedAssetIds: const {},
        cloudMedia: [_cloud('a', createdAt: at)],
        now: now,
      );

      expect(
        sections.single.items.map((i) => i.key),
        ['cloud:a', 'local:z'],
      );
    });

    test('carries local video flags into timeline items', () {
      final sections = buildUnifiedTimeline(
        localPhotos: [
          TimelineLocalPhoto(
            assetId: 'v',
            createdAt: DateTime(2026, 3, 9),
            isVideo: true,
          ),
        ],
        localAssetIds: const {'v'},
        uploadedAssetIds: const {},
        cloudMedia: const [],
        now: now,
      );

      expect(sections.single.items.single.isVideo, isTrue);
    });

    test('returns no sections for empty input', () {
      expect(
        buildUnifiedTimeline(
          localPhotos: const [],
          localAssetIds: const {},
          uploadedAssetIds: const {},
          cloudMedia: const [],
          now: now,
        ),
        isEmpty,
      );
    });

    test('suppresses cloud items whose local asset exists but is not paged in',
        () {
      final cloud = _cloud('hash1', createdAt: DateTime(2026, 3, 9));
      final sections = buildUnifiedTimeline(
        localPhotos: const [],
        localAssetIds: const {'unloaded'},
        uploadedAssetIds: const {'unloaded'},
        cloudMedia: [cloud],
        linkedFileIdByAssetId: const {'unloaded': 'hash1'},
        now: now,
      );

      expect(sections, isEmpty);
    });

    test('emits cloud-only once the linked local asset is gone', () {
      final cloud = _cloud('hash1', createdAt: DateTime(2026, 3, 9));
      final sections = buildUnifiedTimeline(
        localPhotos: const [],
        localAssetIds: const {'other'},
        uploadedAssetIds: const {'deleted'},
        cloudMedia: [cloud],
        linkedFileIdByAssetId: const {'deleted': 'hash1'},
        now: now,
      );

      final item = sections.single.items.single;
      expect(item.status, TimelineItemStatus.cloudOnly);
      expect(item.assetId, isNull);
    });
  });

  group('buildTimelineLinks', () {
    test('maps asset ids to file ids, preferring tracked upload records', () {
      final links = buildTimelineLinks(
        records: [
          _record(fileId: 'r1', assetId: 'a'),
          _record(fileId: 'r2'),
          _record(fileId: 'r3', assetId: ''),
          _record(fileId: 'r4', assetId: 'b'),
        ],
        trackedFileIdsByAssetId: const {
          'b': 'tracked-b',
          'c': 'tracked-c',
          'd': '',
        },
      );

      expect(links, {
        'a': 'r1',
        'b': 'tracked-b',
        'c': 'tracked-c',
      });
    });
  });

  group('release and trash transitions', () {
    test('released local original remains visible as cloudOnly', () {
      final cloud = _cloud('hash1', createdAt: DateTime(2026, 3, 9));

      final sections = buildUnifiedTimeline(
        localPhotos: const [],
        localAssetIds: const {},
        uploadedAssetIds: const {'asset1'},
        cloudMedia: [cloud],
        linkedFileIdByAssetId: const {'asset1': 'hash1'},
        now: now,
      );

      expect(sections.single.items.single.key, 'cloud:hash1');
      expect(
        sections.single.items.single.status,
        TimelineItemStatus.cloudOnly,
      );
    });

    test('trashed or expired cloud backup shows localOnly once link is gone',
        () {
      final local = TimelineLocalPhoto(
        assetId: 'asset1',
        createdAt: DateTime(2026, 3, 9),
      );
      final afterTrash = buildUnifiedTimeline(
        localPhotos: [local],
        localAssetIds: const {'asset1'},
        uploadedAssetIds: const {},
        cloudMedia: const [],
        linkedFileIdByAssetId: const {},
        now: now,
      );

      expect(
        afterTrash.single.items.single.status,
        TimelineItemStatus.localOnly,
      );
    });
  });

  group('filterCloudMediaForTimeline', () {
    final photo = _cloud('photo', createdAt: DateTime(2026, 3, 9));
    final video = CloudMedia(
      fileId: 'video',
      thumbnailKey: 'enpix/dev/thumbs/20260309/video_thumb.enc',
      originalKey: 'enpix/dev/files/20260309/video.enc',
      deviceId: 'dev',
      createdAt: DateTime(2026, 3, 9),
      thumbnailSize: 100,
      isVideo: true,
      mimeType: 'video/quicktime',
    );

    test('all keeps photos and cloud videos', () {
      expect(
        filterCloudMediaForTimeline([photo, video], TimelineTypeFilter.all)
            .map((m) => m.fileId),
        ['photo', 'video'],
      );
    });

    test('photos excludes cloud-only videos', () {
      expect(
        filterCloudMediaForTimeline([photo, video], TimelineTypeFilter.photos)
            .map((m) => m.fileId),
        ['photo'],
      );
    });

    test('videos includes cloud-only videos instead of dropping cloud', () {
      expect(
        filterCloudMediaForTimeline([photo, video], TimelineTypeFilter.videos)
            .map((m) => m.fileId),
        ['video'],
      );
    });
  });
}
