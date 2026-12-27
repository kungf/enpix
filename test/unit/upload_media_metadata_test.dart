import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/crypto/media_key_envelope.dart';
import 'package:enpix/services/crypto/media_metadata.dart';
import 'package:enpix/services/storage/s3_service.dart';
import 'package:enpix/services/upload/upload_service.dart';

import '../helpers/fake_s3_adapter.dart';

Uint8List _jpeg() {
  final image = img.Image(width: 8, height: 8);
  img.fill(image, color: img.ColorRgb8(10, 20, 30));
  return Uint8List.fromList(img.encodeJpg(image));
}

Uint8List _heic() => Uint8List.fromList([
      ...List<int>.filled(4, 0),
      ...ascii.encode('ftyp'),
      ...ascii.encode('heic'),
      ...List<int>.filled(16, 0),
    ]);

void main() {
  late FakeS3Adapter adapter;
  late S3Service s3;
  late UploadService uploader;
  final crypto = CryptoService();
  final masterKey = crypto.generateMasterKey();

  setUp(() {
    adapter = FakeS3Adapter()..captureObjects = true;
    final dio = Dio(BaseOptions(baseUrl: 'https://s3.example.com'));
    dio.httpClientAdapter = adapter;
    s3 = S3Service(dio: dio);
    s3.configure(
      const StorageConfig(
        endpointUrl: 'https://s3.example.com',
        bucketName: 'bucket',
        region: 'us-east-1',
        accessKey: 'AK',
        secretKey: 'SK',
        updatedAt: 0,
      ),
    );
    uploader = UploadService(CryptoService(), s3);
  });

  test('uploads preview before original with hash metadata and octet-stream',
      () async {
    final thumb = Uint8List.fromList([0xFF, 0xD8, 0xFF, 1]);
    final preview = Uint8List.fromList([0xFF, 0xD8, 0xFF, 2]);
    final previewHash = CryptoService.b64Encode(await crypto.hash(preview));
    adapter
      ..queueResponse(const ScriptedResponse(404)) // HEAD original
      ..queueResponse(const ScriptedResponse(200)) // PUT preview
      ..queueResponse(const ScriptedResponse(200)) // PUT original
      ..queueResponse(const ScriptedResponse(200)); // PUT thumbnail

    final result = await uploader.upload(
      plaintext: _heic(),
      fileName: 'IMG_0001.HEIC',
      mimeType: 'image/heic',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
      thumbnailBytes: thumb,
      previewBytes: preview,
    );

    expect(result.success, isTrue);
    expect(result.thumbData, thumb);

    final gets = adapter.requests.where((r) => r.method == 'GET').toList();
    expect(gets, hasLength(3));
    expect(gets[0].uri.path, contains('/previews/'));
    expect(gets[1].uri.path, contains('/files/'));
    expect(gets[2].uri.path, endsWith('_thumb.enc'));

    final puts = adapter.requests.where((r) => r.method == 'PUT').toList();
    expect(puts, hasLength(3));

    final previewPut = puts[0];
    expect(previewPut.uri.path, contains('/previews/'));
    expect(previewPut.uri.path, endsWith('_preview.enc'));
    // Preview reuses the original DEK; no separate wrapped key is stored.
    expect(previewPut.headers['x-amz-meta-dek'], isNull);
    expect(previewPut.headers['x-amz-meta-nonce'], isNull);
    expect(previewPut.headers['x-amz-meta-hash'], previewHash);
    expect(previewPut.headers['x-amz-meta-encmeta'], isNull);
    expect(previewPut.headers['Content-Type'], 'application/octet-stream');

    final original = puts[1];
    expect(original.uri.path, endsWith('.enc'));
    expect(original.uri.path, isNot(contains('/previews/')));
    expect(original.headers['x-amz-meta-filename'], isNull);
    expect(original.headers['x-amz-meta-mimetype'], isNull);
    expect(original.headers['x-amz-meta-isvideo'], isNull);
    expect(original.headers['x-amz-meta-haspreview'], isNull);
    expect(original.headers['x-amz-meta-encmeta'], isNotNull);
    expect(original.headers['Content-Type'], 'application/octet-stream');
    final originalMeta = await _decryptMetaFromHeaders(
      original.headers,
      masterKey,
    );
    expect(originalMeta.fileName, 'IMG_0001.HEIC');
    expect(originalMeta.mimeType, 'image/heic');
    expect(originalMeta.isVideo, isFalse);
    expect(originalMeta.hasPreview, isTrue);

    final thumbPut = puts[2];
    expect(thumbPut.uri.path, contains('/thumbs/'));
    expect(thumbPut.headers['x-amz-meta-filename'], isNull);
    expect(thumbPut.headers['x-amz-meta-mimetype'], isNull);
    expect(thumbPut.headers['x-amz-meta-isvideo'], isNull);
    expect(thumbPut.headers['x-amz-meta-encmeta'], isNotNull);
    expect(thumbPut.headers['Content-Type'], 'application/octet-stream');
    final thumbMeta = await _decryptMetaFromHeaders(
      thumbPut.headers,
      masterKey,
    );
    expect(thumbMeta.mimeType, 'image/heic');
    expect(thumbMeta.isVideo, isFalse);
  });

  test('uploads video thumbnails and marks the object as video', () async {
    final thumb = Uint8List.fromList([0xFF, 0xD8, 0xFF, 3]);
    adapter
      ..queueResponse(const ScriptedResponse(404))
      ..queueResponse(const ScriptedResponse(200))
      ..queueResponse(const ScriptedResponse(200));

    final result = await uploader.upload(
      plaintext: Uint8List.fromList([9, 8, 7]),
      fileName: 'clip.MOV',
      mimeType: 'video/quicktime',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
      thumbnailBytes: thumb,
      isVideo: true,
    );

    expect(result.success, isTrue);
    expect(result.thumbData, thumb);

    final puts = adapter.requests.where((r) => r.method == 'PUT').toList();
    expect(puts, hasLength(2)); // original + thumbnail, no preview
    expect(puts[0].headers['x-amz-meta-filename'], isNull);
    expect(puts[0].headers['x-amz-meta-mimetype'], isNull);
    expect(puts[0].headers['x-amz-meta-isvideo'], isNull);
    expect(puts[0].headers['x-amz-meta-haspreview'], isNull);
    expect(puts[0].headers['Content-Type'], 'application/octet-stream');
    final originalMeta = await _decryptMetaFromHeaders(
      puts[0].headers,
      masterKey,
    );
    expect(originalMeta.fileName, 'clip.MOV');
    expect(originalMeta.mimeType, 'video/quicktime');
    expect(originalMeta.isVideo, isTrue);
    expect(originalMeta.hasPreview, isFalse);
    expect(puts[1].uri.path, endsWith('_thumb.enc'));
    expect(puts[1].headers['x-amz-meta-mimetype'], isNull);
    expect(puts[1].headers['x-amz-meta-isvideo'], isNull);
    final thumbMeta = await _decryptMetaFromHeaders(
      puts[1].headers,
      masterKey,
    );
    expect(thumbMeta.mimeType, 'video/quicktime');
    expect(thumbMeta.isVideo, isTrue);
  });

  test('falls back to local JPEG decoding when no thumbnail bytes are given',
      () async {
    adapter
      ..queueResponse(const ScriptedResponse(404))
      ..queueResponse(const ScriptedResponse(200))
      ..queueResponse(const ScriptedResponse(200));

    final result = await uploader.upload(
      plaintext: _jpeg(),
      fileName: 'photo.jpg',
      mimeType: 'image/jpeg',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
    );

    expect(result.success, isTrue);
    expect(result.thumbData, isNotNull);
    expect(
      adapter.requests.where((r) => r.method == 'PUT').length,
      2,
    ); // original + thumbnail
  });

  test('fails the upload when the preview PUT fails (not silent success)',
      () async {
    adapter
      ..queueResponse(const ScriptedResponse(404)) // HEAD
      ..queueResponse(const ScriptedResponse(400)); // preview PUT (no retry)

    final result = await uploader.upload(
      plaintext: _heic(),
      fileName: 'IMG_0001.HEIC',
      mimeType: 'image/heic',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
      thumbnailBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 1]),
      previewBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 2]),
    );

    expect(result.success, isFalse);
    expect(result.error, contains('预览'));
    final puts = adapter.requests.where((r) => r.method == 'PUT').toList();
    expect(puts, hasLength(1)); // original was never written
    expect(puts.single.uri.path, contains('/previews/'));
  });

  test('fails the upload when the thumbnail PUT fails', () async {
    final thumb = Uint8List.fromList([0xFF, 0xD8, 0xFF, 3]);
    adapter
      ..queueResponse(const ScriptedResponse(404)) // HEAD
      ..queueResponse(const ScriptedResponse(200)) // original PUT
      ..queueResponse(const ScriptedResponse(400)); // thumbnail PUT

    final result = await uploader.upload(
      plaintext: Uint8List.fromList([9, 8, 7]),
      fileName: 'clip.MOV',
      mimeType: 'video/quicktime',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
      thumbnailBytes: thumb,
      isVideo: true,
    );

    expect(result.success, isFalse);
    expect(result.error, contains('缩略图'));
  });

  test('rejects a video without thumbnail bytes before uploading', () async {
    adapter.queueResponse(const ScriptedResponse(404));

    final result = await uploader.upload(
      plaintext: Uint8List.fromList([9, 8, 7]),
      fileName: 'clip.MOV',
      mimeType: 'video/quicktime',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
      isVideo: true,
    );

    expect(result.success, isFalse);
    expect(result.error, contains('缩略图'));
    expect(adapter.requests.where((r) => r.method == 'PUT'), isEmpty);
  });

  test('rejects invalid metadata before uploading any object', () async {
    adapter.queueResponse(const ScriptedResponse(404)); // HEAD only

    final result = await uploader.upload(
      plaintext: _jpeg(),
      fileName: 'a' * 200,
      mimeType: 'image/jpeg',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
    );

    expect(result.success, isFalse);
    expect(result.error, contains('元数据'));
    expect(adapter.requests.where((r) => r.method == 'PUT'), isEmpty);
  });

  test('rejects a HEIC upload without preview bytes before uploading',
      () async {
    adapter.queueResponse(const ScriptedResponse(404));

    final result = await uploader.upload(
      plaintext: _heic(),
      fileName: 'IMG_0001.HEIC',
      mimeType: 'image/heic',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
      thumbnailBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 1]),
    );

    expect(result.success, isFalse);
    expect(result.error, contains('预览'));
    expect(adapter.requests.where((r) => r.method == 'PUT'), isEmpty);
  });

  test('remoteExists repairs missing thumbnail and preview using original DEK',
      () async {
    final thumb = Uint8List.fromList([0xFF, 0xD8, 0xFF, 1]);
    final preview = Uint8List.fromList([0xFF, 0xD8, 0xFF, 2]);
    final previewHash = CryptoService.b64Encode(await crypto.hash(preview));
    final plaintext = _heic();
    final existing = await _makeExistingObject(
      plaintext: plaintext,
      masterKey: masterKey,
      crypto: crypto,
    );
    final originalMeta = {
      ...existing.headers,
      'x-amz-meta-mimetype': 'image/heic',
      'x-amz-meta-isvideo': 'false',
      'x-amz-meta-haspreview': 'true',
    };
    adapter
      ..queueResponse(const ScriptedResponse(200)) // objectExists original
      ..queueResponse(
        ScriptedResponse(200, headers: originalMeta), // HEAD original meta
      )
      ..queueResponse(
        ScriptedResponse(200, bodyBytes: existing.encrypted),
      ) // GET original validation
      ..queueResponse(const ScriptedResponse(200)) // PUT thumb
      ..queueResponse(const ScriptedResponse(200)); // PUT preview

    final result = await uploader.upload(
      plaintext: plaintext,
      fileName: 'IMG_0001.HEIC',
      mimeType: 'image/heic',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
      thumbnailBytes: thumb,
      previewBytes: preview,
    );

    expect(result.success, isTrue);
    expect(result.remoteExists, isTrue);
    expect(result.thumbData, thumb);

    final puts = adapter.requests.where((r) => r.method == 'PUT').toList();
    expect(puts, hasLength(2));
    expect(puts[0].uri.path, endsWith('_thumb.enc'));
    expect(puts[0].headers['x-amz-meta-mimetype'], isNull);
    expect(puts[0].headers['x-amz-meta-isvideo'], isNull);
    expect(puts[0].headers['x-amz-meta-encmeta'], isNotNull);
    final repairedThumbMeta = await _decryptMetaFromHeaders(
      puts[0].headers,
      masterKey,
    );
    expect(repairedThumbMeta.mimeType, 'image/heic');
    expect(repairedThumbMeta.isVideo, isFalse);
    final thumbDecrypted = await _decryptWithWrapped(
      puts[0].body,
      puts[0].headers['x-amz-meta-dek'] as String,
      masterKey,
    );
    expect(thumbDecrypted, thumb);

    expect(puts[1].uri.path, endsWith('_preview.enc'));
    expect(puts[1].headers['x-amz-meta-hash'], previewHash);
    final previewDecrypted = await _decryptWithWrapped(
      puts[1].body,
      originalMeta['x-amz-meta-dek']!,
      masterKey,
    );
    expect(previewDecrypted, preview);
    // Original object itself is never re-uploaded.
    expect(
      puts.where((r) => Uri.decodeFull(r.uri.path).contains('/files/')),
      isEmpty,
    );
  });

  test('finds an existing object under a legacy device prefix', () async {
    final jpeg = _jpeg();
    final thumb = Uint8List.fromList([0xFF, 0xD8, 0xFF, 1]);
    const legacyDevice = 'wyang-iphone8';
    const newDevice = '3f0c2a4e-9b1d-4c7a-8e2f-1234567890ab';
    s3
      ..setDeviceId(newDevice)
      ..setLegacyDeviceIds([legacyDevice]);
    final date = DateTime(2026, 12, 27);
    final hash = CryptoService.b64Encode(await crypto.hash(jpeg));
    final legacyKey =
        S3Service.generateKey('', hash, date, deviceId: legacyDevice);
    final legacyThumbKey =
        S3Service.generateThumbKey('', hash, date, deviceId: legacyDevice);
    final existing = await _makeExistingObject(
      plaintext: jpeg,
      masterKey: masterKey,
      crypto: crypto,
    );
    adapter
      ..queueResponse(const ScriptedResponse(404)) // current prefix absent
      ..queueResponse(const ScriptedResponse(200)) // legacy original exists
      ..queueResponse(
        ScriptedResponse(200, headers: existing.headers),
      ) // HEAD legacy metadata
      ..queueResponse(
        ScriptedResponse(200, bodyBytes: existing.encrypted),
      ) // GET original validation
      ..queueResponse(const ScriptedResponse(200)); // PUT verified thumb

    final result = await uploader.upload(
      plaintext: jpeg,
      fileName: 'photo.jpg',
      mimeType: 'image/jpeg',
      createdAt: date,
      masterKey: masterKey,
      thumbnailBytes: thumb,
    );

    expect(result.success, isTrue);
    expect(result.remoteExists, isTrue);
    expect(result.s3Key, legacyKey);
    expect(result.thumbnailKey, legacyThumbKey);
    final puts = adapter.requests.where((r) => r.method == 'PUT').toList();
    expect(puts, hasLength(1));
    expect(
      Uri.decodeFull(puts.single.uri.path),
      endsWith(legacyThumbKey),
    );
  });

  test('remoteExists rejects when a missing preview cannot be regenerated',
      () async {
    final plaintext = _heic();
    final existing = await _makeExistingObject(
      plaintext: plaintext,
      masterKey: masterKey,
      crypto: crypto,
    );
    adapter
      ..queueResponse(const ScriptedResponse(200)) // objectExists original
      ..queueResponse(
        ScriptedResponse(200, headers: existing.headers),
      ) // HEAD original metadata
      ..queueResponse(
        ScriptedResponse(200, bodyBytes: existing.encrypted),
      ); // GET original validation

    final result = await uploader.upload(
      plaintext: plaintext,
      fileName: 'IMG_0001.HEIC',
      mimeType: 'image/heic',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
      thumbnailBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 1]),
    );

    expect(result.success, isFalse);
    expect(result.error, contains('预览'));
    expect(adapter.requests.where((r) => r.method == 'PUT'), isEmpty);
  });

  group('upload verification', () {
    final thumb = Uint8List.fromList([0xFF, 0xD8, 0xFF, 7]);
    final video = Uint8List.fromList([1, 2, 3, 4, 5]);

    Future<UploadResult> uploadVideo() => uploader.upload(
          plaintext: video,
          fileName: 'clip.MOV',
          mimeType: 'video/quicktime',
          createdAt: DateTime(2026, 12, 27),
          masterKey: masterKey,
          thumbnailBytes: thumb,
          isVideo: true,
        );

    test('verifies original and thumbnail with HEAD and readback hash',
        () async {
      adapter
        ..queueResponse(const ScriptedResponse(404))
        ..queueResponse(const ScriptedResponse(200))
        ..queueResponse(const ScriptedResponse(200));

      final result = await uploadVideo();

      expect(result.success, isTrue);
      final gets = adapter.requests
          .where((r) => r.method == 'GET')
          .map((r) => Uri.decodeFull(r.uri.path));
      expect(
        gets,
        [
          endsWith(result.s3Key!),
          endsWith(result.thumbnailKey!),
        ],
      );
    });

    test('rejects a 200 upload whose stored bytes are corrupted', () async {
      adapter
        ..queueResponse(const ScriptedResponse(404))
        ..queueResponse(const ScriptedResponse(200))
        ..queueResponse(const ScriptedResponse(200));
      var corrupted = false;
      adapter.onRequest = (request, objects) {
        if (corrupted || request.method != 'HEAD') return;
        final originals =
            objects.values.where((o) => o.key.contains('/files/')).toList();
        if (originals.isEmpty) return;
        corrupted = true;
        final bytes = Uint8List.fromList(originals.single.bytes);
        bytes[bytes.length - 1] ^= 0xFF;
        originals.single.bytes = bytes;
      };

      final result = await uploadVideo();

      expect(corrupted, isTrue);
      expect(result.success, isFalse);
      expect(result.error, contains('校验'));
      // Cleanup removes every object written by the failed attempt.
      expect(adapter.objects, isEmpty);
    });

    test('rejects a 200 upload whose stored object is truncated', () async {
      adapter
        ..queueResponse(const ScriptedResponse(404))
        ..queueResponse(const ScriptedResponse(200))
        ..queueResponse(const ScriptedResponse(200));
      var truncated = false;
      adapter.onRequest = (request, objects) {
        if (truncated || request.method != 'HEAD') return;
        final originals =
            objects.values.where((o) => o.key.contains('/files/')).toList();
        if (originals.isEmpty) return;
        truncated = true;
        final bytes = originals.single.bytes;
        originals.single.bytes = Uint8List.fromList(bytes.sublist(0, 3));
      };

      final result = await uploadVideo();

      expect(truncated, isTrue);
      expect(result.success, isFalse);
      expect(result.error, contains('校验'));
    });

    test('rejects an object missing encrypted metadata', () async {
      adapter
        ..queueResponse(const ScriptedResponse(404))
        ..queueResponse(const ScriptedResponse(200))
        ..queueResponse(const ScriptedResponse(200));
      var stripped = false;
      adapter.onRequest = (request, objects) {
        if (stripped || request.method != 'HEAD') return;
        final originals =
            objects.values.where((o) => o.key.contains('/files/')).toList();
        if (originals.isEmpty) return;
        stripped = true;
        originals.single.metadata.remove('x-amz-meta-encmeta');
      };

      final result = await uploadVideo();

      expect(stripped, isTrue);
      expect(result.success, isFalse);
      expect(result.error, contains('校验'));
    });

    test('detects a corrupt existing object and re-uploads it fresh', () async {
      final first = await uploadVideo();
      expect(first.success, isTrue);
      expect(first.remoteExists, isFalse);

      final original =
          adapter.objects.values.singleWhere((o) => o.key.contains('/files/'));
      original.bytes = Uint8List.fromList(
        original.bytes.sublist(0, original.bytes.length - 1),
      );

      final second = await uploadVideo();

      expect(second.success, isTrue);
      expect(second.remoteExists, isFalse);
      expect(
        adapter.objects.values
            .singleWhere((o) => o.key.contains('/files/'))
            .bytes
            .length,
        video.length + 40,
      );
    });

    test('re-uploads an existing v2 object missing encrypted metadata',
        () async {
      final first = await uploadVideo();
      expect(first.success, isTrue);

      final original =
          adapter.objects.values.singleWhere((o) => o.key.contains('/files/'));
      original.metadata.remove('x-amz-meta-encmeta');

      final second = await uploadVideo();

      expect(second.success, isTrue);
      expect(second.remoteExists, isFalse);
      expect(
        adapter.objects.values
            .singleWhere((o) => o.key.contains('/files/'))
            .metadata['x-amz-meta-encmeta'],
        isNotNull,
      );
    });

    test('retries a missing thumbnail on the next upload and verifies it',
        () async {
      adapter
        ..queueResponse(const ScriptedResponse(404))
        ..queueResponse(const ScriptedResponse(200))
        ..queueResponse(const ScriptedResponse(400)); // thumbnail PUT fails

      final first = await uploadVideo();
      expect(first.success, isFalse);
      expect(first.error, contains('缩略图'));
      expect(
        adapter.objects.values.where((o) => o.key.contains('/thumbs/')),
        isEmpty,
      );
      // The partial original is cleaned up so a retry starts fresh.
      expect(adapter.objects, isEmpty);

      final second = await uploadVideo();

      expect(second.success, isTrue);
      expect(second.remoteExists, isFalse);
      expect(
        adapter.objects.values.where((o) => o.key.contains('/thumbs/')),
        hasLength(1),
      );
      expect(
        adapter.requests.where(
          (r) =>
              r.method == 'GET' &&
              Uri.decodeFull(r.uri.path).endsWith(second.thumbnailKey!),
        ),
        hasLength(1),
      );
    });

    test('detects a same-length bit flip in an existing object', () async {
      final first = await uploadVideo();
      expect(first.success, isTrue);

      final original =
          adapter.objects.values.singleWhere((o) => o.key.contains('/files/'));
      final corrupted = Uint8List.fromList(original.bytes);
      corrupted[corrupted.length - 1] ^= 0xFF;
      original.bytes = corrupted;

      final second = await uploadVideo();

      expect(second.success, isTrue);
      expect(second.remoteExists, isFalse);
    });

    test('rejects a corrupt encrypted metadata field and re-uploads', () async {
      final first = await uploadVideo();
      expect(first.success, isTrue);

      final original =
          adapter.objects.values.singleWhere((o) => o.key.contains('/files/'));
      original.metadata['x-amz-meta-encmeta'] = 'AAAA';

      final second = await uploadVideo();

      expect(second.success, isTrue);
      expect(second.remoteExists, isFalse);
    });

    test('rejects legacy-DEK downgrade replay and re-uploads fresh', () async {
      final first = await uploadVideo();
      expect(first.success, isTrue);

      final original =
          adapter.objects.values.singleWhere((o) => o.key.contains('/files/'));
      final legacyDek = crypto.generateDek();
      final legacyWrapped = await crypto.wrapKey(legacyDek, masterKey);
      crypto.secureFree(legacyDek);
      original.metadata['x-amz-meta-dek'] =
          CryptoService.b64Encode(legacyWrapped);
      original.metadata.remove('x-amz-meta-encmeta');

      final second = await uploadVideo();

      expect(second.success, isTrue);
      expect(second.remoteExists, isFalse);
      expect(
        adapter.objects.values
            .singleWhere((o) => o.key.contains('/files/'))
            .metadata['x-amz-meta-encmeta'],
        isNotNull,
      );
    });

    test('does not overwrite an object whose wrapped DEK cannot open',
        () async {
      final first = await uploadVideo();
      expect(first.success, isTrue);

      const secretMetadata = 'not-base64-secret-dek-value';
      final original =
          adapter.objects.values.singleWhere((o) => o.key.contains('/files/'));
      original.metadata['x-amz-meta-dek'] = secretMetadata;

      final second = await uploadVideo();

      expect(second.success, isFalse);
      expect(second.error, isNotNull);
      expect(second.error, isNot(contains(secretMetadata)));
      expect(
        adapter.objects.values
            .singleWhere((o) => o.key.contains('/files/'))
            .metadata['x-amz-meta-dek'],
        secretMetadata,
      );
    });

    test('serializes concurrent uploads of identical content', () async {
      final results = await Future.wait([uploadVideo(), uploadVideo()]);

      expect(results.every((r) => r.success), isTrue);
      expect(results.where((r) => r.remoteExists), hasLength(1));
      expect(
        adapter.requests.where(
          (r) =>
              r.method == 'PUT' &&
              Uri.decodeFull(r.uri.path).contains('/files/'),
        ),
        hasLength(1),
      );
    });

    test('retries a mid-stream readback error', () async {
      adapter.failNextGetBodyOnce = true;

      final result = await uploadVideo();

      expect(result.success, isTrue);
      expect(
        adapter.requests.where(
          (r) =>
              r.method == 'GET' &&
              Uri.decodeFull(r.uri.path).contains('/files/'),
        ),
        hasLength(2),
      );
    });

    test('accepts HEAD without Content-Length when readback matches', () async {
      adapter.omitHeadContentLength = true;

      final result = await uploadVideo();

      expect(result.success, isTrue);
    });

    test('aborts promptly and cleans up when cancelled during verification',
        () async {
      final future = uploader.upload(
        plaintext: video,
        fileName: 'clip.MOV',
        mimeType: 'video/quicktime',
        createdAt: DateTime(2026, 12, 27),
        masterKey: masterKey,
        thumbnailBytes: thumb,
        isVideo: true,
        isCancelled: () => adapter.requests.any(
          (r) =>
              r.method == 'GET' &&
              Uri.decodeFull(r.uri.path).contains('/files/'),
        ),
      );

      await expectLater(future, throwsA(isA<UploadCancelledException>()));
      expect(adapter.objects, isEmpty);
    });
  });
}

