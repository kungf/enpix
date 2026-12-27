/// On-device E2E for T3 upload verification: upload to a real S3-compatible
/// endpoint (MinIO), corrupt the stored ciphertext while keeping its size and
/// metadata, and confirm the next upload detects it and replaces it.
///
/// Run:
///   flutter test integration_test/upload_verification_device_test.dart \
///     -d `<device-id>` \
///     --dart-define=S3_ACCESS_KEY=minioadmin \
///     --dart-define=S3_SECRET_KEY=minioadmin
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/storage/s3_service.dart';
import 'package:enpix/services/upload/upload_service.dart';

const String _endpoint = String.fromEnvironment(
  'S3_ENDPOINT',
  defaultValue: 'http://localhost:9000',
);
const String _bucket = String.fromEnvironment(
  'S3_BUCKET',
  defaultValue: 'enpix-test',
);
const String _accessKey = String.fromEnvironment('S3_ACCESS_KEY');
const String _secretKey = String.fromEnvironment('S3_SECRET_KEY');
const String _region = String.fromEnvironment(
  'S3_REGION',
  defaultValue: 'us-east-1',
);

Uint8List _sampleJpeg() {
  final image = img.Image(width: 64, height: 48);
  for (var y = 0; y < image.height; y++) {
    for (var x = 0; x < image.width; x++) {
      image.setPixelRgb(
        x,
        y,
        (x * 7 + y) & 0xFF,
        (y * 5) & 0xFF,
        (x ^ y) & 0xFF,
      );
    }
  }
  return Uint8List.fromList(img.encodeJpg(image));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('upload verification detects and repairs a corrupted object',
      (tester) async {
    expect(_accessKey, isNotEmpty, reason: 'pass --dart-define=S3_ACCESS_KEY');
    expect(_secretKey, isNotEmpty, reason: 'pass --dart-define=S3_SECRET_KEY');

    final plaintext = _sampleJpeg();
    final s3 = S3Service()
      ..configure(
        StorageConfig(
          endpointUrl: _endpoint,
          bucketName: _bucket,
          region: _region,
          accessKey: _accessKey,
          secretKey: _secretKey,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        ),
        deviceId: 'itest-t3',
      );
    final crypto = CryptoService();
    final masterKey = crypto.generateMasterKey();
    final uploader = UploadService(crypto, s3);
    final keysToDelete = <String>{};

    try {
      final first = await uploader.upload(
        plaintext: plaintext,
        fileName: 'verify.jpg',
        mimeType: 'image/jpeg',
        createdAt: DateTime(2026, 12, 27),
        masterKey: masterKey,
      );
      expect(first.success, isTrue, reason: first.error);
      final fileKey = first.s3Key!;
      final thumbKey = first.thumbnailKey!;
      keysToDelete
        ..add(fileKey)
        ..add(thumbKey);
      final head = await s3.headObjectInfo(fileKey);
      expect(head.metadata['x-amz-meta-hash'], first.fileHash);

      // Corrupt the last ciphertext byte (Poly1305 tag) without changing the
      // object size or metadata — HEAD alone would still look valid.
      final stored = await s3.getObject(fileKey);
      final corrupt = Uint8List.fromList(stored);
      corrupt[corrupt.length - 1] ^= 0xFF;
      final metadata = <String, String>{
        for (final entry in head.metadata.entries)
          if (entry.key.startsWith('x-amz-meta-'))
            entry.key.substring('x-amz-meta-'.length): entry.value,
      };
      await s3.putObject(
        fileKey,
        corrupt,
        metadata: metadata,
        contentType: 'application/octet-stream',
      );

      final repaired = await uploader.upload(
        plaintext: plaintext,
        fileName: 'verify.jpg',
        mimeType: 'image/jpeg',
        createdAt: DateTime(2026, 12, 27),
        masterKey: masterKey,
      );
      expect(repaired.success, isTrue, reason: repaired.error);
      expect(
        repaired.remoteExists,
        isFalse,
        reason: 'a corrupted object must be replaced, not trusted',
      );
      final after = await s3.getObject(fileKey);
      expect(after, isNot(equals(corrupt)));
      expect(after.length, corrupt.length);
    } finally {
      for (final key in keysToDelete) {
        try {
          await s3.deleteObject(key);
        } on Exception {
          // Best-effort cleanup for test objects.
        }
      }
    }
  });
}
