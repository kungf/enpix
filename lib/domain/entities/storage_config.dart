class StorageConfig {
  final String endpointUrl;
  final String bucketName;
  final String region;
  final String accessKey;
  final String secretKey;
  final int updatedAt;

  /// Use `endpoint/bucket/key` requests instead of `bucket.endpoint/key`.
  /// Defaults to true to preserve behavior for existing saved configs.
  final bool usePathStyle;

  const StorageConfig({
    required this.endpointUrl,
    required this.bucketName,
    required this.region,
    required this.accessKey,
    required this.secretKey,
    required this.updatedAt,
    this.usePathStyle = true,
  });
}
