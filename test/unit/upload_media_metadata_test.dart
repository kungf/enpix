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
    adapter = FakeS3Adapter();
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
    final originalDek = crypto.generateDek();
    final wrapped = await crypto.wrapKey(originalDek, masterKey);
    final originalMeta = {
      'x-amz-meta-dek': CryptoService.b64Encode(wrapped),
      'x-amz-meta-mimetype': 'image/heic',
      'x-amz-meta-isvideo': 'false',
      'x-amz-meta-haspreview': 'true',
    };
    adapter
      ..queueResponse(const ScriptedResponse(200)) // objectExists original
      ..queueResponse(
        ScriptedResponse(200, headers: originalMeta), // HEAD original meta
      )
      ..queueResponse(const ScriptedResponse(404)) // HEAD thumb missing
      ..queueResponse(const ScriptedResponse(200)) // PUT thumb repair
      ..queueResponse(const ScriptedResponse(404)) // HEAD preview missing
      ..queueResponse(const ScriptedResponse(200)); // PUT preview repair

    final result = await uploader.upload(
      plaintext: _heic(),
      fileName: 'IMG_0001.HEIC',
      mimeType: 'image/heic',
      createdAt: DateTime(2026, 12, 27),
      masterKey: masterKey,
      thumbnailBytes: thumb,
      previewBytes: preview,
    );
    crypto.secureFree(originalDek);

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
      puts.where((r) => r.uri.path.contains('/files/')),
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
    adapter
      ..queueResponse(const ScriptedResponse(404)) // current prefix absent
      ..queueResponse(const ScriptedResponse(200)) // legacy original exists
      ..queueResponse(const ScriptedResponse(200)) // HEAD legacy metadata
      ..queueResponse(const ScriptedResponse(200)); // legacy thumb exists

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
    expect(adapter.requests.where((r) => r.method == 'PUT'), isEmpty);
  });

  test('remoteExists rejects when a missing preview cannot be regenerated',
      () async {
    final wrapped = await crypto.wrapKey(crypto.generateDek(), masterKey);
    adapter
      ..queueResponse(const ScriptedResponse(200)) // objectExists original
      ..queueResponse(
        ScriptedResponse(
          200,
          headers: {'x-amz-meta-dek': CryptoService.b64Encode(wrapped)},
        ),
      )
      ..queueResponse(const ScriptedResponse(200)) // HEAD thumb exists
      ..queueResponse(const ScriptedResponse(404)); // HEAD preview missing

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
  });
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
