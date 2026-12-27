import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:logging/logging.dart';
import 'package:photo_manager/photo_manager.dart';
import 'biometric/biometric_service.dart';
import 'crypto/crypto_service.dart';
import 'crypto/credential_service.dart';
import 'media/photo_permission_service.dart';
import 'network/network_guard.dart';
import 'onboarding/onboarding_service.dart';
import 'settings/upload_settings_provider.dart';
import 'release/space_release_service.dart';
import 'storage/s3_provider_presets.dart';
import 'storage/s3_service.dart';
import 'upload/upload_tracker.dart';
import 'cache/file_thumbnail_store.dart';
import 'cache/thumbnail_store.dart';
import 'ttl/ttl_engine.dart';
import 'session/decrypted_media_temp_store.dart';
import 'upload/asset_thumbnail_provider.dart';
import 'upload/upload_service.dart';
import 'upload/backup_manager.dart';
import 'upload/backup_task.dart';
import 'device_service.dart';

/// Shared singleton services — created once, shared across all screens.
/// This ensures the CredentialService session set in SettingsScreen is
/// visible to LocalGalleryScreen's upload flow.

final cryptoServiceProvider = Provider<CryptoService>((ref) => CryptoService());

final deviceServiceProvider = Provider<DeviceService>((ref) => DeviceService());

final credentialServiceProvider = Provider<CredentialService>((ref) {
  // Vault keys must stay on this device (no iCloud/encrypted-backup
  // migration) and prefer Android's encrypted storage with a clean reset on
  // Keystore errors.
  const storage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.unlocked_this_device,
    ),
    aOptions: AndroidOptions(
      encryptedSharedPreferences: true,
      resetOnError: true,
    ),
  );
  return CredentialService(
    ref.watch(cryptoServiceProvider),
    storage,
    biometric: LocalAuthBiometric(),
  );
});

final s3ServiceProvider = Provider<S3Service>((ref) => S3Service());

/// Factory for short-lived S3 clients (connection tests/guards) that should
/// not mutate the shared [s3ServiceProvider] configuration.
typedef S3ClientFactory = S3Service Function();

final s3ClientFactoryProvider = Provider<S3ClientFactory>((ref) {
  return () => S3Service();
});

/// Bundled S3 provider presets (MinIO, AWS, Aliyun OSS, Tencent COS, TOS).
final s3ProviderCatalogProvider = FutureProvider<S3ProviderCatalog>((ref) {
  return S3ProviderCatalog.load();
});

final uploadTrackerProvider = Provider<UploadTracker>((ref) => UploadTracker());

final thumbnailStoreProvider = Provider<ThumbnailStore>((ref) {
  final store = FileThumbnailStore();
  ref.onDispose(store.dispose);
  return store;
});

final ttlEngineProvider = Provider<TtlEngine>((ref) {
  return TtlEngine(ref.watch(uploadTrackerProvider));
});

/// Manual local-original release with verified-backup checks.
final spaceReleaseServiceProvider = Provider<SpaceReleaseService>((ref) {
  return SpaceReleaseService(tracker: ref.watch(uploadTrackerProvider));
});

/// Loads a small JPEG thumbnail for a local asset id on the release screen.
typedef SpaceReleaseThumbnailLoader = Future<Uint8List?> Function(
  String assetId,
);

final spaceReleaseThumbnailProvider =
    Provider<SpaceReleaseThumbnailLoader>((ref) {
  return (assetId) async {
    final asset = await AssetEntity.fromId(assetId);
    if (asset == null) return null;
    return asset.thumbnailDataWithSize(
      const ThumbnailSize(256, 256),
      format: ThumbnailFormat.jpeg,
    );
  };
});

/// Incremented after local photo-library deletions so the gallery rescans.
final localLibraryRefreshTickProvider = StateProvider<int>((ref) => 0);

/// Manages decrypted temp files written for video playback and saving.
final decryptedMediaTempStoreProvider =
    Provider<DecryptedMediaTempStore>((ref) {
  return DecryptedMediaTempStore();
});

/// Enforces the WiFi-only upload setting. [wifiOnly] is read via ref.read
/// at check time so toggling the setting mid-backup takes effect on the
/// next batch without rebuilding the manager.
final networkGuardProvider = Provider<NetworkGuard>((ref) {
  return NetworkGuard(
    probe: ConnectivityPlusProbe(),
    wifiOnly: () => ref.read(uploadSettingsProvider).wifiOnly,
  );
});

/// Generates JPEG thumbnails/previews via the platform photo library
/// (supports HEIC, RAW, and video posters).
final assetThumbnailProvider = Provider<AssetThumbnailProvider>((ref) {
  return const PhotoManagerThumbnailProvider();
});

final backupManagerProvider =
    StateNotifierProvider<BackupManager, BackupTask>((ref) {
  return BackupManager(
    UploadService(
      ref.watch(cryptoServiceProvider),
      ref.watch(s3ServiceProvider),
    ),
    ref.watch(uploadTrackerProvider),
    ref.watch(thumbnailStoreProvider),
    ref.watch(credentialServiceProvider),
    ref.watch(s3ServiceProvider),
    ref.watch(deviceServiceProvider),
    ref.watch(networkGuardProvider),
    readSettings: () => ref.read(uploadSettingsProvider),
    thumbnailProvider: ref.watch(assetThumbnailProvider),
    crypto: ref.watch(cryptoServiceProvider),
  );
});

/// Incremented to signal that the KEK session state (unlock/lock) may have
/// changed, so widgets watching it rebuild to reflect the new state. Bridges
/// the non-reactive [CredentialService] session to Riverpod.
final sessionTickProvider = StateProvider<int>((ref) => 0);

/// Incremented after cloud-side deletions so the unified timeline reloads
/// upload records and asset↔file links.
final timelineRefreshTickProvider = StateProvider<int>((ref) => 0);

/// Incremented whenever the Settings tab becomes visible. The tab is kept
/// alive inside an IndexedStack, so sections holding derived state (like the
/// thumbnail cache size) listen to this to refresh on entry.
final settingsVisibleTickProvider = StateProvider<int>((ref) => 0);

/// Persists whether the first-run onboarding has been completed.
final onboardingServiceProvider = Provider<OnboardingService>((ref) {
  return OnboardingService(const FlutterSecureStorage());
});

/// Requests photo-library access during onboarding (overridable in tests).
final photoPermissionServiceProvider = Provider<PhotoPermissionService>((ref) {
  return PhotoManagerPermissionService();
});

/// Starts the first full backup once onboarding completes.
typedef BackupStarter = Future<void> Function();

final backupStarterProvider = Provider<BackupStarter>((ref) {
  final log = Logger('BackupStarter');
  return () async {
    final manager = ref.read(backupManagerProvider.notifier);
    try {
      await manager.startFull();
    } catch (e, st) {
      log.warning('Backup failed to start', e, st);
      manager.stop();
      manager.reset();
    }
  };
});
