import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/cache/file_thumbnail_store.dart';
import 'package:enpix/services/cache/thumbnail_record.dart';

Uint8List _jpeg(int marker) => Uint8List.fromList([0xFF, 0xD8, 0xFF, marker]);

ThumbnailRecord _record(
  String fileId, {
  String? thumbnailKey,
  int? createdAtMs,
  int? uploadedAtMs,
  String? assetId,
  String? fileName,
  int? originalSize,
  int thumbSize = 4,
}) =>
    ThumbnailRecord(
      fileId: fileId,
      thumbnailKey: thumbnailKey,
      assetId: assetId,
      fileName: fileName,
      mimeType: 'image/jpeg',
      createdAtMs: createdAtMs,
      uploadedAtMs: uploadedAtMs,
      originalSize: originalSize,
      thumbnailSize: thumbSize,
      cachedAtMs: 0,
      lastAccessedAtMs: 0,
    );

void main() {
  late Directory root;
  late DateTime now;
  late FileThumbnailStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('enpix_thumbs_');
    now = DateTime(2026, 10, 18, 12);
    store = FileThumbnailStore(
      root: root,
      now: () => now,
      maxBytes: 1024 * 1024,
    );
  });

  tearDown(() async {
    await store.flush();
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test('save then load returns bytes and metadata', () async {
    final exact = DateTime(2026, 3, 7, 12, 34);
    await store.save(
      _record(
        'abc',
        assetId: 'asset-1',
        fileName: 'IMG_0001.jpg',
        createdAtMs: exact.millisecondsSinceEpoch,
        uploadedAtMs: now.millisecondsSinceEpoch,
        originalSize: 999,
      ),
      _jpeg(1),
    );

    expect(await store.load('abc'), _jpeg(1));
    final meta = await store.metadata('abc');
    expect(meta, isNotNull);
    expect(meta!.assetId, 'asset-1');
    expect(meta.fileName, 'IMG_0001.jpg');
    expect(meta.mimeType, 'image/jpeg');
    expect(meta.createdAtMs, exact.millisecondsSinceEpoch);
    expect(meta.uploadedAtMs, now.millisecondsSinceEpoch);
    expect(meta.originalSize, 999);
    expect(meta.thumbnailSize, 4);
  });

  test('a later save with date-only metadata keeps exact times', () async {
    final exact = DateTime(2026, 3, 7, 12, 34);
    await store.save(
      _record(
        'abc',
        thumbnailKey: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
        createdAtMs: exact.millisecondsSinceEpoch,
        uploadedAtMs: 111,
      ),
      _jpeg(1),
    );
    await store.save(
      _record(
        'abc',
        createdAtMs: DateTime(2026, 3, 7).millisecondsSinceEpoch,
        uploadedAtMs: 222,
      ),
      _jpeg(2),
    );

    final meta = await store.metadata('abc');
    expect(meta!.createdAtMs, exact.millisecondsSinceEpoch);
    expect(meta.uploadedAtMs, 111);
    expect(
      meta.thumbnailKey,
      'enpix/dev/thumbs/20260307/abc_thumb.enc',
    );
    expect(await store.load('abc'), _jpeg(2));
  });

  test('evicts the least recently used entries over capacity', () async {
    store = FileThumbnailStore(root: root, now: () => now, maxBytes: 14);

    now = DateTime(2026, 10, 18, 12, 0);
    await store.save(_record('a'), _jpeg(0xA));
    now = DateTime(2026, 10, 18, 12, 1);
    await store.save(_record('b'), _jpeg(0xB));
    now = DateTime(2026, 10, 18, 12, 2);
    await store.save(_record('c'), _jpeg(0xC));

    now = DateTime(2026, 10, 18, 12, 3);
    expect(await store.load('a'), _jpeg(0xA)); // touch a

    now = DateTime(2026, 10, 18, 12, 4);
    await store.save(_record('d'), _jpeg(0xD)); // 16 > 14 → evict b, c

    expect(await store.load('a'), _jpeg(0xA));
    expect(await store.load('d'), _jpeg(0xD));
    expect(await store.load('b'), isNull);
    expect(await store.load('c'), isNull);
    expect(
      File('${root.path}/${FileThumbnailStore.blobNameFor('b')}').existsSync(),
      isFalse,
    );
    expect(
      File('${root.path}/${FileThumbnailStore.blobNameFor('c')}').existsSync(),
      isFalse,
    );
  });

  test('delete removes the file and metadata', () async {
    await store.save(_record('a'), _jpeg(1));
    await store.delete('a');

    expect(await store.load('a'), isNull);
    expect(await store.metadata('a'), isNull);
    expect(
      File('${root.path}/${FileThumbnailStore.blobNameFor('a')}').existsSync(),
      isFalse,
    );
  });

  test('clear removes every cached thumbnail', () async {
    await store.save(_record('a'), _jpeg(1));
    await store.save(_record('b'), _jpeg(2));

    await store.clear();

    expect(await store.load('a'), isNull);
    expect(await store.load('b'), isNull);
    expect(await store.sizeInBytes(), 0);
  });

  test('corrupt index is rebuilt without throwing', () async {
    File('${root.path}/index.json').writeAsStringSync('not json');
    File('${root.path}/orphan.jpg').writeAsBytesSync(_jpeg(9));

    expect(await store.load('abc'), isNull);

    await store.save(_record('abc'), _jpeg(1));
    expect(await store.load('abc'), _jpeg(1));
  });

  test('rejects path-like file ids', () async {
    expect(
      () => store.save(_record('../evil'), _jpeg(1)),
      throwsArgumentError,
    );
    expect(await store.load('../evil'), isNull);
    await store.delete('../evil');
  });

  test('a corrupt cached file is dropped and treated as a miss', () async {
    await store.save(_record('abc'), _jpeg(1));
    File('${root.path}/${FileThumbnailStore.blobNameFor('abc')}')
        .writeAsBytesSync([1, 2, 3, 4]);

    expect(await store.load('abc'), isNull);
    expect(await store.metadata('abc'), isNull);
    expect(
      File('${root.path}/${FileThumbnailStore.blobNameFor('abc')}')
          .existsSync(),
      isFalse,
    );
  });

  test('metadata survives a new store instance', () async {
    await store.save(_record('abc', createdAtMs: 123), _jpeg(1));
    await store.flush();

    final reopened = FileThumbnailStore(root: root, now: () => now);

    expect(await reopened.load('abc'), _jpeg(1));
    expect((await reopened.metadata('abc'))!.createdAtMs, 123);
  });

  test('records returns every saved entry with its thumbnail key', () async {
    await store.save(
      _record(
        'abc',
        thumbnailKey: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
        createdAtMs: 123,
      ),
      _jpeg(1),
    );
    await store.save(_record('def'), _jpeg(2));

    final records = await store.records();

    expect(records.map((r) => r.fileId), unorderedEquals(['abc', 'def']));
    final abc = records.firstWhere((r) => r.fileId == 'abc');
    expect(abc.thumbnailKey, 'enpix/dev/thumbs/20260307/abc_thumb.enc');
    expect(await store.sizeInBytes(), 8);
  });

  test('fromUpload requires a hash and thumbnail bytes', () {
    final createdAt = DateTime(2026, 1, 2, 3, 4);
    final uploadedAt = DateTime(2026, 1, 2, 5, 6);
    const thumbKey = 'enpix/dev/thumbs/20260102/hash_thumb.enc';

    expect(
      ThumbnailRecord.fromUpload(
        fileHash: null,
        thumbnailKey: thumbKey,
        assetId: 'a',
        fileName: 'f',
        mimeType: 'image/jpeg',
        createdAt: createdAt,
        uploadedAt: uploadedAt,
        originalSize: 10,
        thumbData: _jpeg(1),
      ),
      isNull,
    );

    final record = ThumbnailRecord.fromUpload(
      fileHash: 'hash',
      thumbnailKey: thumbKey,
      assetId: 'a',
      fileName: 'f',
      mimeType: 'image/jpeg',
      createdAt: createdAt,
      uploadedAt: uploadedAt,
      originalSize: 10,
      thumbData: _jpeg(1),
    );

    expect(record, isNotNull);
    expect(record!.fileId, 'hash');
    expect(record.thumbnailKey, thumbKey);
    expect(record.assetId, 'a');
    expect(record.createdAtMs, createdAt.millisecondsSinceEpoch);
    expect(record.uploadedAtMs, uploadedAt.millisecondsSinceEpoch);
    expect(record.originalSize, 10);
    expect(record.thumbnailSize, 4);
  });
}
