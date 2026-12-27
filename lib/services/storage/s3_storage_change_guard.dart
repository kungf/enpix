import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/storage_exception.dart';
import '../../domain/entities/storage_config.dart';
import '../crypto/credential_service.dart';
import '../crypto/keystore_identity.dart';
import '../crypto/keystore_sync.dart';
import '../providers.dart';
import 's3_service.dart';

/// Probes the remote recovery keystore, returning its identity or null when
/// the target bucket has no keystore.
typedef S3KeystoreProbe = Future<KeystoreIdentity?> Function(
  StorageConfig config,
);

/// Assessment of switching S3 endpoint/bucket, including keystore migration
/// implications for the currently saved configuration.
class S3StorageChangeAssessment {
  const S3StorageChangeAssessment({
    required this.targetChanged,
    required this.oldRemoteHasKeystore,
    required this.newRemoteHasKeystore,
    required this.localHasVault,
    required this.oldProbeFailed,
    this.remoteMatchesLocal = false,
    this.localHasVaultMaterial = false,
    this.hasSavedTarget = true,
  });

  final bool targetChanged;
  final bool oldRemoteHasKeystore;
  final bool newRemoteHasKeystore;
  final bool localHasVault;
  final bool oldProbeFailed;
  final bool remoteMatchesLocal;
  final bool localHasVaultMaterial;
  final bool hasSavedTarget;

  /// Target already holds a keystore that does not belong to this device's
  /// vault.
  bool get newRemoteIsForeign => newRemoteHasKeystore && !remoteMatchesLocal;

  /// Saving a foreign vault over local vault material would upload photos
  /// encrypted with the local Master Key into a space it cannot recover.
  bool get blocksSave => newRemoteIsForeign && localHasVaultMaterial;

  /// Whether the persisted overwrite guard should be set after saving.
  bool get shouldBlockKeystoreOverwrite => newRemoteIsForeign;

  bool get canAutoMigrate => localHasVault && !newRemoteHasKeystore;

  /// Switching back to a bucket that already holds this vault's keystore.
  bool get shouldSyncMatchedVault => remoteMatchesLocal && localHasVault;

  String get blockedMessage => '目标存储已有其他加密空间的恢复密钥，请更换存储，或先使用“从云端恢复”';

  String get warningTitle => '更换存储位置？';

  String get warningMessage {
    if (!targetChanged) return '';
    final lines = <String>[
      '更换 Bucket 或 Endpoint 会改变照片和恢复密钥的存储位置。',
    ];
    if (oldRemoteHasKeystore) {
      lines.add('原存储中检测到恢复密钥（enpix/.sys/keystore），切换后原存储中的文件不会被删除。');
    }
    if (newRemoteHasKeystore) {
      if (remoteMatchesLocal) {
        lines.add('新存储中已有本机的恢复密钥，切换后会沿用该恢复密钥。');
      } else if (blocksSave) {
        lines.add(
          '检测到新存储中已有其他加密空间的恢复密钥（enpix/.sys/keystore）。'
          '继续使用会把本机照片上传到无法恢复的加密空间，因此已阻止保存。',
        );
      } else {
        lines.add(
          '检测到新的存储中已经存在恢复密钥（enpix/.sys/keystore）。'
          '为避免覆盖已有加密空间，保存后不会自动上传本机的恢复密钥。',
        );
      }
    } else if (localHasVault) {
      lines.add('检测到新存储中没有恢复密钥，保存后会将本机的恢复密钥同步到新存储。');
    } else {
      lines.add('本机尚未设置恢复密钥，新存储中也不会生成恢复密钥。');
    }
    if (oldProbeFailed) {
      lines.add('无法检查原存储中的恢复密钥状态。');
    }
    return lines.join('\n');
  }
}

/// Guards S3 endpoint/bucket changes by inspecting the recovery keystore in
/// the target bucket and comparing its identity with the local vault.
class S3StorageChangeGuard {
  S3StorageChangeGuard(
    this._creds, {
    S3KeystoreProbe? probe,
    S3Service Function()? clientFactory,
  })  : _clientFactory = clientFactory ?? (() => S3Service()),
        _probe = probe;

  final CredentialService _creds;
  final S3Service Function() _clientFactory;
  final S3KeystoreProbe? _probe;

