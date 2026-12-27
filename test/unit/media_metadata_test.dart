import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/crypto/media_metadata.dart';

void main() {
  final crypto = CryptoService();
  final codec = MediaMetadataCodec(crypto);
  late Uint8List dek;

  setUp(() {
    dek = crypto.generateDek();
  });

  tearDown(() {
    crypto.secureFree(dek);
  });

  test('round-trips original metadata and keeps names out of ciphertext',
      () async {
    const metadata = MediaMetadata(
      fileName: 'secret.heic',
      mimeType: 'image/heic',
      isVideo: false,
      hasPreview: true,
    );

    final encoded = await codec.encryptToBase64(metadata, dek);

    expect(encoded, isNot(contains('secret')));
    expect(encoded, isNot(contains('image/heic')));
    final decoded = await codec.decryptFromBase64(encoded, dek);
    expect(decoded.fileName, 'secret.heic');
    expect(decoded.mimeType, 'image/heic');
    expect(decoded.isVideo, isFalse);
    expect(decoded.hasPreview, isTrue);
  });

  test('round-trips video thumbnail metadata without a filename', () async {
    const metadata = MediaMetadata(
      mimeType: 'video/quicktime',
      isVideo: true,
    );

    final encoded = await codec.encryptToBase64(metadata, dek);
    final decoded = await codec.decryptFromBase64(encoded, dek);

    expect(decoded.fileName, isNull);
    expect(decoded.mimeType, 'video/quicktime');
    expect(decoded.isVideo, isTrue);
    expect(decoded.hasPreview, isFalse);
  });

  test('rejects decryption with a different DEK', () async {
    final encoded = await codec.encryptToBase64(
      const MediaMetadata(fileName: 'private.jpg'),
      dek,
    );
    final wrongDek = crypto.generateDek();
    addTearDown(() => crypto.secureFree(wrongDek));

    await expectLater(
      codec.decryptFromBase64(encoded, wrongDek),
      throwsA(anything),
    );
  });

  test('rejects tampered ciphertext', () async {
    final encoded = await codec.encryptToBase64(
      const MediaMetadata(fileName: 'private.jpg'),
      dek,
    );
    final raw = CryptoService.b64Decode(encoded);
    raw[raw.length - 1] ^= 0x01;

    await expectLater(
      codec.decryptFromBase64(CryptoService.b64Encode(raw), dek),
      throwsA(anything),
    );
  });

  test('rejects invalid base64 metadata', () async {
    await expectLater(
      codec.decryptFromBase64('not valid base64 !!!', dek),
      throwsA(isA<FormatException>()),
    );
  });

  test('rejects malformed JSON and unsupported schema versions', () async {
    Future<Uint8List> encryptRaw(String text) => crypto.encrypt(
          Uint8List.fromList(utf8.encode(text)),
          dek,
          crypto.generateNonce(),
        );

    await expectLater(
      codec.decrypt(await encryptRaw('{"v":2}'), dek),
      throwsA(isA<FormatException>()),
    );
    await expectLater(
      codec.decrypt(await encryptRaw('"not an object"'), dek),
      throwsA(isA<FormatException>()),
    );
    await expectLater(
      codec.decrypt(await encryptRaw('{"v":1,"filename":123}'), dek),
      throwsA(isA<FormatException>()),
    );
    await expectLater(
      codec.decrypt(await encryptRaw('not json'), dek),
      throwsA(isA<FormatException>()),
    );
  });

  test('rejects oversized metadata plaintext on decrypt', () async {
    final huge = Uint8List.fromList(
      utf8.encode('{"v":1,"filename":"${'a' * 5000}"}'),
    );
    final encrypted = await crypto.encrypt(huge, dek, crypto.generateNonce());

    await expectLater(
      codec.decrypt(encrypted, dek),
      throwsA(isA<FormatException>()),
    );
  });

  test('rejects overlong fields and oversized payload on encrypt', () async {
    await expectLater(
      codec.encryptToBase64(
        MediaMetadata(fileName: 'a' * 129),
        dek,
      ),
      throwsA(isA<FormatException>()),
    );
    await expectLater(
      codec.encryptToBase64(
        const MediaMetadata(
          mimeType:
              'image/very-long-mime-type-that-exceeds-sixty-four-characters-limit-x',
        ),
        dek,
      ),
      throwsA(isA<FormatException>()),
    );
    await expectLater(
      codec.encryptToBase64(
        MediaMetadata(
          fileName: '\u0000' * 128,
          mimeType: '\u0000' * 64,
        ),
        dek,
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('uses a fresh nonce for every encryption', () async {
    const metadata = MediaMetadata(fileName: 'same.jpg');

    final first = await codec.encryptToBase64(metadata, dek);
    final second = await codec.encryptToBase64(metadata, dek);

    expect(first, isNot(second));
    expect((await codec.decryptFromBase64(first, dek)).fileName, 'same.jpg');
    expect((await codec.decryptFromBase64(second, dek)).fileName, 'same.jpg');
  });

  test('rejects overlong fields through fromJson', () {
    expect(
      () => MediaMetadata.fromJson({
        'v': 1,
        'filename': 'a' * 600,
      }),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => MediaMetadata.fromJson({
        'v': 1,
        'mimetype': 'x' * 200,
      }),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => MediaMetadata.fromJson({
        'v': 1,
        'isvideo': 'true',
      }),
      throwsA(isA<FormatException>()),
    );
  });
}
