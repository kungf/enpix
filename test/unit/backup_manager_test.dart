import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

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
}
