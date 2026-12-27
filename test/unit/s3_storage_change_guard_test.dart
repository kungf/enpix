import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/domain/entities/storage_config.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/keystore_identity.dart';
import 'package:enpix/services/storage/s3_service.dart';
import 'package:enpix/services/storage/s3_storage_change_guard.dart';

class _MockCredentialService extends Mock implements CredentialService {}

Uint8List _payload({
  String? vaultId = 'vault-local',
  String salt = 'salt-a',
  String wrapped = 'wrapped-a',
}) {
  return Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'v': 1,
        if (vaultId != null) 'vault_id': vaultId,
        'salt': salt,
        'wrapped_master_key': wrapped,
      }),
    ),
  );
}

KeystoreIdentity _identity({
  String? vaultId = 'vault-local',
  String salt = 'salt-a',
  String wrapped = 'wrapped-a',
}) {
  return KeystoreIdentity.fromPayload(
    _payload(vaultId: vaultId, salt: salt, wrapped: wrapped),
  );
}

class _ProbeClient extends S3Service {
  _ProbeClient({required this.exists, Uint8List? payload})
      : payload = payload ?? _payload();

  final bool exists;
  final Uint8List payload;
  StorageConfig? configured;
  bool headCalled = false;
  bool headFails = false;
  bool closed = false;
  final checkedKeys = <String>[];
  final readKeys = <String>[];

  @override
  void configure(
    StorageConfig config, {
    String? kekFingerprint,
    String? deviceId,
  }) {
    super.configure(config, kekFingerprint: kekFingerprint, deviceId: deviceId);
    configured = config;
  }

  @override
  Future<void> headBucket() async {
    headCalled = true;
    if (headFails) {
      throw const StorageException(message: 'HEAD bucket failed');
    }
  }

  @override
  Future<bool> objectExistsStrict(String key) async {
    checkedKeys.add(key);
    return exists;
  }

  @override
  Future<Uint8List> getObject(String key) async {
    readKeys.add(key);
    return payload;
  }

  @override
  void close() {
    closed = true;
  }
}

