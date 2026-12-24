import 'dart:convert';
import 'dart:typed_data';

import '../storage/s3_config_service.dart';
import '../storage/s3_service.dart';
import 'credential_service.dart';

/// Fixed S3 paths under the system prefix.
const keystorePath = 'enpix/.sys/keystore';
const warningPath = 'enpix/.sys/WARNING';

/// Whether the configured bucket already contains a vault keystore.
/// Returns false when S3 is not configured. Propagates S3 errors so callers
/// can refuse to overwrite blind.
Future<bool> hasRemoteKeystore({
  required S3Service s3,
  required S3ConfigService configService,
}) async {
  final result = await configService.ensureConfigured(force: true);
  if (result != S3ConfigResult.configured) return false;
  // Strict check: only 404 means "no keystore". A 403 is unknown and must
  // throw so callers never overwrite an existing vault blind.
  return s3.objectExistsStrict(keystorePath);
}

/// Uploads the password-wrapped keystore to S3 so the user can recover with
/// their encryption password on a new device. Marks the upload pending before
/// the first PUT and clears it only after both objects are written, so a
/// failed/interrupted sync is retried on the next unlock/startup.
Future<void> syncKeystoreToS3({
  required CredentialService cred,
  required S3Service s3,
}) async {
  await cred.markKeystoreSyncPending();
  final payload = await cred.buildKeystorePayload();
  await s3.putObject(keystorePath, payload);
  await s3.putObject(
    warningPath,
    Uint8List.fromList(
      utf8.encode(
        '⚠️ 请勿删除此目录下的文件\n'
        '这些是数据恢复凭证。删除后将无法通过加密密码找回加密数据。',
      ),
    ),
  );
  await cred.clearKeystoreSyncPending();
}
