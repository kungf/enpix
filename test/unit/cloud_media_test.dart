import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/storage/s3_service.dart';

void main() {
  group('CloudMediaKey.parse', () {
    test('parses a standard thumbnail key', () {
      final key = CloudMediaKey.parse(
        'enpix/wyang-iphone8/thumbs/20260307/abc_thumb.enc',
      );

      expect(key, isNotNull);
      expect(key!.fileId, 'abc');
      expect(key.deviceId, 'wyang-iphone8');
      expect(key.createdAt, DateTime(2026, 3, 7));
    });

    test('parses a key that carries an extra prefix segment', () {
      final key = CloudMediaKey.parse(
        'enpix/team-a/wyang-iphone8/thumbs/20260307/abc_thumb.enc',
      );

      expect(key, isNotNull);
      expect(key!.deviceId, 'wyang-iphone8');
    });

    test('rejects a key without the thumbnail suffix', () {
      expect(
        CloudMediaKey.parse('enpix/dev/thumbs/20260307/abc.enc'),
        isNull,
      );
    });

    test('rejects a key that has no thumbs segment', () {
      expect(
        CloudMediaKey.parse('enpix/dev/files/20260307/abc_thumb.enc'),
        isNull,
      );
    });

    test('rejects an impossible calendar date', () {
      expect(
        CloudMediaKey.parse('enpix/dev/thumbs/20260231/abc_thumb.enc'),
        isNull,
      );
    });

    test('rejects an empty file id', () {
      expect(
        CloudMediaKey.parse('enpix/dev/thumbs/20260307/_thumb.enc'),
        isNull,
      );
    });

    test('uses the trailing thumbs segment even when the prefix has thumbs',
        () {
      final key = CloudMediaKey.parse(
        'enpix/thumbs/dev/thumbs/20260307/abc_thumb.enc',
      );

      expect(key, isNotNull);
      expect(key!.deviceId, 'dev');
      expect(key.fileId, 'abc');
      expect(
        CloudMedia.originalKeyFor(
          'enpix/thumbs/dev/thumbs/20260307/abc_thumb.enc',
        ),
        'enpix/thumbs/dev/files/20260307/abc.enc',
      );
    });

    test('rejects dot segments, empty segments, and foreign roots', () {
      expect(
        CloudMediaKey.parse('enpix/dev/../thumbs/20260307/abc_thumb.enc'),
        isNull,
      );
      expect(
        CloudMediaKey.parse('enpix//dev/thumbs/20260307/abc_thumb.enc'),
        isNull,
      );
      expect(
        CloudMediaKey.parse('other/dev/thumbs/20260307/abc_thumb.enc'),
        isNull,
      );
      expect(
        CloudMedia.originalKeyFor('enpix/dev/../thumbs/20260307/abc_thumb.enc'),
        isNull,
      );
      expect(
        CloudMedia.previewKeyFor('enpix/dev/../thumbs/20260307/abc_thumb.enc'),
        isNull,
      );
    });
  });

  group('CloudMedia', () {
    test('derives the original key from the thumbnail key', () {
      expect(
        CloudMedia.originalKeyFor('enpix/dev/thumbs/20260307/abc_thumb.enc'),
        'enpix/dev/files/20260307/abc.enc',
      );
    });

    test('derives the original key when the path has a prefix', () {
      expect(
        CloudMedia.originalKeyFor(
          'enpix/team/dev/thumbs/20260307/abc_thumb.enc',
        ),
        'enpix/team/dev/files/20260307/abc.enc',
      );
    });

    test('ignores original objects during listing', () {
      final media = CloudMedia.fromObject(
        const S3Object(
          key: 'enpix/dev/files/20260307/abc.enc',
          size: 10,
          lastModified: '2026-03-07T00:00:00Z',
        ),
      );

      expect(media, isNull);
    });

    test('carries size, device, and date from the listing', () {
      final media = CloudMedia.fromObject(
        const S3Object(
          key: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
          size: 1234,
          lastModified: '2026-03-07T00:00:00Z',
        ),
      );

      expect(media, isNotNull);
      expect(media!.fileId, 'abc');
      expect(media.deviceId, 'dev');
      expect(media.thumbnailSize, 1234);
      expect(media.dateKey, '2026-03-07');
      expect(media.originalKey, 'enpix/dev/files/20260307/abc.enc');
    });

    test('carries upload time from the listing', () {
      final media = CloudMedia.fromObject(
        const S3Object(
          key: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
          size: 1234,
          lastModified: '2026-03-07T12:34:56Z',
        ),
      );

      expect(media!.uploadedAt, DateTime.utc(2026, 3, 7, 12, 34, 56));
    });

    test('leaves upload time null when the listing omits it', () {
      final media = CloudMedia.fromObject(
        const S3Object(
          key: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
          size: 1234,
          lastModified: '',
        ),
      );

      expect(media!.uploadedAt, isNull);
    });

    test('rebuilds a cloud item from a cached record without S3', () {
      final capturedAt = DateTime(2026, 3, 7, 8, 15);
      final uploadedAt = DateTime(2026, 3, 8, 1);
      final record = ThumbnailRecord(
        fileId: 'abc',
        thumbnailKey: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
        createdAtMs: capturedAt.millisecondsSinceEpoch,
        uploadedAtMs: uploadedAt.millisecondsSinceEpoch,
        thumbnailSize: 4,
        cachedAtMs: 0,
        lastAccessedAtMs: 0,
      );

      final media = CloudMedia.fromRecord(record);

      expect(media, isNotNull);
      expect(media!.fileId, 'abc');
      expect(media.thumbnailKey, 'enpix/dev/thumbs/20260307/abc_thumb.enc');
      expect(media.originalKey, 'enpix/dev/files/20260307/abc.enc');
      expect(media.deviceId, 'dev');
      expect(media.createdAt, capturedAt);
      expect(media.uploadedAt, uploadedAt);
      expect(media.thumbnailSize, 4);
    });

    test('rejects cached records without a usable thumbnail key', () {
      const legacy = ThumbnailRecord(
        fileId: 'abc',
        thumbnailSize: 4,
        cachedAtMs: 0,
        lastAccessedAtMs: 0,
      );
      expect(CloudMedia.fromRecord(legacy), isNull);

      const mismatched = ThumbnailRecord(
        fileId: 'other',
        thumbnailKey: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
        thumbnailSize: 4,
        cachedAtMs: 0,
        lastAccessedAtMs: 0,
      );
      expect(CloudMedia.fromRecord(mismatched), isNull);
    });

    test('carries video and mime metadata from a cached record', () {
      const record = ThumbnailRecord(
        fileId: 'vid',
        thumbnailKey: 'enpix/dev/thumbs/20260307/vid_thumb.enc',
        mimeType: 'video/quicktime',
        isVideo: true,
        thumbnailSize: 4,
        cachedAtMs: 0,
        lastAccessedAtMs: 0,
      );

      final media = CloudMedia.fromRecord(record)!;

      expect(media.isVideo, isTrue);
      expect(media.mimeType, 'video/quicktime');
    });

    test('derives the preview key from a thumbnail key', () {
      expect(
        CloudMedia.previewKeyFor(
          'enpix/team/dev/thumbs/20260307/abc_thumb.enc',
        ),
        'enpix/team/dev/previews/20260307/abc_preview.enc',
      );
      expect(
        CloudMedia.previewKeyFor('enpix/dev/files/20260307/abc.enc'),
        isNull,
      );
    });

    test('exposes previewKey for a media item', () {
      final media = CloudMedia.fromObject(
        const S3Object(
          key: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
          size: 1234,
          lastModified: '2026-03-07T00:00:00Z',
        ),
      )!;

      expect(media.previewKey, 'enpix/dev/previews/20260307/abc_preview.enc');
    });
  });

  test('formatDateKey pads month and day', () {
    expect(formatDateKey(DateTime(2026, 1, 5)), '2026-01-05');
  });
}
