/// On-device E2E for T5 cloud recycle bin: upload an object set to a real
/// S3-compatible endpoint (MinIO), move it to the Enpix trash namespace,
/// restore it, then move-and-purge it after the retention window.
///
/// Run:
///   flutter test integration_test/trash_recycle_device_test.dart \
///     -d `<device-id>` \
///     --dart-define=S3_ACCESS_KEY=minioadmin \
///     --dart-define=S3_SECRET_KEY=minioadmin
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_media_repository.dart';
import 'package:enpix/services/cloud/cloud_trash_repository.dart';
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
  final seed = DateTime.now().millisecondsSinceEpoch;
  for (var y = 0; y < image.height; y++) {
    for (var x = 0; x < image.width; x++) {
      image.setPixelRgb(
        x,
        y,
        (x * 7 + y + seed) & 0xFF,
        (y * 5 + seed) & 0xFF,
        (x ^ y) & 0xFF,
      );
    }
  }
  return Uint8List.fromList(img.encodeJpg(image));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('trash move, restore, and expiry purge work against S3',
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
        deviceId: 'itest-t5',
      );
    final crypto = CryptoService();
    final masterKey = crypto.generateMasterKey();
    final uploader = UploadService(crypto, s3);
    final trash = CloudTrashRepository(
      s3: s3,
      maxAttempts: 1,
      sleep: (_) async {},
    );
    final repo = CloudMediaRepository(
      s3: s3,
      crypto: crypto,
      sessionMasterKey: () => masterKey,
      trash: trash,
      maxAttempts: 1,
      sleep: (_) async {},
    );

    final created = DateTime(2026, 12, 27);
    final result = await uploader.upload(
      plaintext: plaintext,
      fileName: 'trash.jpg',
      mimeType: 'image/jpeg',
      createdAt: created,
      masterKey: masterKey,
    );
    expect(result.success, isTrue, reason: result.error);
    final media = CloudMedia(
      fileId: result.fileHash!,
      thumbnailKey: result.thumbnailKey!,
      originalKey: result.s3Key!,
      deviceId: 'itest-t5',
      createdAt: created,
      thumbnailSize: 0,
      mimeType: 'image/jpeg',
    );

    Future<void> cleanup() async {
      final previewKey = media.previewKey;
      for (final key in [
        media.originalKey,
        media.thumbnailKey,
        if (previewKey != null) previewKey,
        trashKeyFor(media.originalKey),
        trashKeyFor(media.thumbnailKey),
        if (previewKey != null) trashKeyFor(previewKey),
      ]) {
        try {
          await s3.deleteObject(key);
        } on Exception {
          // Best-effort cleanup for test objects.
        }
      }
    }

    try {
      // Move active -> trash.
      final deleted = await repo.deleteAll([media]);
      expect(deleted.deleted, 1);
      expect(deleted.failures, isEmpty);
      expect(await s3.objectExistsStrict(media.originalKey), isFalse);
      expect(await s3.objectExistsStrict(media.thumbnailKey), isFalse);

      final trashed = await trash.listTrash();
      final item = trashed.where((entry) => entry.fileId == media.fileId);
      expect(item, hasLength(1));
      expect(
        item.single.trashOriginalKey.startsWith('enpix/.trash/'),
        isTrue,
      );

      // Restore trash -> active.
      final restored = await trash.restoreAll(item);
      expect(restored.restored, 1);
      expect(restored.failures, isEmpty);
      expect(await s3.objectExistsStrict(media.originalKey), isTrue);
      expect(await s3.objectExistsStrict(media.thumbnailKey), isTrue);

      // Move to trash again and expire it.
      final deletedAgain = await repo.deleteAll([media]);
      expect(deletedAgain.deleted, 1);
      expect(deletedAgain.failures, isEmpty);

      final purged = await trash.purgeExpired(
        now: DateTime.now().add(const Duration(days: 31)),
      );
      expect(purged.fileIds, contains(media.fileId));
      expect(purged.failures, isEmpty);
      expect(await s3.objectExistsStrict(media.originalKey), isFalse);
      expect(await s3.objectExistsStrict(media.thumbnailKey), isFalse);
    } finally {
      await cleanup();
    }
  });
}
