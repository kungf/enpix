import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:photo_manager/photo_manager.dart';

import 'package:enpix/services/cache/thumbnail_store.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/device_service.dart';
import 'package:enpix/services/network/network_guard.dart';
import 'package:enpix/services/storage/s3_service.dart';
import 'package:enpix/services/upload/backup_manager.dart';
import 'package:enpix/services/upload/backup_task.dart';
import 'package:enpix/services/upload/upload_service.dart';
import 'package:enpix/services/upload/upload_tracker.dart';

class _MockSecureStorage extends Mock implements FlutterSecureStorage {}

class _MockUploadService extends Mock implements UploadService {}

class _MockTracker extends Mock implements UploadTracker {}

class _MockThumbnailStore extends Mock implements ThumbnailStore {}

class _MockS3 extends Mock implements S3Service {}

class _MockDeviceService extends Mock implements DeviceService {}

class _FakeCrypto extends CryptoService {
  @override
  void secureFree(Uint8List b) {}
}

class _FixedProbe implements NetworkProbe {
  @override
  Future<Set<ConnectivityResult>> check() async => {ConnectivityResult.wifi};
}

class _MockAsset extends Mock implements AssetEntity {}

class _FakeUploadService extends UploadService {
  _FakeUploadService() : super(CryptoService(), S3Service());

  final List<String> uploadedFileNames = <String>[];
  UploadResult result = UploadResult.success('key', 'hash-1', 3);

  @override
  Future<UploadResult> upload({
    required Uint8List plaintext,
    required String fileName,
    required String mimeType,
    required DateTime createdAt,
    required Uint8List masterKey,
    bool Function() isCancelled = _neverCancelled,
  }) async {
    uploadedFileNames.add(fileName);
    return result;
  }

  static bool _neverCancelled() => false;
}

void main() {
  late _MockUploadService uploadService;
  late _MockTracker tracker;
  late _MockThumbnailStore thumbnails;
  late _MockS3 s3;
  late _MockDeviceService device;
  late CredentialService cred;
  late BackupManager manager;

  setUp(() {
    uploadService = _MockUploadService();
    tracker = _MockTracker();
    thumbnails = _MockThumbnailStore();
    s3 = _MockS3();
    device = _MockDeviceService();
    cred = CredentialService(_FakeCrypto(), _MockSecureStorage());
    manager = BackupManager(
      uploadService,
      tracker,
      thumbnails,
      cred,
      s3,
      device,
      NetworkGuard(probe: _FixedProbe(), wifiOnly: () => true),
    );
  });

  tearDown(() {
    manager.dispose();
  });

  test('startFull aborts without scanning when the session is locked',
      () async {
    await manager.startFull();

    expect(manager.state.status, BackupStatus.stopped);
    verifyZeroInteractions(device);
    verifyZeroInteractions(uploadService);
  });

  test('start aborts without uploading when the session is locked', () async {
    await manager.start([]);

    expect(manager.state.status, BackupStatus.stopped);
    verifyZeroInteractions(device);
    verifyZeroInteractions(uploadService);
  });

  test('stopAndWait completes immediately when no backup is running', () async {
    await manager.stopAndWait();

    expect(manager.state.status, BackupStatus.idle);
  });

  group('upload linkage', () {
    late _MockAsset asset;
    late _FakeUploadService uploader;
    late BackupManager uploadManager;

    setUp(() {
      asset = _MockAsset();
      when(() => asset.id).thenReturn('asset-1');
      when(() => asset.title).thenReturn('photo.jpg');
      when(() => asset.createDateTime).thenReturn(DateTime(2026, 3, 9));
      when(() => asset.isLocallyAvailable()).thenAnswer((_) async => true);
      when(() => asset.originBytes)
          .thenAnswer((_) async => Uint8List.fromList([1, 2, 3]));
      when(() => asset.mimeType).thenReturn('image/jpeg');
      when(() => asset.type).thenReturn(AssetType.image);

      uploader = _FakeUploadService();
      when(() => device.getDevicePathId()).thenAnswer((_) async => 'dev');
      when(() => s3.makeThumbKey(any(), any())).thenReturn('thumb-key');
      when(() => tracker.isUploaded(any())).thenAnswer((_) async => false);
      when(() => tracker.uploadedAssetIdsWithoutFileId)
          .thenAnswer((_) async => <String>{});
      when(() => tracker.uploadedCount).thenAnswer((_) async => 0);
      when(
        () => tracker.markUploaded(
          any(),
          sizeBytes: any(named: 'sizeBytes'),
          fileId: any(named: 'fileId'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => tracker.markLinked(
          any(),
          fileId: any(named: 'fileId'),
          sizeBytes: any(named: 'sizeBytes'),
        ),
      ).thenAnswer((_) async {});
      when(() => tracker.save()).thenAnswer((_) async {});
      when(() => thumbnails.flush()).thenAnswer((_) async {});

      uploadManager = BackupManager(
        uploader,
        tracker,
        thumbnails,
        cred,
        s3,
        device,
        NetworkGuard(probe: _FixedProbe(), wifiOnly: () => true),
      );
      addTearDown(uploadManager.dispose);
    });

    test('marks successful uploads with content file id and size', () async {
      cred.restoreWithMasterKey(Uint8List(32));
      uploader.result = UploadResult.success('key', 'hash-1', 3);

      await uploadManager.start([asset]);

      verify(
        () => tracker.markUploaded(
          'asset-1',
          sizeBytes: 3,
          fileId: 'hash-1',
        ),
      ).called(1);
      verify(() => tracker.save()).called(1);
    });

    test('remoteExists backfills the link without rewriting timestamp',
        () async {
      cred.restoreWithMasterKey(Uint8List(32));
      uploader.result = UploadResult.remoteExists('key', 'hash-1');

      await uploadManager.start([asset]);

      verify(
        () => tracker.markLinked(
          'asset-1',
          fileId: 'hash-1',
          sizeBytes: null,
        ),
      ).called(1);
      verifyNever(
        () => tracker.markUploaded(
          any(),
          sizeBytes: any(named: 'sizeBytes'),
          fileId: any(named: 'fileId'),
        ),
      );
    });

    test('legacy uploaded images without a file id are re-checked', () async {
      cred.restoreWithMasterKey(Uint8List(32));
      when(() => tracker.isUploaded('asset-1')).thenAnswer((_) async => true);
      when(() => tracker.uploadedAssetIdsWithoutFileId)
          .thenAnswer((_) async => {'asset-1'});
      uploader.result = UploadResult.remoteExists('key', 'hash-1');

      await uploadManager.start([asset]);

      expect(uploader.uploadedFileNames, ['photo.jpg']);
      verify(
        () => tracker.markLinked(
          'asset-1',
          fileId: 'hash-1',
          sizeBytes: null,
        ),
      ).called(1);
    });

    test('legacy uploaded videos without a file id are skipped', () async {
      cred.restoreWithMasterKey(Uint8List(32));
      when(() => asset.type).thenReturn(AssetType.video);
      when(() => tracker.isUploaded('asset-1')).thenAnswer((_) async => true);
      when(() => tracker.uploadedAssetIdsWithoutFileId)
          .thenAnswer((_) async => {'asset-1'});

      await uploadManager.start([asset]);

      expect(uploader.uploadedFileNames, isEmpty);
      verifyNever(
        () => tracker.markLinked(
          any(),
          fileId: any(named: 'fileId'),
          sizeBytes: any(named: 'sizeBytes'),
        ),
      );
    });
  });
}
