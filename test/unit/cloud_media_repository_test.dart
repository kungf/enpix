import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/constants/app_constants.dart';
import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/cache/thumbnail_store.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_media_repository.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/crypto/media_key_envelope.dart';
import 'package:enpix/services/crypto/media_metadata.dart';
import 'package:enpix/services/storage/s3_service.dart';

Uint8List _jpeg() => Uint8List.fromList([0xFF, 0xD8, 0xFF, 0x01]);

class _FakeS3 extends S3Service {
  Map<String, String> headResult = const {};
  List<Map<String, String>>? headQueue;
  List<int?>? headLengthQueue;
  int? headContentLength;
  Object? headError;
  Uint8List getResult = Uint8List(0);
  List<Uint8List>? getQueue;
  List<S3Object> listResult = const [];
  final Set<String> delete403Keys = {};
  final List<String> deletedKeys = [];
  final List<String> getKeys = [];
  int headCalls = 0;
  int getCalls = 0;
  int listCalls = 0;

  @override
  Future<List<S3Object>> listObjects(String prefix) async {
    listCalls++;
    return listResult;
  }

  @override
  Future<S3ObjectHead> headObjectInfo(String key) async {
    headCalls++;
    final error = headError;
    if (error != null) throw error;
    int? length = headContentLength;
    final lengths = headLengthQueue;
    if (lengths != null && lengths.isNotEmpty) {
      length = lengths.removeAt(0);
    }
    final queue = headQueue;
    final metadata =
        queue != null && queue.isNotEmpty ? queue.removeAt(0) : headResult;
    return S3ObjectHead(metadata: metadata, contentLength: length);
  }

  @override
  Future<Uint8List> getObject(String key) async {
    getCalls++;
    getKeys.add(key);
    final queue = getQueue;
    if (queue != null && queue.isNotEmpty) return queue.removeAt(0);
    return getResult;
  }

  final Map<String, String> copiedTo = {};

  @override
  Future<void> copyObject(String sourceKey, String destinationKey) async {
    copiedTo[sourceKey] = destinationKey;
  }