void main() {
  late _MockCredentialService cred;

  const nextConfig = StorageConfig(
    endpointUrl: 'https://s3.example.com',
    bucketName: 'new-bucket',
    region: 'us-east-1',
    accessKey: 'AK',
    secretKey: 'SK',
    usePathStyle: false,
    updatedAt: 0,
  );

  setUp(() {
    cred = _MockCredentialService();
  });

  void stubSaved({
    String endpoint = 'https://s3.example.com',
    String bucket = 'old-bucket',
    bool localVault = true,
    bool? usePathStyle = true,
    Uint8List? localPayload,
  }) {
    when(() => cred.getS3Endpoint()).thenAnswer((_) async => endpoint);
    when(() => cred.getS3Bucket()).thenAnswer((_) async => bucket);
    when(() => cred.getS3Region()).thenAnswer((_) async => 'us-east-1');
    when(() => cred.getS3UsePathStyle()).thenAnswer((_) async => usePathStyle);
    when(() => cred.loadS3Credentials()).thenAnswer(
      (_) async => (accessKey: 'old-ak', secretKey: 'old-sk'),
    );
    when(() => cred.hasPasswordKeystore()).thenAnswer((_) async => localVault);
    when(() => cred.hasVaultMaterial()).thenAnswer((_) async => localVault);
    when(() => cred.buildKeystorePayload()).thenAnswer(
      (_) async => localPayload ?? _payload(),
    );
  }

  test('probes matching target and keeps change flags false', () async {
    stubSaved(endpoint: 'https://s3.example.com/', bucket: 'new-bucket');
    final probed = <StorageConfig>[];

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (config) async {
        probed.add(config);
        return null;
      },
    ).assess(nextConfig);

    expect(assessment.targetChanged, isFalse);
    expect(assessment.newRemoteHasKeystore, isFalse);
    expect(assessment.blocksSave, isFalse);
    expect(assessment.canAutoMigrate, isTrue);
    expect(probed, hasLength(1));
    expect(probed.single.bucketName, 'new-bucket');
  });

  test('probes first-time target and enables migration for empty bucket',
      () async {
    when(() => cred.getS3Endpoint()).thenAnswer((_) async => null);
    when(() => cred.getS3Bucket()).thenAnswer((_) async => null);
    when(() => cred.getS3Region()).thenAnswer((_) async => null);
    when(() => cred.getS3UsePathStyle()).thenAnswer((_) async => null);
    when(() => cred.loadS3Credentials()).thenAnswer((_) async => null);
    when(() => cred.hasPasswordKeystore()).thenAnswer((_) async => true);
    when(() => cred.hasVaultMaterial()).thenAnswer((_) async => true);
    when(() => cred.buildKeystorePayload()).thenAnswer((_) async => _payload());
    final probed = <StorageConfig>[];

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (config) async {
        probed.add(config);
        return null;
      },
    ).assess(nextConfig);

    expect(assessment.targetChanged, isFalse);
    expect(assessment.hasSavedTarget, isFalse);
    expect(assessment.canAutoMigrate, isTrue);
    expect(probed, hasLength(1));
  });

  test('blocks first-time setup when target holds a foreign keystore',
      () async {
    when(() => cred.getS3Endpoint()).thenAnswer((_) async => null);
    when(() => cred.getS3Bucket()).thenAnswer((_) async => null);
    when(() => cred.getS3Region()).thenAnswer((_) async => null);
    when(() => cred.getS3UsePathStyle()).thenAnswer((_) async => null);
    when(() => cred.loadS3Credentials()).thenAnswer((_) async => null);
    when(() => cred.hasPasswordKeystore()).thenAnswer((_) async => true);
    when(() => cred.hasVaultMaterial()).thenAnswer((_) async => true);
    when(() => cred.buildKeystorePayload()).thenAnswer((_) async => _payload());

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (_) async => _identity(vaultId: 'vault-other'),
    ).assess(nextConfig);

    expect(assessment.newRemoteHasKeystore, isTrue);
    expect(assessment.remoteMatchesLocal, isFalse);
    expect(assessment.blocksSave, isTrue);
    expect(assessment.blockedMessage, contains('其他加密空间'));
  });

  test('allows fresh restore flow to connect a bucket with a keystore',
      () async {
    when(() => cred.getS3Endpoint()).thenAnswer((_) async => null);
    when(() => cred.getS3Bucket()).thenAnswer((_) async => null);
    when(() => cred.getS3Region()).thenAnswer((_) async => null);
    when(() => cred.getS3UsePathStyle()).thenAnswer((_) async => null);
    when(() => cred.loadS3Credentials()).thenAnswer((_) async => null);
    when(() => cred.hasPasswordKeystore()).thenAnswer((_) async => false);
    when(() => cred.hasVaultMaterial()).thenAnswer((_) async => false);

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (_) async => _identity(vaultId: 'vault-other'),
    ).assess(nextConfig);

    expect(assessment.newRemoteHasKeystore, isTrue);
    expect(assessment.newRemoteIsForeign, isTrue);
    expect(assessment.blocksSave, isFalse);
    expect(assessment.shouldBlockKeystoreOverwrite, isTrue);
    expect(assessment.canAutoMigrate, isFalse);
  });

  test('probes old and new buckets and flags auto migration', () async {
    stubSaved();
    final probed = <StorageConfig>[];

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (config) async {
        probed.add(config);
        return config.bucketName == 'old-bucket' ? _identity() : null;
      },
    ).assess(nextConfig);

    expect(assessment.targetChanged, isTrue);
    expect(assessment.oldRemoteHasKeystore, isTrue);
    expect(assessment.newRemoteHasKeystore, isFalse);
    expect(assessment.localHasVault, isTrue);
    expect(assessment.oldProbeFailed, isFalse);
    expect(assessment.canAutoMigrate, isTrue);
    expect(assessment.warningMessage, contains('恢复密钥'));
    expect(assessment.warningMessage, contains('同步到新存储'));
    expect(probed, hasLength(2));
    expect(probed.first.bucketName, 'new-bucket');
    expect(probed.first.usePathStyle, isFalse);
    expect(probed.last.bucketName, 'old-bucket');
    expect(probed.last.usePathStyle, isTrue);
    expect(probed.last.accessKey, 'old-ak');
  });

  test('blocks switching to a bucket with a foreign vault keystore', () async {
    stubSaved();

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (config) async => config.bucketName == 'new-bucket'
          ? _identity(vaultId: 'vault-other')
          : null,
    ).assess(nextConfig);

    expect(assessment.newRemoteHasKeystore, isTrue);
    expect(assessment.remoteMatchesLocal, isFalse);
    expect(assessment.blocksSave, isTrue);
    expect(assessment.canAutoMigrate, isFalse);
    expect(assessment.warningMessage, contains('其他加密空间'));
    expect(assessment.warningMessage, contains('阻止保存'));
  });

  test('allows switching to a bucket holding this vault keystore', () async {
    stubSaved();

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (config) async => _identity(),
    ).assess(nextConfig);

    expect(assessment.newRemoteHasKeystore, isTrue);
    expect(assessment.remoteMatchesLocal, isTrue);
    expect(assessment.blocksSave, isFalse);
    expect(assessment.shouldBlockKeystoreOverwrite, isFalse);
    expect(assessment.shouldSyncMatchedVault, isTrue);
    expect(assessment.warningMessage, contains('本机的恢复密钥'));
  });

  test('matches legacy remote payloads without vault_id by key material',
      () async {
    stubSaved(localPayload: _payload(vaultId: 'vault-local'));
    final legacy =
        _identity(vaultId: null, salt: 'salt-a', wrapped: 'wrapped-a');

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (_) async => legacy,
    ).assess(nextConfig);

    expect(assessment.remoteMatchesLocal, isTrue);
    expect(assessment.blocksSave, isFalse);
  });

  test('treats malformed remote keystore as foreign and blocks', () async {
    stubSaved();

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (_) async =>
          KeystoreIdentity.fromPayload(Uint8List.fromList([1, 2, 3])),
    ).assess(nextConfig);

    expect(assessment.newRemoteHasKeystore, isTrue);
    expect(assessment.remoteMatchesLocal, isFalse);
    expect(assessment.blocksSave, isTrue);
  });

  test('does not promise migration for a device-key-only vault', () async {
    stubSaved(localVault: false);
    when(() => cred.hasVaultMaterial()).thenAnswer((_) async => true);

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (config) async => null,
    ).assess(nextConfig);

    expect(assessment.localHasVault, isFalse);
    expect(assessment.localHasVaultMaterial, isTrue);
    expect(assessment.canAutoMigrate, isFalse);
    expect(assessment.warningMessage, contains('尚未设置恢复密钥'));
  });

  test('explains when there is no local vault to migrate', () async {
    stubSaved(localVault: false);

    final assessment = await S3StorageChangeGuard(
      cred,
      probe: (config) async => null,
    ).assess(nextConfig);

    expect(assessment.localHasVault, isFalse);
    expect(assessment.canAutoMigrate, isFalse);
    expect(assessment.warningMessage, contains('尚未设置恢复密钥'));
  });

  test('tolerates old-bucket probe failures but blocks new-bucket failures',
      () async {
    stubSaved();

    final tolerant = await S3StorageChangeGuard(
      cred,
      probe: (config) async {
        if (config.bucketName == 'old-bucket') {
          throw const StorageException(message: 'old unreachable');
        }
        return null;
      },
    ).assess(nextConfig);
    expect(tolerant.oldProbeFailed, isTrue);
    expect(tolerant.targetChanged, isTrue);
    expect(tolerant.warningMessage, contains('无法检查原存储'));

    await expectLater(
      S3StorageChangeGuard(
        cred,
        probe: (config) async =>
            throw const StorageException(message: 'new unreachable'),
      ).assess(nextConfig),
      throwsA(
        isA<StorageException>().having(
          (e) => e.message,
          'message',
          contains('无法校验新存储'),
        ),
      ),
    );
  });

  test('default probe verifies bucket exists before trusting keystore 404',
      () async {
    stubSaved(localVault: false);
    final newClient = _ProbeClient(exists: false);
    final oldClient = _ProbeClient(exists: true);
    final clients = [newClient, oldClient];

    final assessment = await S3StorageChangeGuard(
      cred,
      clientFactory: () => clients.removeAt(0),
    ).assess(nextConfig);

    expect(assessment.oldRemoteHasKeystore, isTrue);
    expect(assessment.newRemoteHasKeystore, isFalse);
    expect(oldClient.headCalled, isTrue);
    expect(newClient.headCalled, isTrue);
    expect(oldClient.checkedKeys, ['enpix/.sys/keystore']);
    expect(oldClient.readKeys, ['enpix/.sys/keystore']);
    expect(newClient.readKeys, isEmpty);
    expect(newClient.configured?.bucketName, 'new-bucket');
    expect(oldClient.configured?.bucketName, 'old-bucket');
    expect(oldClient.closed, isTrue);
    expect(newClient.closed, isTrue);
  });

  test('default probe reads payload and detects matching local vault',
      () async {
    stubSaved(localPayload: _payload());
    final client = _ProbeClient(exists: true, payload: _payload());

    final assessment = await S3StorageChangeGuard(
      cred,
      clientFactory: () => client,
    ).assess(nextConfig);

    expect(assessment.newRemoteHasKeystore, isTrue);
    expect(assessment.remoteMatchesLocal, isTrue);
    expect(assessment.blocksSave, isFalse);
  });

  test('default probe blocks when the new bucket HEAD fails', () async {
    stubSaved(localVault: false);
    final newClient = _ProbeClient(exists: false)..headFails = true;
    final oldClient = _ProbeClient(exists: false);
    final clients = [newClient, oldClient];

    await expectLater(
      S3StorageChangeGuard(
        cred,
        clientFactory: () => clients.removeAt(0),
      ).assess(nextConfig),
      throwsA(
        isA<StorageException>().having(
          (e) => e.message,
          'message',
          contains('无法校验新存储'),
        ),
      ),
    );
    expect(newClient.closed, isTrue);
  });

  test('normalizes default ports and endpoint paths', () async {
    stubSaved(
      endpoint: 'https://s3.example.com:443/',
      bucket: 'new-bucket',
    );
    final probed = <StorageConfig>[];

    final sameTarget = await S3StorageChangeGuard(
      cred,
      probe: (config) async {
        probed.add(config);
        return null;
      },
    ).assess(nextConfig);
    expect(sameTarget.targetChanged, isFalse);
    expect(probed, hasLength(1));

    stubSaved(
      endpoint: 'https://s3.example.com/minio',
      bucket: 'new-bucket',
    );
    final differentPath = await S3StorageChangeGuard(
      cred,
      probe: (config) async {
        probed.add(config);
        return null;
      },
    ).assess(nextConfig);
    expect(differentPath.targetChanged, isTrue);
    expect(probed, hasLength(3));
  });
}
