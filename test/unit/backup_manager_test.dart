import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:photo_manager/photo_manager.dart';

import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/cache/thumbnail_store.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/device_service.dart';
import 'package:enpix/services/network/network_guard.dart';
import 'package:enpix/services/storage/s3_service.dart';
import 'package:enpix/services/upload/asset_thumbnail_provider.dart';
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
  Uint8List? lastThumbnailBytes;
  Uint8List? lastPreviewBytes;
  Uint8List? lastPlaintext;
  bool lastIsVideo = false;
  String? lastMimeType;
  int uploadCalls = 0;

  @override
  Future<UploadResult> upload({
    required Uint8List plaintext,
    required String fileName,
    required String mimeType,
    required DateTime createdAt,
    required Uint8List masterKey,
    Uint8List? thumbnailBytes,
    Uint8List? previewBytes,
    bool isVideo = false,
    bool Function() isCancelled = _neverCancelled,
  }) async {
    uploadCalls++;
    uploadedFileNames.add(fileName);
    lastThumbnailBytes = thumbnailBytes;
    lastPreviewBytes = previewBytes;
    lastPlaintext = plaintext;
    lastIsVideo = isVideo;
    lastMimeType = mimeType;
    return result;
  }

  static bool _neverCancelled() => false;
}

class _SlowUploadService extends UploadService {
  _SlowUploadService() : super(CryptoService(), S3Service());

  int inFlight = 0;
  int maxInFlight = 0;
  int calls = 0;

  @override
  Future<UploadResult> upload({
    required Uint8List plaintext,
    required String fileName,
    required String mimeType,
    required DateTime createdAt,
    required Uint8List masterKey,
    Uint8List? thumbnailBytes,
    Uint8List? previewBytes,
    bool isVideo = false,
    bool Function() isCancelled = _neverCancelled,
  }) async {
    calls++;
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    inFlight--;
    return UploadResult.success('key-$calls', 'hash-$calls', plaintext.length);
  }

  static bool _neverCancelled() => false;
}

class _FakeAssetThumbnails implements AssetThumbnailProvider {
  Uint8List? thumbnailBytes;
  Uint8List? previewBytes;
  Object? thumbnailError;
  Object? previewError;
  int thumbnailCalls = 0;
  int previewCalls = 0;

  @override
  Future<Uint8List?> thumbnail(AssetEntity asset) async {
    thumbnailCalls++;
    final error = thumbnailError;
    if (error != null) throw error;
    return thumbnailBytes;
  }

  @override
  Future<Uint8List?> preview(AssetEntity asset) async {
    previewCalls++;
    final error = previewError;
    if (error != null) throw error;
    return previewBytes;
  }
}

Uint8List _heicBytes() => Uint8List.fromList([
      ...List<int>.filled(4, 0),
      ...'ftyp'.codeUnits,
      ...'heic'.codeUnits,
      ...List<int>.filled(16, 0),
    ]);

