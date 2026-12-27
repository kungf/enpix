import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:enpix/presentation/screens/cloud_gallery/cloud_gallery_controller.dart';
import 'package:enpix/services/cloud/cloud_media_repository.dart';
import 'package:enpix/services/cloud/cloud_trash_maintenance.dart';
import 'package:enpix/services/cloud/cloud_trash_repository.dart';
import 'package:enpix/services/cloud/photo_saver.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/services/thumbnail/thumbnail_loader.dart';

/// Server-side trash moves, restore, and expiry cleanup.
final cloudTrashRepositoryProvider = Provider<CloudTrashRepository>((ref) {
  final config = ref.watch(s3ConfigServiceProvider);
  return CloudTrashRepository(
    s3: ref.watch(s3ServiceProvider),
    ensureConfigured: () async =>
        await config.ensureConfigured() == S3ConfigResult.configured,
  );
});

/// Test seam for recycle-bin UI flows.
final cloudTrashGatewayProvider = Provider<CloudTrashGateway>((ref) {
  return ref.watch(cloudTrashRepositoryProvider);
});

/// Cloud object access (list, decrypt, verify, move-to-trash).
final cloudMediaRepositoryProvider = Provider<CloudMediaRepository>((ref) {
  final creds = ref.watch(credentialServiceProvider);
  return CloudMediaRepository(
    s3: ref.watch(s3ServiceProvider),
    crypto: ref.watch(cryptoServiceProvider),
    sessionMasterKey: () => creds.sessionMasterKey,
    store: ref.watch(thumbnailStoreProvider),
    trash: ref.watch(cloudTrashRepositoryProvider),
  );
});

/// Startup cleanup for expired trash items; also drops upload-tracker links
/// so expired backups do not keep local photos marked as backed up.
final cloudTrashMaintenanceProvider = Provider<CloudTrashMaintenance>((ref) {
  final config = ref.watch(s3ConfigServiceProvider);
  return CloudTrashMaintenance(
    gateway: ref.watch(cloudTrashGatewayProvider),
    tracker: ref.watch(uploadTrackerProvider),
    ensureConfigured: config.ensureConfigured,
    isSessionActive: () => ref.read(credentialServiceProvider).isSessionActive,
    onPurged: (fileIds) async {
      ref.read(timelineRefreshTickProvider.notifier).state++;
    },
  );
});

/// Writes decrypted photos into the system library.
final photoSaverProvider = Provider<PhotoSaver>((ref) {
  return GalPhotoSaver(tempStore: ref.watch(decryptedMediaTempStoreProvider));
});

/// Cloud gallery state — listings, selection, delete, save-to-album.
final cloudGalleryControllerProvider =
    StateNotifierProvider<CloudGalleryController, CloudGalleryState>((ref) {
  final config = ref.watch(s3ConfigServiceProvider);
  return CloudGalleryController(
    repository: ref.watch(cloudMediaRepositoryProvider),
    photoSaver: ref.watch(photoSaverProvider),
    ensureConfigured: config.ensureConfigured,
    onDeleted: (fileIds) async {
      // Cloud delete moves items to trash; downgrade their records so they
      // cannot authorize local deletion until restored.
      await ref.read(uploadTrackerProvider).markTrashedByFileIds(fileIds);
      ref.read(timelineRefreshTickProvider.notifier).state++;
    },
  );
});

/// Shown in cloud surfaces while the KEK session is locked.
const String kCloudSessionLockedMessage = '会话已锁定，请先解锁';

/// Clears decrypted cloud thumbnails from memory and drops cloud gallery
/// state whenever the session locks or the vault contents are replaced.
void clearCloudSession(WidgetRef ref, {String message = ''}) {
  ref.read(cloudThumbnailLoaderProvider).clear();
  ref
      .read(cloudGalleryControllerProvider.notifier)
      .clearSessionData(message: message);
  unawaited(ref.read(decryptedMediaTempStoreProvider).purgeAll());
}

/// Clears the cloud session only when the gallery still holds state, so a
/// later listener cannot overwrite a reset/restore message.
void clearCloudSessionIfLoaded(WidgetRef ref, {String message = ''}) {
  final current = ref.read(cloudGalleryControllerProvider);
  final hasState = current.allDays.isNotEmpty ||
      current.selectedKeys.isNotEmpty ||
      current.isWorking ||
      current.isOffline;
  if (!hasState) return;
  clearCloudSession(ref, message: message);
}
