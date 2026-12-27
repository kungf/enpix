import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_trash.dart';
import 'package:enpix/services/cloud/cloud_trash_maintenance.dart';
import 'package:enpix/services/cloud/cloud_trash_repository.dart';
import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/services/storage/s3_service.dart';
import 'package:enpix/services/upload/upload_tracker.dart';

StorageException _httpError(int status) => StorageException(
      message: 'http $status',
      cause: DioException(
        requestOptions: RequestOptions(path: '/'),
        response: Response<int>(
          requestOptions: RequestOptions(path: '/'),
          statusCode: status,
        ),
      ),
    );

class _FakeObject {
  const _FakeObject(this.head, this.lastModified);

  final S3ObjectHead head;
  final String lastModified;
}

class _FakeTrashS3 extends S3Service {
  final Map<String, _FakeObject> objects = {};
  final List<String> copyCalls = [];
  final List<String> deleteCalls = [];
  final Map<String, int> copyErrors = {};
  final Map<String, int> deleteErrors = {};
  bool dropMetadataOnCopy = false;
  bool copyLengthMismatch = false;
  DateTime? serverTime;

  @override
  DateTime? get lastServerTime => serverTime;

  void addObject(
    String key,
    String lastModified, {
    int size = 10,
    Map<String, String> metadata = const {},
  }) {
    objects[key] = _FakeObject(
      S3ObjectHead(metadata: metadata, contentLength: size),
      lastModified,
    );
  }

  @override
  Future<List<S3Object>> listObjects(String prefix) async {
    return [
      for (final entry in objects.entries)
        if (entry.key.startsWith(prefix))
          S3Object(
            key: entry.key,
            size: entry.value.head.contentLength ?? 0,
            lastModified: entry.value.lastModified,
          ),
    ];
  }

  @override
  Future<S3ObjectHead> headObjectInfo(String key) async {
    final object = objects[key];
    if (object == null) throw _httpError(404);
    return object.head;
  }

  @override
  Future<void> copyObject(String sourceKey, String destinationKey) async {
    copyCalls.add('$sourceKey -> $destinationKey');
    final errorStatus = copyErrors[sourceKey];
    if (errorStatus != null) throw _httpError(errorStatus);
    final source = objects[sourceKey];
    if (source == null) throw _httpError(404);
    final metadata =
        dropMetadataOnCopy ? const <String, String>{} : source.head.metadata;
    final length = copyLengthMismatch
        ? (source.head.contentLength ?? 0) + 1
        : source.head.contentLength;
    objects[destinationKey] = _FakeObject(
      S3ObjectHead(metadata: metadata, contentLength: length),
      source.lastModified,
    );
  }

  @override
  Future<void> deleteObject(String key) async {
    deleteCalls.add(key);
    final errorStatus = deleteErrors[key];
    if (errorStatus != null) throw _httpError(errorStatus);
    if (!objects.containsKey(key)) throw _httpError(404);
    objects.remove(key);
  }
}

CloudMedia _media(String fileId, {bool video = false}) => CloudMedia(
      fileId: fileId,
      thumbnailKey: 'enpix/dev/thumbs/20260307/${fileId}_thumb.enc',
      originalKey: 'enpix/dev/files/20260307/$fileId.enc',
      deviceId: 'dev',
      createdAt: DateTime(2026, 3, 7),
      thumbnailSize: 10,
      isVideo: video,
      mimeType: video ? 'video/quicktime' : 'image/jpeg',
    );

TrashedCloudMedia _trashed(String fileId, DateTime deletedAt) =>
    TrashedCloudMedia(media: _media(fileId), deletedAt: deletedAt);

class _MockTracker extends Mock implements UploadTracker {}

