import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/cache/thumbnail_store.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_media_repository.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/storage/s3_service.dart';

Uint8List _jpeg() => Uint8List.fromList([0xFF, 0xD8, 0xFF, 0x01]);

class _FakeS3 extends S3Service {
  Map<String, String> headResult = const {};
  Uint8List getResult = Uint8List(0);
  final List<String> deletedKeys = [];
  int headCalls = 0;
  int getCalls = 0;
  int listCalls = 0;

  @override
  Future<List<S3Object>> listObjects(String prefix) async {
    listCalls++;
    return const [];
  }

  @override
  Future<Map<String, String>> headObject(String key) async {
    headCalls++;
    return headResult;
  }

  @override
  Future<Uint8List> getObject(String key) async {
    getCalls++;
    return getResult;
  }

  @override
  Future<void> deleteObject(String key) async {
    deletedKeys.add(key);
  }
}

class _FakeStore implements ThumbnailStore {
  final Map<String, Uint8List> bytes = {};
  final Map<String, ThumbnailRecord> savedRecords = {};
  final List<String> deleted = [];
  bool failSave = false;

  @override
  Future<Uint8List?> load(String fileId) async => bytes[fileId];

  @override
  Future<void> save(ThumbnailRecord record, Uint8List jpeg) async {
    if (failSave) throw Exception('save failed');
    bytes[record.fileId] = jpeg;
    savedRecords[record.fileId] = record;
  }

  @override
  Future<void> delete(String fileId) async {
    deleted.add(fileId);
    bytes.remove(fileId);
    savedRecords.remove(fileId);
  }

  @override
  Future<void> clear() async {
    bytes.clear();
    savedRecords.clear();
  }

  @override
  Future<List<ThumbnailRecord>> records() async => savedRecords.values.toList();

  @override
  Future<int> sizeInBytes() async =>
      bytes.values.fold<int>(0, (sum, b) => sum + b.length);

  @override
  Future<void> flush() async {}
}

CloudMedia _media() => CloudMedia(
      fileId: 'abc',
      thumbnailKey: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
      originalKey: 'enpix/dev/files/20260307/abc.enc',
      deviceId: 'dev',
      createdAt: DateTime(2026, 3, 7),
      thumbnailSize: 4,
      uploadedAt: DateTime.utc(2026, 3, 7, 12),
    );

CloudMediaRepository _repo({
  required CryptoService crypto,
  required Uint8List? master,
  required S3Service s3,
  ThumbnailStore? store,
}) =>
    CloudMediaRepository(
      s3: s3,
      crypto: crypto,
      sessionMasterKey: () => master,
      store: store,
      maxAttempts: 1,
      sleep: (_) async {},
    );

Future<({Uint8List jpeg, Map<String, String> head, Uint8List body})>
    _encryptedThumb(CryptoService crypto, Uint8List master) async {
  final jpeg = _jpeg();
  final dek = crypto.generateDek();
  final nonce = crypto.generateNonce();
  final encrypted = await crypto.encrypt(jpeg, dek, nonce);
  final wrapped = await crypto.wrapKey(dek, master);
  crypto.secureFree(dek);
  return (
    jpeg: jpeg,
    head: {'x-amz-meta-dek': CryptoService.b64Encode(wrapped)},
    body: encrypted,
  );
}