  @override
  Future<void> deleteObject(String key) async {
    if (delete403Keys.contains(key)) {
      final dioError = DioException(
        requestOptions: RequestOptions(path: '/$key'),
        response: Response<int>(
          requestOptions: RequestOptions(path: '/'),
          statusCode: 403,
        ),
      );
      throw StorageException(message: 'forbidden', cause: dioError);
    }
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

Future<String> _encryptedMetadata(
  CryptoService crypto,
  Uint8List dek,
  MediaMetadata metadata,
) =>
    MediaMetadataCodec(crypto).encryptToBase64(metadata, dek);

Future<({Uint8List jpeg, Map<String, String> head, Uint8List body})>
    _encryptedThumb(
  CryptoService crypto,
  Uint8List master, {
  bool versioned = false,
}) async {
  final jpeg = _jpeg();
  final dek = crypto.generateDek();
  final nonce = crypto.generateNonce();
  final encrypted = await crypto.encrypt(jpeg, dek, nonce);
  final wrapped = versioned
      ? await wrapMediaDek(crypto, dek, master)
      : await crypto.wrapKey(dek, master);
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

  test('purges the local cache after moving cloud objects to trash', () async {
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
    expect(s3.copiedTo, {
      'enpix/dev/files/20260307/abc.enc':
          'enpix/.trash/dev/files/20260307/abc.enc',
      'enpix/dev/thumbs/20260307/abc_thumb.enc':
          'enpix/.trash/dev/thumbs/20260307/abc_thumb.enc',
      'enpix/dev/previews/20260307/abc_preview.enc':
          'enpix/.trash/dev/previews/20260307/abc_preview.enc',
    });
    expect(s3.deletedKeys, [
      'enpix/dev/previews/20260307/abc_preview.enc',
      'enpix/dev/thumbs/20260307/abc_thumb.enc',
      'enpix/dev/files/20260307/abc.enc',
    ]);
    expect(store.deleted, ['abc']);
  });

  test('delete skips preview objects for videos', () async {
    final s3 = _FakeS3();
    final store = _FakeStore();
    final repo = _repo(
      crypto: CryptoService(),
      master: Uint8List(32),
      s3: s3,
      store: store,
    );
    final video = CloudMedia(
      fileId: 'vid',
      thumbnailKey: 'enpix/dev/thumbs/20260307/vid_thumb.enc',
      originalKey: 'enpix/dev/files/20260307/vid.enc',
      deviceId: 'dev',
      createdAt: DateTime(2026, 3, 7),
      thumbnailSize: 4,
      isVideo: true,
      mimeType: 'video/quicktime',
    );

    final report = await repo.deleteAll([video]);

    expect(report.deleted, 1);
    expect(report.failures, isEmpty);
    expect(s3.copiedTo.keys, [
      'enpix/dev/files/20260307/vid.enc',
      'enpix/dev/thumbs/20260307/vid_thumb.enc',
    ]);
    expect(s3.deletedKeys, [
      'enpix/dev/thumbs/20260307/vid_thumb.enc',
      'enpix/dev/files/20260307/vid.enc',
    ]);
  });

  test('delete fails and rolls back active objects on a 403 delete', () async {
    final s3 = _FakeS3()
      ..delete403Keys.add('enpix/dev/thumbs/20260307/abc_thumb.enc');
    final store = _FakeStore();
    final repo = _repo(
      crypto: CryptoService(),
      master: Uint8List(32),
      s3: s3,
      store: store,
    );

    final report = await repo.deleteAll([_media()]);

    expect(report.deleted, 0);
    expect(report.failures, hasLength(1));
    expect(store.deleted, isEmpty);
    // Preview was deleted before the thumbnail failed; rollback copies it
    // back and removes the trash copies.
    expect(
      s3.copiedTo['enpix/.trash/dev/previews/20260307/abc_preview.enc'],
      'enpix/dev/previews/20260307/abc_preview.enc',
    );
    expect(
      s3.copiedTo['enpix/dev/thumbs/20260307/abc_thumb.enc'],
      'enpix/.trash/dev/thumbs/20260307/abc_thumb.enc',
    );
  });

  group('viewer content metadata', () {
    test('reads legacy plaintext metadata when no encmeta exists', () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final plain = Uint8List.fromList([4, 5, 6, 7]);
      final dek = crypto.generateDek();
      final nonce = crypto.generateNonce();
      final encrypted = await crypto.encrypt(plain, dek, nonce);
      final wrapped = await crypto.wrapKey(dek, master);
      final hash = CryptoService.b64Encode(await crypto.hash(plain));
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-dek': CryptoService.b64Encode(wrapped),
          'x-amz-meta-hash': hash,
          'x-amz-meta-mimetype': 'video/quicktime',
          'x-amz-meta-isvideo': 'true',
          'x-amz-meta-filename': 'clip.MOV',
        }
        ..getResult = encrypted;
      final repo = _repo(crypto: crypto, master: master, s3: s3);

      final content = await repo.fetchOriginal(_media());

      expect(content.isVideo, isTrue);
      expect(content.mimeType, 'video/quicktime');
      expect(content.fileName, 'clip.MOV');
      expect(content.hashVerified, isTrue);
    });

    test('decrypts encrypted metadata and ignores plaintext header spoofing',
        () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final plain = Uint8List.fromList([4, 5, 6, 7]);
      final dek = crypto.generateDek();
      final encrypted =
          await crypto.encrypt(plain, dek, crypto.generateNonce());
      final wrapped = await wrapMediaDek(crypto, dek, master);
      final hash = CryptoService.b64Encode(await crypto.hash(plain));
      final encMeta = await _encryptedMetadata(
        crypto,
        dek,
        const MediaMetadata(
          fileName: 'private.heic',
          mimeType: 'image/heic',
          hasPreview: true,
        ),
      );
      crypto.secureFree(dek);
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-dek': CryptoService.b64Encode(wrapped),
          'x-amz-meta-hash': hash,
          'x-amz-meta-encmeta': encMeta,
          // Plaintext headers must not override authenticated metadata.
          'x-amz-meta-filename': 'spoofed.jpg',
          'x-amz-meta-mimetype': 'image/jpeg',
          'x-amz-meta-isvideo': 'true',
        }
        ..getResult = encrypted;
      final repo = _repo(crypto: crypto, master: master, s3: s3);

      final content = await repo.fetchOriginal(_media());

      expect(content.fileName, 'private.heic');
      expect(content.mimeType, 'image/heic');
      expect(content.isVideo, isFalse);
      expect(content.hashVerified, isTrue);
    });

