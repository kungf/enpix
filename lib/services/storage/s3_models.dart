/// Result of a HEAD request: user metadata plus size when the server
/// provided `Content-Length`.
class S3ObjectHead {
  const S3ObjectHead({required this.metadata, this.contentLength});

  final Map<String, String> metadata;
  final int? contentLength;
}

/// Minimal representation of an S3 object from ListObjects.
class S3Object {
  final String key;
  final int size;
  final String lastModified;

  const S3Object({
    required this.key,
    required this.size,
    required this.lastModified,
  });
}

/// One uploaded part of a multipart upload: its 1-based number and the
/// ETag the server returned when it was stored.
class S3Part {
  final int partNumber;
  final String etag;

  const S3Part(this.partNumber, this.etag);
}

/// Correlated object keys for one device prefix and one file id.
class S3KeySet {
  const S3KeySet({
    required this.deviceId,
    required this.originalKey,
    required this.thumbnailKey,
    required this.previewKey,
  });

  final String? deviceId;
  final String originalKey;
  final String thumbnailKey;
  final String previewKey;
}