void main() {
  late _FakeTrashS3 s3;
  late CloudTrashRepository repo;

  setUp(() {
    s3 = _FakeTrashS3();
    repo = CloudTrashRepository(
      s3: s3,
      sleep: (_) async {},
    );
  });

  group('moveObject', () {
    test('copies, verifies, then deletes the source object', () async {
      s3.addObject(
        'enpix/a.enc',
        '2026-03-01T00:00:00Z',
        size: 12,
        metadata: const {'x-amz-meta-hash': 'abc'},
      );

      final moved = await repo.moveObject('enpix/a.enc', 'enpix/.trash/a.enc');

      expect(moved, isTrue);
      expect(s3.copyCalls, ['enpix/a.enc -> enpix/.trash/a.enc']);
      expect(s3.deleteCalls, ['enpix/a.enc']);
      expect(s3.objects.keys, ['enpix/.trash/a.enc']);
      expect(
        s3.objects['enpix/.trash/a.enc']!.head.metadata,
        {'x-amz-meta-hash': 'abc'},
      );
    });

    test('returns false when the source is missing and does not delete',
        () async {
      final moved = await repo.moveObject(
        'enpix/missing.enc',
        'enpix/.trash/missing.enc',
      );

      expect(moved, isFalse);
      expect(s3.deleteCalls, isEmpty);
    });

    test('propagates non-missing and 403 copy failures', () async {
      s3
        ..addObject('enpix/a.enc', '2026-03-01T00:00:00Z')
        ..addObject('enpix/b.enc', '2026-03-01T00:00:00Z')
        ..copyErrors['enpix/a.enc'] = 500
        ..copyErrors['enpix/b.enc'] = 403;

      await expectLater(
        repo.moveObject('enpix/a.enc', 'enpix/.trash/a.enc'),
        throwsA(isA<StorageException>()),
      );
      await expectLater(
        repo.moveObject('enpix/b.enc', 'enpix/.trash/b.enc'),
        throwsA(isA<StorageException>()),
      );
      expect(s3.deleteCalls, isEmpty);
    });

    test('does not delete the source when copy verification fails', () async {
      s3
        ..addObject(
          'enpix/a.enc',
          '2026-03-01T00:00:00Z',
          metadata: const {'x-amz-meta-hash': 'abc'},
        )
        ..dropMetadataOnCopy = true;

      await expectLater(
        repo.moveObject('enpix/a.enc', 'enpix/.trash/a.enc'),
        throwsA(isA<StorageException>()),
      );
      expect(s3.objects.containsKey('enpix/a.enc'), isTrue);
      expect(s3.objects.containsKey('enpix/.trash/a.enc'), isFalse);
    });

    test('rolls back the destination when source delete is denied', () async {
      s3
        ..addObject('enpix/a.enc', '2026-03-01T00:00:00Z')
        ..deleteErrors['enpix/a.enc'] = 403;

      await expectLater(
        repo.moveObject('enpix/a.enc', 'enpix/.trash/a.enc'),
        throwsA(isA<StorageException>()),
      );
      expect(s3.objects.containsKey('enpix/a.enc'), isTrue);
      expect(s3.objects.containsKey('enpix/.trash/a.enc'), isFalse);
    });
  });

  group('listTrash', () {
    test('groups trashed objects, validates Enpix keys, sorts newest',
        () async {
      s3
        ..addObject(
          'enpix/.trash/dev/thumbs/20260307/old_thumb.enc',
          '2026-03-01T00:00:00Z',
        )
        ..addObject(
          'enpix/.trash/dev/thumbs/20260307/new_thumb.enc',
          '2026-03-05T00:00:00Z',
        )
        ..addObject(
          'enpix/.trash/dev/files/20260307/new.enc',
          '2026-03-05T00:00:01Z',
        )
        ..addObject(
          'trash/enpix/dev/thumbs/20260307/foreign_thumb.enc',
          '2026-03-06T00:00:00Z',
        )
        ..addObject('enpix/.trash/not-enpix.txt', '2026-03-06T00:00:00Z')
        ..addObject(
          'enpix/.trash/dev/thumbs/20260307/bad_thumb.enc',
          'not-a-date',
        );

      final items = await repo.listTrash();

      expect(items.map((i) => i.fileId), ['new', 'old']);
      expect(items.first.deletedAt, DateTime.utc(2026, 3, 5, 0, 0, 1));
      expect(
        items.first.trashOriginalKey,
        'enpix/.trash/dev/files/20260307/new.enc',
      );
      expect(items.first.media.originalKey, 'enpix/dev/files/20260307/new.enc');
      expect(items.first.trashedKeys, {
        'enpix/.trash/dev/thumbs/20260307/new_thumb.enc',
        'enpix/.trash/dev/files/20260307/new.enc',
      });
      expect(items.first.expiresAt, DateTime.utc(2026, 4, 4, 0, 0, 1));
    });
  });

  group('restoreAll', () {
    test('copies original, thumbnail, and preview back and removes trash keys',
        () async {
      final media = _media('a');
      final item = TrashedCloudMedia(
        media: media,
        deletedAt: DateTime.utc(2026, 3, 1),
      );
      s3
        ..addObject(item.trashOriginalKey, '2026-03-01T00:00:00Z', size: 20)
        ..addObject(item.trashThumbnailKey, '2026-03-01T00:00:00Z')
        ..addObject(item.trashPreviewKey!, '2026-03-01T00:00:00Z');

      final report = await repo.restoreAll([item]);

      expect(report.restored, 1);
      expect(report.failures, isEmpty);
      expect(report.restoredFileIds, ['a']);
      expect(
        s3.objects.keys,
        containsAll([
          media.originalKey,
          media.thumbnailKey,
          media.previewKey!,
        ]),
      );
      expect(
        s3.objects.keys.where((k) => k.startsWith(kTrashPrefix)),
        isEmpty,
      );
    });

    test('rolls back a partial restore when the thumbnail copy fails',
        () async {
      final item = _trashed('a', DateTime.utc(2026, 3, 1));
      s3
        ..addObject(item.trashOriginalKey, '2026-03-01T00:00:00Z')
        ..addObject(item.trashThumbnailKey, '2026-03-01T00:00:00Z')
        ..copyErrors[item.trashThumbnailKey] = 500;

      final report = await repo.restoreAll([item]);

      expect(report.restored, 0);
      expect(report.failures, hasLength(1));
      expect(s3.objects.containsKey(item.media.originalKey), isFalse);
      expect(s3.objects.containsKey(item.trashOriginalKey), isTrue);
      expect(s3.objects.containsKey(item.trashThumbnailKey), isTrue);
    });

    test('is idempotent when a previous restore left the active original',
        () async {
      final item = _trashed('a', DateTime.utc(2026, 3, 1));
      s3
        ..addObject(item.media.originalKey, '2026-01-01T00:00:00Z')
        ..addObject(item.trashOriginalKey, '2026-03-01T00:00:00Z')
        ..addObject(item.trashThumbnailKey, '2026-03-01T00:00:00Z');

      final report = await repo.restoreAll([item]);

      expect(report.restored, 1);
      expect(report.failures, isEmpty);
      expect(s3.objects.containsKey(item.media.originalKey), isTrue);
      expect(s3.objects.containsKey(item.media.thumbnailKey), isTrue);
      expect(
        s3.objects.keys.where((k) => k.startsWith(kTrashPrefix)),
        isEmpty,
      );
    });

    test('reports a failure when required objects are missing everywhere',
        () async {
      final item = _trashed('a', DateTime.utc(2026, 3, 1));
      s3.addObject(item.trashThumbnailKey, '2026-03-01T00:00:00Z');

      final report = await repo.restoreAll([item]);

      expect(report.restored, 0);
      expect(report.failures, hasLength(1));
      expect(report.hasFailures, isTrue);
    });

    test('keeps orphaned preview in trash when preview restore fails',
        () async {
      final item = _trashed('a', DateTime.utc(2026, 3, 1));
      s3
        ..addObject(item.trashOriginalKey, '2026-03-01T00:00:00Z')
        ..addObject(item.trashThumbnailKey, '2026-03-01T00:00:00Z')
        ..addObject(item.trashPreviewKey!, '2026-03-01T00:00:00Z')
        ..copyErrors[item.trashPreviewKey!] = 500;

      final report = await repo.restoreAll([item]);

      expect(report.restored, 1);
      expect(report.failures, isEmpty);
      expect(s3.objects.containsKey(item.trashPreviewKey), isTrue);
      expect(s3.objects.containsKey(item.media.previewKey), isFalse);
    });
  });

  group('purgeExpired', () {
    test('deletes expired items and returns their file ids', () async {
      final now = DateTime.utc(2026, 4, 15);
      s3
        ..addObject(
          'enpix/.trash/dev/thumbs/20260301/old_thumb.enc',
          '2026-03-01T00:00:00Z',
        )
        ..addObject(
          'enpix/.trash/dev/files/20260301/old.enc',
          '2026-03-01T00:00:00Z',
        )
        ..addObject(
          'enpix/.trash/dev/thumbs/20260401/fresh_thumb.enc',
          '2026-04-01T00:00:00Z',
        );

      final report = await repo.purgeExpired(now: now);

      expect(report.purged, 2);
      expect(report.fileIds, ['old']);
      expect(report.failures, isEmpty);
      expect(
        s3.deleteCalls,
        unorderedEquals([
          'enpix/.trash/dev/thumbs/20260301/old_thumb.enc',
          'enpix/.trash/dev/files/20260301/old.enc',
        ]),
      );
      expect(
        s3.objects.keys,
        ['enpix/.trash/dev/thumbs/20260401/fresh_thumb.enc'],
      );
    });

    test('ignores foreign prefixes and invalid keys', () async {
      final now = DateTime.utc(2026, 4, 15);
      s3
        ..addObject(
          'trash/enpix/dev/files/20260301/a.enc',
          '2026-03-01T00:00:00Z',
        )
        ..addObject(
          'enpix/.trash/dev/other/20260301/a.txt',
          '2026-03-01T00:00:00Z',
        );

      final report = await repo.purgeExpired(now: now);

      expect(report.purged, 0);
      expect(report.fileIds, isEmpty);
      expect(s3.deleteCalls, isEmpty);
      expect(s3.objects, hasLength(2));
    });

    test('collects failures without dropping the tracker link', () async {
      final now = DateTime.utc(2026, 4, 15);
      s3
        ..addObject(
          'enpix/.trash/dev/files/20260301/a.enc',
          '2026-03-01T00:00:00Z',
        )
        ..addObject(
          'enpix/.trash/dev/files/20260301/b.enc',
          '2026-03-01T00:00:00Z',
        )
        ..deleteErrors['enpix/.trash/dev/files/20260301/a.enc'] = 500;

      final report = await repo.purgeExpired(now: now);

      expect(report.purged, 1);
      expect(report.fileIds, ['b']);
      expect(report.failures, hasLength(1));
    });

    test('treats 403 delete as failure and never reports the file id',
        () async {
      final now = DateTime.utc(2026, 4, 15);
      s3
        ..addObject(
          'enpix/.trash/dev/thumbs/20260301/a_thumb.enc',
          '2026-03-01T00:00:00Z',
        )
        ..addObject(
          'enpix/.trash/dev/files/20260301/a.enc',
          '2026-03-01T00:00:00Z',
        )
        ..deleteErrors['enpix/.trash/dev/files/20260301/a.enc'] = 403;

      final report = await repo.purgeExpired(now: now);

      expect(report.fileIds, isEmpty);
      expect(report.failures, hasLength(1));
    });

    test('does not report file id when an active original still exists',
        () async {
      final now = DateTime.utc(2026, 4, 15);
      s3
        ..addObject(
          'enpix/.trash/dev/files/20260301/a.enc',
          '2026-03-01T00:00:00Z',
        )
        ..addObject('enpix/dev/files/20260301/a.enc', '2026-01-01T00:00:00Z');

      final report = await repo.purgeExpired(now: now);

      expect(report.purged, 1);
      expect(report.fileIds, isEmpty);
      expect(
        s3.objects.containsKey('enpix/dev/files/20260301/a.enc'),
        isTrue,
      );
    });

    test('orphan preview purge does not drop the active tracker link',
        () async {
      final now = DateTime.utc(2026, 4, 15);
      final item = _trashed('a', DateTime.utc(2026, 3, 1));
      s3
        ..addObject('enpix/dev/files/20260307/a.enc', '2026-01-01T00:00:00Z')
        ..addObject(item.trashPreviewKey!, '2026-03-01T00:00:00Z');

      final report = await repo.purgeExpired(now: now);

      expect(report.purged, 1);
      expect(report.fileIds, isEmpty);
    });

    test('uses the S3 server time when now is omitted', () async {
      s3
        ..serverTime = DateTime.utc(2026, 4, 15)
        ..addObject(
          'enpix/.trash/dev/files/20260301/old.enc',
          '2026-03-01T00:00:00Z',
        );

      final report = await repo.purgeExpired();

      expect(report.purged, 1);
      expect(report.fileIds, ['old']);
    });
  });

  group('CloudTrashMaintenance', () {
    test('skips cleanup when S3 is not configured', () async {
      final tracker = _MockTracker();
      final maintenance = CloudTrashMaintenance(
        gateway: repo,
        tracker: tracker,
        ensureConfigured: () async => S3ConfigResult.missingEndpoint,
      );
      final purged = await maintenance.purgeExpired();
      expect(purged, 0);
      verifyNever(() => tracker.removeByFileIds(any()));
    });

    test('skips cleanup while the session is locked', () async {
      final tracker = _MockTracker();
      final maintenance = CloudTrashMaintenance(
        gateway: repo,
        tracker: tracker,
        ensureConfigured: () async => S3ConfigResult.configured,
        isSessionActive: () => false,
      );
      final purged = await maintenance.purgeExpired();
      expect(purged, 0);
      verifyNever(() => tracker.removeByFileIds(any()));
    });

    test('removes expired file ids from tracker and notifies', () async {
      s3.addObject(
        'enpix/.trash/dev/files/20260301/old.enc',
        '2026-03-01T00:00:00Z',
      );
      final tracker = _MockTracker();
      when(() => tracker.removeByFileIds(any())).thenAnswer((_) async => 1);
      when(() => tracker.markTrashedByFileIds(any()))
          .thenAnswer((_) async => 0);
      final notified = <Set<String>>[];
      final maintenance = CloudTrashMaintenance(
        gateway: repo,
        tracker: tracker,
        ensureConfigured: () async => S3ConfigResult.configured,
        isSessionActive: () => true,
        onPurged: (fileIds) async => notified.add(fileIds),
        now: () => DateTime.utc(2026, 4, 15),
      );

      final purged = await maintenance.purgeExpired();

      expect(purged, 1);
      verify(() => tracker.removeByFileIds(['old'])).called(1);
      expect(notified, [
        {'old'},
      ]);
    });

    test('reconciles trashed records that still have no active original',
        () async {
      s3.addObject(
        'enpix/.trash/dev/files/20260410/fresh.enc',
        '2026-04-10T00:00:00Z',
      );
      final tracker = _MockTracker();
      when(() => tracker.markTrashedByFileIds(any()))
          .thenAnswer((_) async => 1);
      final maintenance = CloudTrashMaintenance(
        gateway: repo,
        tracker: tracker,
        ensureConfigured: () async => S3ConfigResult.configured,
        isSessionActive: () => true,
        now: () => DateTime.utc(2026, 4, 15),
      );

      final purged = await maintenance.purgeExpired();

      expect(purged, 0);
      verify(() => tracker.markTrashedByFileIds(['fresh'])).called(1);
      verifyNever(() => tracker.removeByFileIds(any()));
    });

    test('throws when purge fails so startup TTL is skipped', () async {
      s3
        ..addObject(
          'enpix/.trash/dev/files/20260301/old.enc',
          '2026-03-01T00:00:00Z',
        )
        ..deleteErrors['enpix/.trash/dev/files/20260301/old.enc'] = 500;
      final tracker = _MockTracker();
      when(() => tracker.removeByFileIds(any())).thenAnswer((_) async => 1);
      when(() => tracker.markTrashedByFileIds(any()))
          .thenAnswer((_) async => 1);
      final maintenance = CloudTrashMaintenance(
        gateway: repo,
        tracker: tracker,
        ensureConfigured: () async => S3ConfigResult.configured,
        isSessionActive: () => true,
        now: () => DateTime.utc(2026, 4, 15),
      );

      await expectLater(
        maintenance.purgeExpired(),
        throwsA(isA<StateError>()),
      );
    });
  });
}