void main() {
  test('returns a cached thumbnail without touching S3', () async {
    final s3 = _FakeS3();
    final store = _FakeStore()..bytes['abc'] = _jpeg();
    final repo = _repo(
      crypto: CryptoService(),
      master: Uint8List(32),
      s3: s3,
      store: store,
    );

    expect(await repo.loadThumbnail(_media()), _jpeg());
    expect(s3.headCalls, 0);
    expect(s3.getCalls, 0);
  });

  test('downloads, decrypts, and caches on a miss', () async {
    final crypto = CryptoService();
    final master = crypto.generateMasterKey();
    final thumb = await _encryptedThumb(crypto, master);
    final s3 = _FakeS3()
      ..headResult = thumb.head
      ..getResult = thumb.body;
    final store = _FakeStore();
    final repo = _repo(crypto: crypto, master: master, s3: s3, store: store);

    expect(await repo.loadThumbnail(_media()), thumb.jpeg);
    expect(s3.headCalls, 1);
    expect(s3.getCalls, 1);

    final record = store.savedRecords['abc'];
    expect(record, isNotNull);
    expect(record!.thumbnailKey, _media().thumbnailKey);
    expect(
      record.createdAtMs,
      _media().createdAt.millisecondsSinceEpoch,
    );
    expect(
      record.uploadedAtMs,
      _media().uploadedAt!.millisecondsSinceEpoch,
    );
  });

  test('rejects when the session is locked', () async {
    final repo = _repo(
      crypto: CryptoService(),
      master: null,
      s3: _FakeS3(),
    );

    expect(
      () => repo.loadThumbnail(_media()),
      throwsA(isA<CloudMediaException>()),
    );
  });

  test('fetchOriginal rejects when locked without touching S3', () async {
    final s3 = _FakeS3();
    final repo = _repo(
      crypto: CryptoService(),
      master: null,
      s3: s3,
    );

    await expectLater(
      repo.fetchOriginal(_media()),
      throwsA(isA<CloudMediaException>()),
    );
    expect(s3.headCalls, 0);
    expect(s3.getCalls, 0);
  });

  test('returns decrypted bytes even when caching fails', () async {
    final crypto = CryptoService();
    final master = crypto.generateMasterKey();
    final thumb = await _encryptedThumb(crypto, master);
    final s3 = _FakeS3()
      ..headResult = thumb.head
      ..getResult = thumb.body;
    final store = _FakeStore()..failSave = true;
    final repo = _repo(crypto: crypto, master: master, s3: s3, store: store);

    expect(await repo.loadThumbnail(_media()), thumb.jpeg);
  });

  test('purges the local cache after deleting cloud objects', () async {
    final s3 = _FakeS3();
    final store = _FakeStore();
    final repo = _repo(
      crypto: CryptoService(),
      master: Uint8List(32),
      s3: s3,
      store: store,
    );

    final report = await repo.deleteAll([_media()]);

    expect(report.deleted, 1);
    expect(report.failures, isEmpty);
    expect(s3.deletedKeys, [
      'enpix/dev/files/20260307/abc.enc',
      'enpix/dev/thumbs/20260307/abc_thumb.enc',
    ]);
    expect(store.deleted, ['abc']);
  });

  test('does not cache when decryption fails', () async {
    final crypto = CryptoService();
    final master = crypto.generateMasterKey();
    final s3 = _FakeS3()
      ..headResult = {'x-amz-meta-dek': CryptoService.b64Encode(Uint8List(72))}
      ..getResult = Uint8List.fromList([1, 2, 3, 4]);
    final store = _FakeStore();
    final repo = _repo(crypto: crypto, master: master, s3: s3, store: store);

    expect(() => repo.loadThumbnail(_media()), throwsA(anything));
    expect(store.savedRecords, isEmpty);
  });

  test('lists cached thumbnails without touching S3', () async {
    final s3 = _FakeS3();
    final store = _FakeStore();
    ThumbnailRecord cached(String fileId, String dateSegment) =>
        ThumbnailRecord(
          fileId: fileId,
          thumbnailKey: 'enpix/dev/thumbs/$dateSegment/${fileId}_thumb.enc',
          createdAtMs: DateTime(
            int.parse(dateSegment.substring(0, 4)),
            int.parse(dateSegment.substring(4, 6)),
            int.parse(dateSegment.substring(6, 8)),
          ).millisecondsSinceEpoch,
          thumbnailSize: 4,
          cachedAtMs: 0,
          lastAccessedAtMs: 0,
        );
    store.savedRecords['older'] = cached('older', '20260306');
    store.savedRecords['abc'] = cached('abc', '20260307');
    store.savedRecords['legacy'] = const ThumbnailRecord(
      fileId: 'legacy',
      thumbnailSize: 4,
      cachedAtMs: 0,
      lastAccessedAtMs: 0,
    );
    final repo = _repo(
      crypto: CryptoService(),
      master: Uint8List(32),
      s3: s3,
      store: store,
    );

    final items = await repo.listCachedThumbnails();

    expect(items.map((m) => m.fileId), ['abc', 'older']);
    expect(items.first.originalKey, 'enpix/dev/files/20260307/abc.enc');
    expect(s3.listCalls, 0);
  });
}
