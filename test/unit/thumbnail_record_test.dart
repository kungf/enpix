import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/cache/thumbnail_record.dart';

void main() {
  test('fromUpload records video metadata and mime type', () {
    final record = ThumbnailRecord.fromUpload(
      fileHash: 'hash',
      thumbnailKey: 'enpix/dev/thumbs/20261227/hash_thumb.enc',
      assetId: 'asset',
      fileName: 'clip.MOV',
      mimeType: 'video/quicktime',
      createdAt: DateTime(2026, 12, 27),
      uploadedAt: DateTime(2026, 12, 27, 1),
      originalSize: 100,
      thumbData: Uint8List.fromList([1, 2, 3]),
      isVideo: true,
    );

    expect(record, isNotNull);
    expect(record!.isVideo, isTrue);
    expect(record.mimeType, 'video/quicktime');
  });

  test('JSON round-trip preserves isVideo and mime type', () {
    const record = ThumbnailRecord(
      fileId: 'hash',
      thumbnailKey: 'enpix/dev/thumbs/20261227/hash_thumb.enc',
      mimeType: 'video/quicktime',
      isVideo: true,
      thumbnailSize: 10,
      cachedAtMs: 1,
      lastAccessedAtMs: 2,
    );

    final decoded = ThumbnailRecord.fromJson(record.toJson())!;

    expect(decoded.isVideo, isTrue);
    expect(decoded.mimeType, 'video/quicktime');
  });

  test('legacy JSON without isVideo derives it from the mime type', () {
    final decoded = ThumbnailRecord.fromJson({
      'fileId': 'hash',
      'thumbnailKey': 'enpix/dev/thumbs/20261227/hash_thumb.enc',
      'mimeType': 'video/mp4',
      'thumbnailSize': 10,
      'cachedAtMs': 1,
      'lastAccessedAtMs': 2,
    })!;

    expect(decoded.isVideo, isTrue);
  });

  test('mergedWith keeps video metadata when either side has it', () {
    const existing = ThumbnailRecord(
      fileId: 'hash',
      mimeType: 'video/quicktime',
      isVideo: true,
      thumbnailSize: 4,
      cachedAtMs: 0,
      lastAccessedAtMs: 0,
    );
    const incoming = ThumbnailRecord(
      fileId: 'hash',
      thumbnailSize: 4,
      cachedAtMs: 1,
      lastAccessedAtMs: 1,
    );

    final merged = incoming.mergedWith(existing);

    expect(merged.isVideo, isTrue);
    expect(merged.mimeType, 'video/quicktime');
  });
}