    test('fetchOriginal rejects tampered encrypted metadata', () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final plain = Uint8List.fromList([4, 5, 6, 7]);
      final dek = crypto.generateDek();
      final encrypted =
          await crypto.encrypt(plain, dek, crypto.generateNonce());
      final wrapped = await wrapMediaDek(crypto, dek, master);
      final hash = CryptoService.b64Encode(await crypto.hash(plain));
      final encMeta = await _encryptedMetadata(
        crypto,
        dek,
        const MediaMetadata(fileName: 'private.jpg', mimeType: 'image/jpeg'),
      );
      final tampered = CryptoService.b64Decode(encMeta);
      tampered[tampered.length - 1] ^= 1;
      crypto.secureFree(dek);
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-dek': CryptoService.b64Encode(wrapped),
          'x-amz-meta-hash': hash,
          'x-amz-meta-encmeta': CryptoService.b64Encode(tampered),
        }
        ..getResult = encrypted;
      final repo = _repo(crypto: crypto, master: master, s3: s3);

      await expectLater(
        repo.fetchOriginal(_media()),
        throwsA(
          isA<CloudMediaException>().having(
            (e) => e.message,
            'message',
            contains('元数据'),
          ),
        ),
      );
      expect(s3.getCalls, 0);
    });

    test('fetchOriginal rejects encrypted metadata without a wrapped DEK',
        () async {
      final crypto = CryptoService();
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-encmeta': CryptoService.b64Encode(Uint8List(80)),
        };
      final repo = _repo(
        crypto: crypto,
        master: crypto.generateMasterKey(),
        s3: s3,
      );

      await expectLater(
        repo.fetchOriginal(_media()),
        throwsA(isA<CloudMediaException>()),
      );
      expect(s3.getCalls, 0);
    });

    test('rejects stripped or blank encmeta on a v2 original', () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final plain = Uint8List.fromList([4, 5, 6, 7]);
      final dek = crypto.generateDek();
      final encrypted =
          await crypto.encrypt(plain, dek, crypto.generateNonce());
      final wrapped = await wrapMediaDek(crypto, dek, master);
      final hash = CryptoService.b64Encode(await crypto.hash(plain));
      crypto.secureFree(dek);
      final attacks = <Map<String, String>>[
        {
          'x-amz-meta-dek': CryptoService.b64Encode(wrapped),
          'x-amz-meta-hash': hash,
          'x-amz-meta-filename': 'spoofed.jpg',
          'x-amz-meta-mimetype': 'image/jpeg',
        },
        {
          'x-amz-meta-dek': CryptoService.b64Encode(wrapped),
          'x-amz-meta-hash': hash,
          'x-amz-meta-encmeta': '   ',
        },
      ];

      for (final headers in attacks) {
        final s3 = _FakeS3()
          ..headResult = headers
          ..getResult = encrypted;
        final repo = _repo(crypto: crypto, master: master, s3: s3);
        final matcher = throwsA(
          isA<CloudMediaException>().having(
            (e) => e.message,
            'message',
            contains('缺少加密元数据'),
          ),
        );

        await expectLater(repo.fetchOriginal(_media()), matcher);
        await expectLater(repo.fetchViewerContent(_media()), matcher);
        expect(s3.getCalls, 0);
      }
    });

    test('fetchViewerContent uses encrypted metadata to find the preview',
        () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final preview = _jpeg();
      final previewHash = CryptoService.b64Encode(await crypto.hash(preview));
      final originalDek = crypto.generateDek();
      final wrappedOriginal = await wrapMediaDek(crypto, originalDek, master);
      final encryptedPreview = await crypto.encrypt(
        preview,
        originalDek,
        crypto.generateNonce(),
      );
      final encMeta = await _encryptedMetadata(
        crypto,
        originalDek,
        const MediaMetadata(
          fileName: 'IMG_0001.HEIC',
          mimeType: 'image/heic',
          hasPreview: true,
        ),
      );
      final originalHead = {
        'x-amz-meta-dek': CryptoService.b64Encode(wrappedOriginal),
        'x-amz-meta-encmeta': encMeta,
      };
      final s3 = _FakeS3()
        ..headQueue = [
          originalHead,
          {'x-amz-meta-hash': previewHash},
        ]
        ..getResult = encryptedPreview;
      final repo = _repo(crypto: crypto, master: master, s3: s3);

      final content = await repo.fetchViewerContent(_media());

      expect(content.bytes, preview);
      expect(content.fileName, 'IMG_0001.HEIC');
      expect(content.mimeType, 'image/jpeg');
      expect(content.isVideo, isFalse);
      crypto.secureFree(originalDek);
    });

    test('fetchViewerContent skips preview for encrypted video metadata',
        () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final plain = Uint8List.fromList([9, 8, 7, 6]);
      final dek = crypto.generateDek();
      final encrypted =
          await crypto.encrypt(plain, dek, crypto.generateNonce());
      final wrapped = await wrapMediaDek(crypto, dek, master);
      final hash = CryptoService.b64Encode(await crypto.hash(plain));
      final encMeta = await _encryptedMetadata(
        crypto,
        dek,
        const MediaMetadata(
          fileName: 'clip.MOV',
          mimeType: 'video/quicktime',
          isVideo: true,
          hasPreview: true,
        ),
      );
      crypto.secureFree(dek);
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-dek': CryptoService.b64Encode(wrapped),
          'x-amz-meta-hash': hash,
          'x-amz-meta-encmeta': encMeta,
        }
        ..getResult = encrypted;
      final repo = _repo(crypto: crypto, master: master, s3: s3);

      final content = await repo.fetchViewerContent(_media());

      expect(content.bytes, plain);
      expect(content.fileName, 'clip.MOV');
      expect(content.mimeType, 'video/quicktime');
      expect(content.isVideo, isTrue);
      expect(content.hashVerified, isTrue);
      expect(s3.headCalls, 1);
      expect(s3.getKeys, ['enpix/dev/files/20260307/abc.enc']);
    });

    test('fetchViewerContent rejects tampered encrypted metadata', () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final dek = crypto.generateDek();
      final wrapped = await wrapMediaDek(crypto, dek, master);
      crypto.secureFree(dek);
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-dek': CryptoService.b64Encode(wrapped),
          'x-amz-meta-encmeta': CryptoService.b64Encode(Uint8List(80)),
        };
      final repo = _repo(crypto: crypto, master: master, s3: s3);

      await expectLater(
        repo.fetchViewerContent(_media()),
        throwsA(
          isA<CloudMediaException>().having(
            (e) => e.message,
            'message',
            contains('元数据'),
          ),
        ),
      );
      expect(s3.getCalls, 0);
    });

    test('fetchViewerContent prefers the JPEG preview for HEIC originals',
        () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final preview = _jpeg();
      final previewHash = CryptoService.b64Encode(await crypto.hash(preview));
      final originalDek = crypto.generateDek();
      final wrappedOriginal = await crypto.wrapKey(originalDek, master);
      final encryptedPreview = await crypto.encrypt(
        preview,
        originalDek,
        crypto.generateNonce(),
      );
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-dek': CryptoService.b64Encode(wrappedOriginal),
          'x-amz-meta-mimetype': 'image/heic',
          'x-amz-meta-isvideo': 'false',
          'x-amz-meta-haspreview': 'true',
          'x-amz-meta-filename': 'IMG_0001.HEIC',
        }
        ..getResult = encryptedPreview;
      // First HEAD is the original; second HEAD is the preview.
      final repo = _repo(crypto: crypto, master: master, s3: s3);
      s3.headQueue = [
        s3.headResult,
        {'x-amz-meta-hash': previewHash},
      ];

      final content = await repo.fetchViewerContent(_media());

      expect(content.bytes, preview);
      expect(content.isVideo, isFalse);
      expect(content.mimeType, 'image/jpeg');
      expect(content.fileName, 'IMG_0001.HEIC');
      expect(s3.getKeys, [
        'enpix/dev/previews/20260307/abc_preview.enc',
      ]);
    });

    test('fetchViewerContent finds a preview for legacy HEIC without flag',
        () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final preview = _jpeg();
      final previewHash = CryptoService.b64Encode(await crypto.hash(preview));
      final originalDek = crypto.generateDek();
      final wrappedOriginal = await crypto.wrapKey(originalDek, master);
      final encryptedPreview = await crypto.encrypt(
        preview,
        originalDek,
        crypto.generateNonce(),
      );
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-dek': CryptoService.b64Encode(wrappedOriginal),
          'x-amz-meta-mimetype': 'image/heic',
          'x-amz-meta-filename': 'IMG_0001.HEIC',
        }
        ..getResult = encryptedPreview;
      final repo = _repo(crypto: crypto, master: master, s3: s3);
      s3.headQueue = [
        s3.headResult,
        {'x-amz-meta-hash': previewHash},
      ];

      final content = await repo.fetchViewerContent(_media());

      expect(content.bytes, preview);
      expect(content.mimeType, 'image/jpeg');
    });

    test('falls back to the original when preview uses a different DEK',
        () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final originalPlain = Uint8List.fromList([4, 5, 6, 7]);
      final originalDek = crypto.generateDek();
      final wrappedOriginal = await crypto.wrapKey(originalDek, master);
      final encryptedOriginal = await crypto.encrypt(
        originalPlain,
        originalDek,
        crypto.generateNonce(),
      );
      final originalHash =
          CryptoService.b64Encode(await crypto.hash(originalPlain));
      final encryptedPreview = await crypto.encrypt(
        _jpeg(),
        crypto.generateDek(),
        crypto.generateNonce(),
      );
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-dek': CryptoService.b64Encode(wrappedOriginal),
          'x-amz-meta-mimetype': 'image/heic',
          'x-amz-meta-haspreview': 'true',
          'x-amz-meta-hash': originalHash,
        }
        ..getQueue = [encryptedPreview, encryptedOriginal];
      final repo = _repo(crypto: crypto, master: master, s3: s3);
      s3.headQueue = [s3.headResult, const {}];

      final content = await repo.fetchViewerContent(_media());

      expect(content.bytes, originalPlain);
      expect(content.hashVerified, isTrue);
      expect(s3.getKeys, [
        'enpix/dev/previews/20260307/abc_preview.enc',
        'enpix/dev/files/20260307/abc.enc',
      ]);
    });

    test('fetchPreview rejects a tampered preview hash', () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final preview = _jpeg();
      final originalDek = crypto.generateDek();
      final wrappedOriginal = await crypto.wrapKey(originalDek, master);
      final encryptedPreview = await crypto.encrypt(
        preview,
        originalDek,
        crypto.generateNonce(),
      );
      final wrongHash = CryptoService.b64Encode(
        await crypto.hash(Uint8List.fromList([1, 1, 1, 1])),
      );
      final s3 = _FakeS3()
        ..headQueue = [
          {'x-amz-meta-hash': wrongHash},
        ]
        ..getResult = encryptedPreview;
      final repo = _repo(crypto: crypto, master: master, s3: s3);

      await expectLater(
        repo.fetchPreview(
          _media(),
          CryptoService.b64Encode(wrappedOriginal),
        ),
        throwsA(isA<CloudMediaException>()),
      );
    });

    test('fetchPreview rejects non-JPEG plaintext', () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final originalDek = crypto.generateDek();
      final wrappedOriginal = await crypto.wrapKey(originalDek, master);
      final plain = Uint8List.fromList([1, 2, 3, 4]);
      final hash = CryptoService.b64Encode(await crypto.hash(plain));
      final encrypted = await crypto.encrypt(
        plain,
        originalDek,
        crypto.generateNonce(),
      );
      final s3 = _FakeS3()
        ..headQueue = [
          {'x-amz-meta-hash': hash},
        ]
        ..getResult = encrypted;
      final repo = _repo(crypto: crypto, master: master, s3: s3);

      await expectLater(
        repo.fetchPreview(
          _media(),
          CryptoService.b64Encode(wrappedOriginal),
        ),
        throwsA(
          isA<CloudMediaException>().having(
            (e) => e.message,
            'message',
            contains('格式'),
          ),
        ),
      );
    });

    test('fetchOriginal rejects objects above the download cap before GET',
        () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final wrapped = await crypto.wrapKey(crypto.generateDek(), master);
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-dek': CryptoService.b64Encode(wrapped),
        }
        ..headContentLength = AppConstants.maxInMemoryDownloadBytes + 1024;
      final repo = _repo(crypto: crypto, master: master, s3: s3);

      await expectLater(
        repo.fetchOriginal(_media()),
        throwsA(
          isA<CloudMediaException>().having(
            (e) => e.message,
            'message',
            contains('过大'),
          ),
        ),
      );
      expect(s3.getCalls, 0);
    });

    test('fetchPreview returns null when there is no preview object', () async {
      final crypto = CryptoService();
      final master = crypto.generateMasterKey();
      final dioError = DioException(
        requestOptions: RequestOptions(path: '/bucket/preview'),
        response: Response<int>(
          requestOptions: RequestOptions(path: '/'),
          statusCode: 404,
        ),
      );
      final s3 = _FakeS3()
        ..headError = StorageException(
          message: 'Object not found',
          cause: dioError,
        );
      final repo = _repo(crypto: crypto, master: master, s3: s3);

      expect(
        await repo.fetchPreview(_media(), 'wrapped-dek'),
        isNull,
      );
    });
  });

  test('loadThumbnail caches video metadata from the thumbnail object',
      () async {
    final crypto = CryptoService();
    final master = crypto.generateMasterKey();
    final thumb = await _encryptedThumb(crypto, master);
    final s3 = _FakeS3()
      ..headResult = {
        ...thumb.head,
        'x-amz-meta-mimetype': 'video/quicktime',
        'x-amz-meta-isvideo': 'true',
      }
      ..getResult = thumb.body;
    final store = _FakeStore();
    final repo = _repo(crypto: crypto, master: master, s3: s3, store: store);

    await repo.loadThumbnail(_media());

    final record = store.savedRecords['abc']!;
    expect(record.isVideo, isTrue);
    expect(record.mimeType, 'video/quicktime');
  });

  test('loadThumbnail decrypts encrypted video metadata into the cache',
      () async {
    final crypto = CryptoService();
    final master = crypto.generateMasterKey();
    final thumb = await _encryptedThumb(crypto, master, versioned: true);
    final wrapped = CryptoService.b64Decode(thumb.head['x-amz-meta-dek']!);
    final unwrapped = await unwrapMediaDek(crypto, wrapped, master);
    final encMeta = await _encryptedMetadata(
      crypto,
      unwrapped.dek,
      const MediaMetadata(mimeType: 'video/quicktime', isVideo: true),
    );
    crypto.secureFree(unwrapped.dek);
    final s3 = _FakeS3()
      ..headResult = {
        'x-amz-meta-dek': thumb.head['x-amz-meta-dek']!,
        'x-amz-meta-encmeta': encMeta,
      }
      ..getResult = thumb.body;
    final store = _FakeStore();
    final repo = _repo(crypto: crypto, master: master, s3: s3, store: store);

    await repo.loadThumbnail(_media());

    final record = store.savedRecords['abc']!;
    expect(record.isVideo, isTrue);
    expect(record.mimeType, 'video/quicktime');
  });

  test('loadThumbnail ignores spoofed legacy headers with encmeta', () async {
    final crypto = CryptoService();
    final master = crypto.generateMasterKey();
    final thumb = await _encryptedThumb(crypto, master, versioned: true);
    final wrapped = CryptoService.b64Decode(thumb.head['x-amz-meta-dek']!);
    final unwrapped = await unwrapMediaDek(crypto, wrapped, master);
    final encMeta = await _encryptedMetadata(
      crypto,
      unwrapped.dek,
      const MediaMetadata(mimeType: 'image/jpeg', isVideo: false),
    );
    crypto.secureFree(unwrapped.dek);
    final s3 = _FakeS3()
      ..headResult = {
        'x-amz-meta-dek': thumb.head['x-amz-meta-dek']!,
        'x-amz-meta-encmeta': encMeta,
        'x-amz-meta-mimetype': 'video/quicktime',
        'x-amz-meta-isvideo': 'true',
      }
      ..getResult = thumb.body;
    final store = _FakeStore();
    final repo = _repo(crypto: crypto, master: master, s3: s3, store: store);

    await repo.loadThumbnail(_media());

    final record = store.savedRecords['abc']!;
    expect(record.isVideo, isFalse);
    expect(record.mimeType, 'image/jpeg');
  });

  test('loadThumbnail rejects tampered encrypted metadata', () async {
    final crypto = CryptoService();
    final master = crypto.generateMasterKey();
    final thumb = await _encryptedThumb(crypto, master, versioned: true);
    final s3 = _FakeS3()
      ..headResult = {
        'x-amz-meta-dek': thumb.head['x-amz-meta-dek']!,
        'x-amz-meta-encmeta': CryptoService.b64Encode(Uint8List(80)),
      }
      ..getResult = thumb.body;
    final repo = _repo(crypto: crypto, master: master, s3: s3);

    await expectLater(
      repo.loadThumbnail(_media()),
      throwsA(isA<CloudMediaException>()),
    );
  });

  test('loadThumbnail rejects stripped encmeta on a v2 thumbnail', () async {
    final crypto = CryptoService();
    final master = crypto.generateMasterKey();
    final thumb = await _encryptedThumb(crypto, master, versioned: true);

    for (final encMeta in <String?>[null, '   ']) {
      final s3 = _FakeS3()
        ..headResult = {
          'x-amz-meta-dek': thumb.head['x-amz-meta-dek']!,
          if (encMeta != null) 'x-amz-meta-encmeta': encMeta,
          'x-amz-meta-mimetype': 'video/quicktime',
          'x-amz-meta-isvideo': 'true',
        }
        ..getResult = thumb.body;
      final store = _FakeStore();
      final repo = _repo(crypto: crypto, master: master, s3: s3, store: store);

      await expectLater(
        repo.loadThumbnail(_media()),
        throwsA(
          isA<CloudMediaException>().having(
            (e) => e.message,
            'message',
            contains('缺少加密元数据'),
          ),
        ),
      );
      expect(store.savedRecords, isEmpty);
    }
  });

  test('listThumbnails merges cached video metadata into listed items',
      () async {
    final s3 = _FakeS3()
      ..listResult = const [
        S3Object(
          key: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
          size: 4,
          lastModified: '2026-03-07T12:00:00Z',
        ),
      ];
    final store = _FakeStore()
      ..savedRecords['abc'] = const ThumbnailRecord(
        fileId: 'abc',
        thumbnailKey: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
        mimeType: 'video/quicktime',
        isVideo: true,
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

    final items = await repo.listThumbnails();

    expect(items.single.isVideo, isTrue);
    expect(items.single.mimeType, 'video/quicktime');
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