void main() {
  late _MockUploadService uploadService;
  late _MockTracker tracker;
  late _MockThumbnailStore thumbnails;
  late _MockS3 s3;
  late _MockDeviceService device;
  late CredentialService cred;
  late BackupManager manager;

  setUpAll(() {
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(<String, String>{});
    registerFallbackValue(const ThumbnailSize(1, 1));
    registerFallbackValue(ThumbnailFormat.jpeg);
    registerFallbackValue(
      const ThumbnailRecord(
        fileId: 'fallback',
        thumbnailSize: 0,
        cachedAtMs: 0,
        lastAccessedAtMs: 0,
      ),
    );
  });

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
      when(() => asset.originFile).thenAnswer((_) async => null);
      when(
        () => asset.thumbnailDataWithSize(
          any(),
          format: any(named: 'format'),
          quality: any(named: 'quality'),
        ),
      ).thenAnswer((_) async => null);
      when(() => asset.titleAsync).thenAnswer((_) async => asset.title ?? '');
      when(() => asset.mimeTypeAsync).thenAnswer((_) async => asset.mimeType);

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

    test('HEIC images get a native thumbnail and JPEG preview', () async {
      cred.restoreWithMasterKey(Uint8List(32));
      when(() => asset.title).thenReturn('IMG_0001.HEIC');
      when(() => asset.mimeType).thenReturn('image/heic');
      when(() => asset.originBytes).thenAnswer((_) async => _heicBytes());
      final thumb = Uint8List.fromList([0xFF, 0xD8, 0xFF, 1]);
      final preview = Uint8List.fromList([0xFF, 0xD8, 0xFF, 2]);
      final thumbs = _FakeAssetThumbnails()
        ..thumbnailBytes = thumb
        ..previewBytes = preview;
      final captureManager = BackupManager(
        uploader,
        tracker,
        thumbnails,
        cred,
        s3,
        device,
        NetworkGuard(probe: _FixedProbe(), wifiOnly: () => true),
        thumbnailProvider: thumbs,
      );
      addTearDown(captureManager.dispose);
      uploader.result =
          UploadResult.success('key', 'hash-1', 3, thumbData: thumb);
      when(() => thumbnails.save(any(), any())).thenAnswer((_) async {});

      await captureManager.start([asset]);

      expect(thumbs.thumbnailCalls, 1);
      expect(thumbs.previewCalls, 1);
      expect(uploader.lastThumbnailBytes, thumb);
      expect(uploader.lastPreviewBytes, preview);
      expect(uploader.lastIsVideo, isFalse);
      expect(uploader.lastMimeType, 'image/heic');
      final record = verify(
        () => thumbnails.save(captureAny(), captureAny()),
      ).captured;
      final saved = record[0] as ThumbnailRecord;
      expect(saved.isVideo, isFalse);
      expect(saved.mimeType, 'image/heic');
    });

    test('videos get a native thumbnail and are marked as video', () async {
      cred.restoreWithMasterKey(Uint8List(32));
      when(() => asset.type).thenReturn(AssetType.video);
      when(() => asset.title).thenReturn('clip.MOV');
      when(() => asset.mimeType).thenReturn('video/quicktime');
      when(() => asset.originBytes)
          .thenAnswer((_) async => Uint8List.fromList([9, 8, 7]));
      final thumb = Uint8List.fromList([0xFF, 0xD8, 0xFF, 3]);
      final thumbs = _FakeAssetThumbnails()..thumbnailBytes = thumb;
      final captureManager = BackupManager(
        uploader,
        tracker,
        thumbnails,
        cred,
        s3,
        device,
        NetworkGuard(probe: _FixedProbe(), wifiOnly: () => true),
        thumbnailProvider: thumbs,
      );
      addTearDown(captureManager.dispose);
      uploader.result =
          UploadResult.success('key', 'hash-1', 3, thumbData: thumb);
      when(() => thumbnails.save(any(), any())).thenAnswer((_) async {});

      await captureManager.start([asset]);

      expect(thumbs.thumbnailCalls, 1);
      expect(thumbs.previewCalls, 0);
      expect(uploader.lastThumbnailBytes, thumb);
      expect(uploader.lastPreviewBytes, isNull);
      expect(uploader.lastIsVideo, isTrue);
      expect(uploader.lastMimeType, 'video/quicktime');
      final record = verify(
        () => thumbnails.save(captureAny(), captureAny()),
      ).captured;
      final saved = record[0] as ThumbnailRecord;
      expect(saved.isVideo, isTrue);
      expect(saved.mimeType, 'video/quicktime');
    });

    test('a thumbnail provider failure does not abort the backup', () async {
      cred.restoreWithMasterKey(Uint8List(32));
      when(() => asset.originBytes)
          .thenAnswer((_) async => Uint8List.fromList([1, 2, 3]));
      final thumbs = _FakeAssetThumbnails()
        ..thumbnailError = Exception('native thumbnail failed');
      final captureManager = BackupManager(
        uploader,
        tracker,
        thumbnails,
        cred,
        s3,
        device,
        NetworkGuard(probe: _FixedProbe(), wifiOnly: () => true),
        thumbnailProvider: thumbs,
      );
      addTearDown(captureManager.dispose);
      uploader.result = UploadResult.success('key', 'hash-1', 3);

      await captureManager.start([asset]);

      expect(uploader.uploadedFileNames, ['photo.jpg']);
      expect(uploader.lastThumbnailBytes, isNull);
    });

    test('rejects videos that exceed the in-memory upload limit', () async {
      cred.restoreWithMasterKey(Uint8List(32));
      when(() => asset.type).thenReturn(AssetType.video);
      when(() => asset.title).thenReturn('huge.MOV');
      when(() => asset.mimeType).thenReturn('video/quicktime');
      final tmp = File('${Directory.systemTemp.path}/enpix_big_video_test.MOV');
      await tmp.writeAsBytes([1, 2, 3, 4]);
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete();
      });
      when(() => asset.originFile).thenAnswer((_) async => tmp);
      final captureManager = BackupManager(
        uploader,
        tracker,
        thumbnails,
        cred,
        s3,
        device,
        NetworkGuard(probe: _FixedProbe(), wifiOnly: () => true),
        maxInMemoryUploadBytes: 2,
      );
      addTearDown(captureManager.dispose);

      await captureManager.start([asset]);

      expect(uploader.uploadCalls, 0);
      expect(captureManager.state.failedCount, 1);
      expect(captureManager.state.errors.single, contains('过大'));
      expect(captureManager.state.errors.single, isNot(contains('huge.MOV')));
    });

    test('uses titleAsync and mimeTypeAsync when sync metadata is absent',
        () async {
      cred.restoreWithMasterKey(Uint8List(32));
      when(() => asset.title).thenReturn('');
      when(() => asset.titleAsync).thenAnswer((_) async => 'IMG_0100.HEIC');
      when(() => asset.mimeType).thenReturn(null);
      when(() => asset.mimeTypeAsync).thenAnswer((_) async => 'image/heic');
      when(() => asset.originBytes).thenAnswer((_) async => _heicBytes());
      final thumb = Uint8List.fromList([0xFF, 0xD8, 0xFF, 1]);
      final preview = Uint8List.fromList([0xFF, 0xD8, 0xFF, 2]);
      final thumbs = _FakeAssetThumbnails()
        ..thumbnailBytes = thumb
        ..previewBytes = preview;
      final captureManager = BackupManager(
        uploader,
        tracker,
        thumbnails,
        cred,
        s3,
        device,
        NetworkGuard(probe: _FixedProbe(), wifiOnly: () => true),
        thumbnailProvider: thumbs,
      );
      addTearDown(captureManager.dispose);
      uploader.result =
          UploadResult.success('key', 'hash-1', 3, thumbData: thumb);
      when(() => thumbnails.save(any(), any())).thenAnswer((_) async {});

      await captureManager.start([asset]);

      expect(uploader.uploadCalls, 1);
      expect(uploader.uploadedFileNames, ['IMG_0100.HEIC']);
      expect(uploader.lastMimeType, 'image/heic');
      expect(uploader.lastPreviewBytes, preview);
      expect(thumbs.previewCalls, 1);
    });

    test('fails before upload when a required JPEG preview cannot be created',
        () async {
      cred.restoreWithMasterKey(Uint8List(32));
      when(() => asset.title).thenReturn('IMG_0100.HEIC');
      when(() => asset.mimeType).thenReturn('image/heic');
      when(() => asset.originBytes).thenAnswer((_) async => _heicBytes());
      final thumbs = _FakeAssetThumbnails()
        ..thumbnailBytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 1]);
      final captureManager = BackupManager(
        uploader,
        tracker,
        thumbnails,
        cred,
        s3,
        device,
        NetworkGuard(probe: _FixedProbe(), wifiOnly: () => true),
        thumbnailProvider: thumbs,
      );
      addTearDown(captureManager.dispose);

      await captureManager.start([asset]);

      expect(uploader.uploadCalls, 0);
      expect(captureManager.state.failedCount, 1);
      expect(captureManager.state.errors.single, contains('预览'));
    });

    test('reads originFile bytes when a local file is available', () async {
      cred.restoreWithMasterKey(Uint8List(32));
      final bytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0x01, 2, 3]);
      final tmp = File(
        '${Directory.systemTemp.path}/enpix_local_read_${DateTime.now().microsecondsSinceEpoch}.jpg',
      );
      await tmp.writeAsBytes(bytes);
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete();
      });
      when(() => asset.originFile).thenAnswer((_) async => tmp);
      when(() => asset.originBytes).thenAnswer(
        (_) async => throw Exception('originBytes should not be called'),
      );

      await uploadManager.start([asset]);

      expect(uploader.uploadCalls, 1);
      expect(uploader.lastPlaintext, bytes);
    });

    test('serializes video uploads so only one video buffer is live', () async {
      cred.restoreWithMasterKey(Uint8List(32));
      final slow = _SlowUploadService();
      final serialManager = BackupManager(
        slow,
        tracker,
        thumbnails,
        cred,
        s3,
        device,
        NetworkGuard(probe: _FixedProbe(), wifiOnly: () => true),
        thumbnailProvider: _FakeAssetThumbnails()
          ..thumbnailBytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 1]),
      );
      addTearDown(serialManager.dispose);

      _MockAsset video(String id, String title) {
        final a = _MockAsset();
        when(() => a.id).thenReturn(id);
        when(() => a.title).thenReturn(title);
        when(() => a.mimeType).thenReturn('video/quicktime');
        when(() => a.type).thenReturn(AssetType.video);
        when(() => a.createDateTime).thenReturn(DateTime(2026, 3, 9));
        when(() => a.isLocallyAvailable()).thenAnswer((_) async => true);
        when(() => a.originFile).thenAnswer((_) async => null);
        when(() => a.originBytes)
            .thenAnswer((_) async => Uint8List.fromList([1, 2, 3, 4]));
        return a;
      }

      await serialManager.start([video('v1', 'a.MOV'), video('v2', 'b.MOV')]);

      expect(slow.calls, 2);
      expect(slow.maxInFlight, 1);
      expect(serialManager.state.completedCount, 2);
    });

    test('does not read an iCloud video into memory when size is unknown',
        () async {
      cred.restoreWithMasterKey(Uint8List(32));
      when(() => asset.type).thenReturn(AssetType.video);
      when(() => asset.title).thenReturn('cloud.MOV');
      when(() => asset.mimeType).thenReturn('video/quicktime');
      when(() => asset.isLocallyAvailable()).thenAnswer((_) async => false);
      when(() => asset.originFile).thenAnswer((_) async => null);
      when(() => asset.originBytes).thenAnswer(
        (_) async => throw Exception('originBytes should not be called'),
      );

      await uploadManager.start([asset]);

      expect(uploader.uploadCalls, 0);
      expect(uploadManager.state.failedCount, 1);
      expect(uploadManager.state.errors.single, contains('iCloud'));
    });

    test('does not upload an error report automatically on failure', () async {
      cred.restoreWithMasterKey(Uint8List(32));
      uploader.result = UploadResult.error('boom');

      await uploadManager.start([asset]);

      expect(uploadManager.state.failedCount, 1);
      verifyNever(() => s3.makeDebugKey(any()));
    });

    test('reportErrors uploads only on explicit user request', () async {
      when(() => s3.isConfigured).thenReturn(true);
      when(() => s3.makeDebugKey(any())).thenReturn('enpix/debug/report.json');
      when(
        () => s3.putObject(
          any(),
          any(),
          metadata: any(named: 'metadata'),
          contentType: any(named: 'contentType'),
        ),
      ).thenAnswer((_) async {});

      await uploadManager.reportErrors(['读取文件失败']);

      final captured = verify(
        () => s3.putObject(
          captureAny(),
          captureAny(),
          metadata: any(named: 'metadata'),
          contentType: 'application/json',
        ),
      ).captured;
      expect(captured[0], 'enpix/debug/report.json');
      final decoded = utf8.decode(captured[1] as Uint8List);
      expect(decoded, contains('读取文件失败'));
    });
  });
}