  Future<KeystoreIdentity?> _probeConfig(StorageConfig config) async {
    final injected = _probe;
    if (injected != null) return injected(config);
    final client = _clientFactory();
    try {
      client.configure(config);
      // Confirm the bucket itself exists before trusting a 404 on the
      // keystore key as "no keystore". A typo'd/missing bucket must block.
      await client.headBucket();
      if (!await client.objectExistsStrict(keystorePath)) return null;
      final payload = await client.getObject(keystorePath);
      return KeystoreIdentity.fromPayload(payload);
    } finally {
      client.close();
    }
  }

  Future<S3StorageChangeAssessment> assess(StorageConfig next) async {
    final oldEndpoint = await _creds.getS3Endpoint();
    final oldBucket = await _creds.getS3Bucket();
    final oldRegion = await _creds.getS3Region();
    final oldUsePathStyle = await _creds.getS3UsePathStyle();
    final oldCreds = await _creds.loadS3Credentials();
    final localHasVault = await _creds.hasPasswordKeystore();
    final localHasVaultMaterial =
        localHasVault || await _creds.hasVaultMaterial();

    KeystoreIdentity? localIdentity;
    if (localHasVault) {
      try {
        localIdentity = KeystoreIdentity.fromPayload(
          await _creds.buildKeystorePayload(),
        );
      } on Exception {
        localIdentity = null;
      }
    }

    final hasSaved = oldEndpoint != null &&
        oldEndpoint.isNotEmpty &&
        oldBucket != null &&
        oldBucket.isNotEmpty;
    final targetChanged = hasSaved &&
        (_normalizeEndpoint(oldEndpoint) !=
                _normalizeEndpoint(next.endpointUrl) ||
            oldBucket != next.bucketName);

    // Always inspect the target bucket: even a first-time setup or a re-save
    // of the same endpoint/bucket must not silently overwrite or upload into
    // a bucket holding a foreign vault's keystore.
    final KeystoreIdentity? newRemote;
    try {
      newRemote = await _probeConfig(next);
    } on Exception catch (e) {
      throw StorageException(
        message: '无法校验新存储中的恢复密钥，请检查配置后重试',
        cause: e,
      );
    }
    final newRemoteHasKeystore = newRemote != null;
    final remoteMatchesLocal = newRemote != null &&
        localIdentity != null &&
        localIdentity.matches(newRemote);

    var oldRemoteHasKeystore = false;
    var oldProbeFailed = false;
    if (targetChanged && oldCreds != null) {
      try {
        oldRemoteHasKeystore = await _probeConfig(
              StorageConfig(
                endpointUrl: oldEndpoint,
                bucketName: oldBucket,
                region: oldRegion ?? 'default',
                accessKey: oldCreds.accessKey,
                secretKey: oldCreds.secretKey,
                usePathStyle: oldUsePathStyle ?? true,
                updatedAt: 0,
              ),
            ) !=
            null;
      } on Exception {
        oldProbeFailed = true;
      }
    }

    return S3StorageChangeAssessment(
      targetChanged: targetChanged,
      oldRemoteHasKeystore: oldRemoteHasKeystore,
      newRemoteHasKeystore: newRemoteHasKeystore,
      localHasVault: localHasVault,
      localHasVaultMaterial: localHasVaultMaterial,
      remoteMatchesLocal: remoteMatchesLocal,
      oldProbeFailed: oldProbeFailed,
      hasSavedTarget: hasSaved,
    );
  }

  static String _normalizeEndpoint(String endpoint) {
    final uri = Uri.tryParse(endpoint.trim());
    if (uri == null) {
      return endpoint.trim().replaceAll(RegExp(r'/+$'), '').toLowerCase();
    }
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final isDefaultPort = (scheme == 'https' && uri.port == 443) ||
        (scheme == 'http' && uri.port == 80);
    final port = uri.hasPort && !isDefaultPort ? ':${uri.port}' : '';
    final path = uri.path == '/' ? '' : uri.path.replaceAll(RegExp(r'/+$'), '');
    return '$scheme://$host$port$path';
  }
}

final s3StorageChangeGuardProvider = Provider<S3StorageChangeGuard>((ref) {
  return S3StorageChangeGuard(
    ref.watch(credentialServiceProvider),
    clientFactory: ref.watch(s3ClientFactoryProvider),
  );
});
