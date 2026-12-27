import 'dart:convert';
import 'dart:typed_data';

import '../storage/s3_config_service.dart';
import '../storage/s3_service.dart';
import 'credential_service.dart';
import 'keystore_identity.dart';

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

/// Thrown when syncing the local keystore would overwrite a different
/// vault's keystore already present in the current storage target.
class KeystoreOverwriteBlockedException extends StateError {
  KeystoreOverwriteBlockedException([super.message = '新存储中已有恢复密钥，已阻止覆盖']);
}

/// Uploads the password-wrapped keystore to S3 so the user can recover with
/// their encryption password on a new device. Marks the upload pending before
/// the first PUT and clears it only after both objects are written, so a
/// failed/interrupted sync is retried on the next unlock/startup.
///
/// Set [skipIfRemoteExists] for migration to a newly selected bucket so a
/// keystore created there after the initial probe is never overwritten. It
/// uses a conditional `If-None-Match: *` PUT to close the probe→upload race.
///
/// Set [verifyRemoteIdentity] for retries of an existing target so a foreign
/// keystore that appeared in the meantime is never overwritten.
Future<void> syncKeystoreToS3({
  required CredentialService cred,
  required S3Service s3,
  bool skipIfRemoteExists = false,
  bool verifyRemoteIdentity = false,
}) async {
  if (await cred.isKeystoreOverwriteBlocked()) {
    throw KeystoreOverwriteBlockedException();
  }
  // Build before marking pending: missing password material should fail
  // without leaving a retry marker that can never succeed.
  final Uint8List payload;
  try {
    payload = await cred.buildKeystorePayload();
  } on StateError {
    await cred.clearKeystoreSyncPending();
    rethrow;
  }
  if (skipIfRemoteExists || verifyRemoteIdentity) {
    final exists = await s3.objectExistsStrict(keystorePath);
    if (exists) {
      if (skipIfRemoteExists) {
        throw KeystoreOverwriteBlockedException();
      }
      final remotePayload = await s3.getObject(keystorePath);
      final localId = KeystoreIdentity.fromPayload(payload);
      final remoteId = KeystoreIdentity.fromPayload(remotePayload);
      if (!localId.matches(remoteId)) {
        throw KeystoreOverwriteBlockedException();
      }
    }
  }
  await cred.markKeystoreSyncPending();
  try {
    if (skipIfRemoteExists) {
      final written = await s3.putObjectIfAbsent(keystorePath, payload);
      if (!written) throw KeystoreOverwriteBlockedException();
    } else {
      await s3.putObject(keystorePath, payload);
    }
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
  } on KeystoreOverwriteBlockedException {
    await cred.clearKeystoreSyncPending();
    rethrow;
  }
}
