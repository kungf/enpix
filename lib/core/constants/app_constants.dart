class AppConstants {
  AppConstants._();
  static const String appName = 'Enpix';
  static const String appVersion = '0.1.0';
  static const int defaultTimeTtlDays = 30;
  static const double defaultSizeThresholdGb = 100.0;
  static const int defaultChunkSizeBytes = 8 * 1024 * 1024;
  static const int thumbnailMaxWidth = 512;
  static const int thumbnailMaxHeight = 512;
  static const int thumbnailQuality = 85;

  /// JPEG preview bounds for formats Flutter cannot decode directly (HEIC,
  /// RAW, TIFF) so the cloud viewer has a fast, portable image to display.
  static const int previewMaxWidth = 2048;
  static const int previewMaxHeight = 2048;
  static const int previewQuality = 90;

  /// Upper bound for media read into memory and encrypted as one buffer.
  /// Video uploads are serialized and larger files are rejected with a
  /// friendly error until streaming encryption lands.
  static const int maxInMemoryUploadBytes = 64 * 1024 * 1024;

  /// Upper bound for cloud originals downloaded for viewing or saving.
  static const int maxInMemoryDownloadBytes = 64 * 1024 * 1024;

  /// Upper bound for encrypted/decrypted JPEG preview objects.
  static const int maxPreviewBytes = 10 * 1024 * 1024;
  static const double defaultCacheMaxSizeGb = 2.0;
  static const int s3MultipartMinSizeBytes = 16 * 1024 * 1024;
  static const int s3MultipartPartSizeBytes = 8 * 1024 * 1024;

  /// True in integration test mode, skips photo permission dialog.
  static const bool isIntegrationTest =
      bool.fromEnvironment('INTEGRATION_TEST');
}