Future<({Map<String, String> headers, Uint8List encrypted})>
    _makeExistingObject({
  required Uint8List plaintext,
  required Uint8List masterKey,
  required CryptoService crypto,
  bool versioned = false,
}) async {
  final dek = crypto.generateDek();
  final nonce = crypto.generateNonce();
  final encrypted = await crypto.encrypt(plaintext, dek, nonce);
  final hashHex = CryptoService.b64Encode(await crypto.hash(plaintext));
  final wrapped = versioned
      ? await wrapMediaDek(crypto, dek, masterKey)
      : await crypto.wrapKey(dek, masterKey);
  String? encmeta;
  if (versioned) {
    encmeta = await MediaMetadataCodec(crypto).encryptToBase64(
      const MediaMetadata(
        fileName: 'existing.jpg',
        mimeType: 'image/jpeg',
        isVideo: false,
      ),
      dek,
    );
  }
  crypto.secureFree(dek);
  return (
    headers: {
      'x-amz-meta-dek': CryptoService.b64Encode(wrapped),
      'x-amz-meta-nonce': CryptoService.b64Encode(nonce),
      'x-amz-meta-hash': hashHex,
      'content-length': '${encrypted.length}',
      if (encmeta != null) 'x-amz-meta-encmeta': encmeta,
    },
    encrypted: encrypted,
  );
}

Future<MediaMetadata> _decryptMetaFromHeaders(
  Map<String, dynamic> headers,
  Uint8List masterKey,
) async {
  final crypto = CryptoService();
  final wrappedDek = headers['x-amz-meta-dek'] as String;
  final encoded = headers['x-amz-meta-encmeta'] as String;
  final unwrapped = await unwrapMediaDekFromBase64(
    crypto,
    wrappedDek,
    masterKey,
  );
  try {
    return await MediaMetadataCodec(crypto).decryptFromBase64(
      encoded,
      unwrapped.dek,
    );
  } finally {
    crypto.secureFree(unwrapped.dek);
  }
}

Future<Uint8List> _decryptWithWrapped(
  Uint8List encrypted,
  String wrappedB64,
  Uint8List masterKey,
) async {
  final crypto = CryptoService();
  final unwrapped = await unwrapMediaDekFromBase64(
    crypto,
    wrappedB64,
    masterKey,
  );
  try {
    return await crypto.decrypt(encrypted, unwrapped.dek);
  } finally {
    crypto.secureFree(unwrapped.dek);
  }
}
