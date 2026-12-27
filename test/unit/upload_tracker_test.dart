import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/services/upload/upload_tracker.dart';

class _MockSecureStorage extends Mock implements FlutterSecureStorage {}

void main() {
  late _MockSecureStorage storage;
  late UploadTracker tracker;
  String? lastWritten;

  setUp(() {
    storage = _MockSecureStorage();
    lastWritten = null;
    when(() => storage.read(key: any(named: 'key')))
        .thenAnswer((_) async => null);
    when(
      () => storage.write(
        key: any(named: 'key'),
        value: any(named: 'value'),
      ),
    ).thenAnswer((inv) async {
      lastWritten = inv.namedArguments[#value] as String?;
    });
    tracker = UploadTracker(storage: storage);
  });

  group('migration', () {
    test('migrates legacy List format to records (unknown timestamps)',
        () async {
      when(() => storage.read(key: 'upload_records'))
          .thenAnswer((_) async => jsonEncode(['a', 'b', 'c']));
      expect(await tracker.uploadedCount, 3);
      expect(await tracker.isUploaded('a'), isTrue);
      // Migrated records (t=0) are excluded from the activity chart.
      expect((await tracker.countsPerDay(7)).fold<int>(0, (a, b) => a + b), 0);
    });

    test('migrates legacy Map<id, timestamp> format', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      when(() => storage.read(key: 'upload_records'))
          .thenAnswer((_) async => jsonEncode({'a': now, 'b': now - 86400000}));
      final counts = await tracker.countsPerDay(7);
      expect(counts.fold<int>(0, (a, b) => a + b), 2);
    });
  });

  group('countsPerDay + totalBytes', () {
    test('marks today and sums bytes', () async {
      await tracker.markUploaded('a', sizeBytes: 1024);
      await tracker.markUploaded('b', sizeBytes: 2048);
      final counts = await tracker.countsPerDay(7);
      expect(counts.last, 2); // today is the last bucket
      expect(await tracker.totalBytes, 3072);
    });
  });

  group('prune', () {
    test('drops records older than 180 days, keeps unknown-timestamp ones',
        () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final old = now - const Duration(days: 400).inMilliseconds;
      when(() => storage.read(key: 'upload_records')).thenAnswer((_) async {
        return jsonEncode({
          'old': {'t': old, 's': 100},
          'today': {'t': now, 's': 200},
          'unknown': {'t': 0, 's': 300},
        });
      });
      expect(await tracker.uploadedCount, 2); // 'today' + 'unknown'
      expect(await tracker.isUploaded('old'), isFalse);
      expect(await tracker.isUploaded('today'), isTrue);
      expect(await tracker.isUploaded('unknown'), isTrue);
      expect(await tracker.totalBytes, 500);
    });
  });

  group('file ids', () {
    test('persists content file ids and exposes asset-to-file mapping',
        () async {
      await tracker.markUploaded('asset-1', sizeBytes: 10, fileId: 'hash-1');
      await tracker.markUploaded('asset-2', sizeBytes: 20);
      await tracker.save();

      final decoded = jsonDecode(lastWritten!) as Map<String, dynamic>;
      expect((decoded['asset-1'] as Map)['f'], 'hash-1');
      expect((decoded['asset-2'] as Map).containsKey('f'), isFalse);
      expect(await tracker.uploadedFileIdsByAssetId, {'asset-1': 'hash-1'});
    });

    test('loads legacy records without file ids', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      when(() => storage.read(key: 'upload_records')).thenAnswer(
        (_) async => jsonEncode({
          'legacy': {'t': now, 's': 42},
        }),
      );

      expect(await tracker.uploadedAssetIds, {'legacy'});
      expect(await tracker.uploadedFileIdsByAssetId, isEmpty);
    });

    test('markUploaded without a file id keeps the existing one', () async {
      await tracker.markUploaded('asset-1', sizeBytes: 10, fileId: 'hash-1');
      await tracker.markUploaded('asset-1', sizeBytes: 99);

      expect(await tracker.uploadedFileIdsByAssetId, {'asset-1': 'hash-1'});
      expect(await tracker.totalBytes, 99);
    });
  });

  group('verification', () {
    test('explicit verified records are serialized with a v flag', () async {
      await tracker.markUploaded(
        'a',
        sizeBytes: 10,
        fileId: 'h1',
        verified: true,
      );
      await tracker.markLinked('b', fileId: 'h2', verified: true);
      await tracker.save();

      expect(await tracker.verifiedAssetIds, {'a', 'b'});
      final decoded = jsonDecode(lastWritten!) as Map<String, dynamic>;
      expect((decoded['a'] as Map)['v'], true);
      expect((decoded['b'] as Map)['v'], true);
    });

    test('verified defaults to false (fail-closed)', () async {
      await tracker.markUploaded('a', sizeBytes: 10, fileId: 'h1');
      await tracker.markLinked('b', fileId: 'h2');

      expect(await tracker.verifiedAssetIds, isEmpty);
      expect(await tracker.unverifiedAssetIdsWithFileId, {'a', 'b'});
    });

    test('trashing excludes records from active/verified views and restore',
        () async {
      await tracker.markUploaded(
        'a',
        sizeBytes: 10,
        fileId: 'h1',
        verified: true,
      );
      await tracker.markUploaded(
        'b',
        sizeBytes: 20,
        fileId: 'h2',
        verified: true,
      );
      await tracker.save();

      final trashed = await tracker.markTrashedByFileIds(['h1', 'missing']);
      expect(trashed, 1);
      expect(await tracker.verifiedAssetIds, {'b'});
      expect(await tracker.uploadedAssetIds, {'b'});
      expect(await tracker.uploadedFileIdsByAssetId, {'b': 'h2'});
      expect(await tracker.unverifiedAssetIdsWithFileId, isEmpty);
      final decoded = jsonDecode(lastWritten!) as Map<String, dynamic>;
      expect((decoded['a'] as Map)['tr'], true);
      expect((decoded['a'] as Map).containsKey('v'), isFalse);

      final restored = await tracker.markRestoredByFileIds(['h1', 'missing']);
      expect(restored, 1);
      expect(await tracker.verifiedAssetIds, {'a', 'b'});
      expect(await tracker.uploadedAssetIds, {'a', 'b'});
      expect(await tracker.uploadedFileIdsByAssetId, {'a': 'h1', 'b': 'h2'});
    });

    test('downgradeAllVerified clears verified flags for target switch',
        () async {
      await tracker.markUploaded(
        'a',
        sizeBytes: 1,
        fileId: 'h1',
        verified: true,
      );
      await tracker.markUploaded(
        'b',
        sizeBytes: 2,
        fileId: 'h2',
        verified: true,
      );
      await tracker.markTrashedByFileIds(['h2']);

      final changed = await tracker.downgradeAllVerified();

      expect(changed, 1);
      expect(await tracker.verifiedAssetIds, isEmpty);
      expect(await tracker.unverifiedAssetIdsWithFileId, {'a'});
      expect(await tracker.uploadedAssetIds, {'a'});
      // Trashed flag survives so b stays out of active/releasable views.
      expect(await tracker.uploadedFileIdsByAssetId, {'a': 'h1'});
    });

    test('re-uploading a trashed record clears the trash flag', () async {
      await tracker.markUploaded(
        'a',
        sizeBytes: 1,
        fileId: 'h1',
        verified: true,
      );
      await tracker.markTrashedByFileIds(['h1']);

      await tracker.markUploaded(
        'a',
        sizeBytes: 1,
        fileId: 'h1',
        verified: true,
      );

      expect(await tracker.verifiedAssetIds, {'a'});
      expect(await tracker.uploadedAssetIds, {'a'});
    });

    test('legacy records without v are excluded from verified ids', () async {
      when(() => storage.read(key: 'upload_records')).thenAnswer(
        (_) async => jsonEncode({
          'legacy': {'t': 1, 's': 2, 'f': 'h1'},
          'verified': {'t': 1, 's': 2, 'f': 'h2', 'v': true},
        }),
      );

      expect(await tracker.uploadedAssetIds, {'legacy', 'verified'});
      expect(await tracker.verifiedAssetIds, {'verified'});
    });

    test('unverified records can be recorded explicitly', () async {
      await tracker.markUploaded('a', sizeBytes: 1, verified: false);

      expect(await tracker.uploadedAssetIds, {'a'});
      expect(await tracker.verifiedAssetIds, isEmpty);
    });

    test('attachFileIds preserves the verified flag', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      when(() => storage.read(key: 'upload_records')).thenAnswer(
        (_) async => jsonEncode({
          'legacy': {'t': now, 's': 2},
          'verified': {'t': now, 's': 2, 'v': true},
        }),
      );

      final changed = await tracker.attachFileIds({
        'legacy': 'h1',
        'verified': 'h2',
      });

      expect(changed, isTrue);
      expect(await tracker.verifiedAssetIds, {'verified'});
    });
  });

  group('links and deletion', () {
    test('attachFileIds backfills without changing timestamp or size',
        () async {
      final old = DateTime.now().millisecondsSinceEpoch - 1000;
      when(() => storage.read(key: 'upload_records')).thenAnswer(
        (_) async => jsonEncode({
          'legacy': {'t': old, 's': 42},
        }),
      );

      final changed = await tracker.attachFileIds({'legacy': 'hash-1'});

      expect(changed, isTrue);
      expect(await tracker.uploadedFileIdsByAssetId, {'legacy': 'hash-1'});
      expect(await tracker.totalBytes, 42);
      final decoded = jsonDecode(lastWritten!) as Map<String, dynamic>;
      expect(decoded['legacy'], {'t': old, 's': 42, 'f': 'hash-1'});
      expect(await tracker.uploadedAssetIdsWithoutFileId, isEmpty);
      expect(await tracker.attachFileIds({'legacy': 'hash-1'}), isFalse);
    });

    test('attachFileIds never overwrites an existing file id', () async {
      await tracker.markUploaded('linked', sizeBytes: 5, fileId: 'tracked');

      final changed = await tracker.attachFileIds({'linked': 'stale'});

      expect(changed, isFalse);
      expect(await tracker.uploadedFileIdsByAssetId, {'linked': 'tracked'});
    });

    test('uploadedAssetIdsWithoutFileId lists legacy records only', () async {
      await tracker.markUploaded('linked', sizeBytes: 1, fileId: 'h1');
      await tracker.markUploaded('legacy', sizeBytes: 2);
      expect(await tracker.uploadedAssetIdsWithoutFileId, {'legacy'});
    });

    test('markLinked preserves an existing timestamp and size', () async {
      final old = DateTime.now().millisecondsSinceEpoch - 5000;
      when(() => storage.read(key: 'upload_records')).thenAnswer(
        (_) async => jsonEncode({
          'a': {'t': old, 's': 7},
        }),
      );

      await tracker.markLinked('a', fileId: 'h1');
      await tracker.save();

      final decoded = jsonDecode(lastWritten!) as Map<String, dynamic>;
      expect(decoded['a'], {'t': old, 's': 7, 'f': 'h1'});
    });

    test('markLinked preserves an existing timestamp and size when verified',
        () async {
      final old = DateTime.now().millisecondsSinceEpoch - 5000;
      when(() => storage.read(key: 'upload_records')).thenAnswer(
        (_) async => jsonEncode({
          'a': {'t': old, 's': 7},
        }),
      );

      await tracker.markLinked('a', fileId: 'h1', verified: true);
      await tracker.save();

      final decoded = jsonDecode(lastWritten!) as Map<String, dynamic>;
      expect(decoded['a'], {'t': old, 's': 7, 'f': 'h1', 'v': true});
    });

    test('removeByFileIds drops matching records and saves', () async {
      await tracker.markUploaded('a', sizeBytes: 1, fileId: 'h1');
      await tracker.markUploaded('b', sizeBytes: 2, fileId: 'h2');
      await tracker.markUploaded('c', sizeBytes: 3);

      final removed = await tracker.removeByFileIds(['h1', 'missing']);

      expect(removed, 1);
      expect(await tracker.uploadedAssetIds, {'b', 'c'});
      expect(lastWritten, isNotNull);
    });

    test('keeps old records that carry a file id during prune', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final old = now - const Duration(days: 400).inMilliseconds;
      when(() => storage.read(key: 'upload_records')).thenAnswer(
        (_) async => jsonEncode({
          'linkedOld': {'t': old, 's': 100, 'f': 'hash-old'},
          'plainOld': {'t': old, 's': 50},
        }),
      );

      expect(await tracker.uploadedAssetIds, {'linkedOld'});
      expect(await tracker.uploadedFileIdsByAssetId, {'linkedOld': 'hash-old'});
    });
  });
}
