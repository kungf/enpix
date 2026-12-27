import 'dart:typed_data';

/// Immutable metadata for one locally cached cloud thumbnail.
///
/// The record is keyed by [fileId] (the content hash used in S3 keys) and
/// keeps the original photo's capture/upload times so a cache hit can be
/// rendered and grouped without contacting S3.
class ThumbnailRecord {
  const ThumbnailRecord({
    required this.fileId,
    required this.thumbnailSize,
    required this.cachedAtMs,
    required this.lastAccessedAtMs,
    this.thumbnailKey,
    this.assetId,
    this.fileName,
    this.mimeType,
    this.isVideo = false,
    this.createdAtMs,
    this.uploadedAtMs,
    this.originalSize,
  });

  final String fileId;

  /// Full S3 key of the encrypted thumbnail. Lets a cached entry be listed
  /// and opened without an S3 listing.
  final String? thumbnailKey;
  final String? assetId;
  final String? fileName;
  final String? mimeType;
  final bool isVideo;

  /// Capture time in epoch milliseconds.
  final int? createdAtMs;

  /// Upload time in epoch milliseconds.
  final int? uploadedAtMs;

  /// Plaintext size of the original photo in bytes.
  final int? originalSize;

  /// Encrypted size of the thumbnail object as stored locally.
  final int thumbnailSize;
  final int cachedAtMs;
  final int lastAccessedAtMs;

  /// Builds a record from a successful upload.
  ///
  /// Returns null when the upload produced no content hash or no thumbnail
  /// bytes (for example a video or an undecodable image).
  static ThumbnailRecord? fromUpload({
    required String? fileHash,
    required String? thumbnailKey,
    required String assetId,
    required String fileName,
    required String? mimeType,
    required DateTime? createdAt,
    required DateTime? uploadedAt,
    required int? originalSize,
    required Uint8List? thumbData,
    bool isVideo = false,
  }) {
    if (fileHash == null ||
        createdAt == null ||
        uploadedAt == null ||
        thumbData == null) {
      return null;
    }
    return ThumbnailRecord(
      fileId: fileHash,
      thumbnailKey: thumbnailKey,
      assetId: assetId,
      fileName: fileName,
      mimeType: mimeType ?? (isVideo ? 'video/mp4' : 'image/jpeg'),
      isVideo: isVideo,
      createdAtMs: createdAt.millisecondsSinceEpoch,
      uploadedAtMs: uploadedAt.millisecondsSinceEpoch,
      originalSize: originalSize,
      thumbnailSize: thumbData.length,
      cachedAtMs: uploadedAt.millisecondsSinceEpoch,
      lastAccessedAtMs: uploadedAt.millisecondsSinceEpoch,
    );
  }

  ThumbnailRecord copyWith({
    String? fileId,
    String? thumbnailKey,
    String? assetId,
    String? fileName,
    String? mimeType,
    bool? isVideo,
    int? createdAtMs,
    int? uploadedAtMs,
    int? originalSize,
    int? thumbnailSize,
    int? cachedAtMs,
    int? lastAccessedAtMs,
  }) {
    return ThumbnailRecord(
      fileId: fileId ?? this.fileId,
      thumbnailKey: thumbnailKey ?? this.thumbnailKey,
      assetId: assetId ?? this.assetId,
      fileName: fileName ?? this.fileName,
      mimeType: mimeType ?? this.mimeType,
      isVideo: isVideo ?? this.isVideo,
      createdAtMs: createdAtMs ?? this.createdAtMs,
      uploadedAtMs: uploadedAtMs ?? this.uploadedAtMs,
      originalSize: originalSize ?? this.originalSize,
      thumbnailSize: thumbnailSize ?? this.thumbnailSize,
      cachedAtMs: cachedAtMs ?? this.cachedAtMs,
      lastAccessedAtMs: lastAccessedAtMs ?? this.lastAccessedAtMs,
    );
  }

  /// Merges [incoming] without degrading more precise metadata.
  ///
  /// Uploads carry the exact capture/upload time; S3 keys only encode the
  /// capture date. A later cloud browse must not overwrite an exact timestamp
  /// with midnight, and existing identity fields win over missing ones.
  ThumbnailRecord mergedWith(ThumbnailRecord incoming) {
    return ThumbnailRecord(
      fileId: fileId,
      thumbnailKey: thumbnailKey ?? incoming.thumbnailKey,
      assetId: assetId ?? incoming.assetId,
      fileName: fileName ?? incoming.fileName,
      mimeType: mimeType ?? incoming.mimeType,
      isVideo: isVideo || incoming.isVideo,
      createdAtMs: _preferPrecise(createdAtMs, incoming.createdAtMs),
      uploadedAtMs: uploadedAtMs ?? incoming.uploadedAtMs,
      originalSize: originalSize ?? incoming.originalSize,
      thumbnailSize: incoming.thumbnailSize,
      cachedAtMs: incoming.cachedAtMs,
      lastAccessedAtMs: incoming.lastAccessedAtMs,
    );
  }

  Map<String, dynamic> toJson() => {
        'fileId': fileId,
        if (thumbnailKey != null) 'thumbnailKey': thumbnailKey,
        if (assetId != null) 'assetId': assetId,
        if (fileName != null) 'fileName': fileName,
        if (mimeType != null) 'mimeType': mimeType,
        if (isVideo) 'isVideo': true,
        if (createdAtMs != null) 'createdAtMs': createdAtMs,
        if (uploadedAtMs != null) 'uploadedAtMs': uploadedAtMs,
        if (originalSize != null) 'originalSize': originalSize,
        'thumbnailSize': thumbnailSize,
        'cachedAtMs': cachedAtMs,
        'lastAccessedAtMs': lastAccessedAtMs,
      };

  /// Returns null when the entry is malformed, so one bad record does not
  /// invalidate the rest of the index.
  static ThumbnailRecord? fromJson(Map<String, dynamic> json) {
    final fileId = json['fileId'];
    final thumbnailSize = json['thumbnailSize'];
    final cachedAtMs = json['cachedAtMs'];
    final lastAccessedAtMs = json['lastAccessedAtMs'];
    if (fileId is! String ||
        fileId.isEmpty ||
        thumbnailSize is! int ||
        thumbnailSize < 0 ||
        cachedAtMs is! int ||
        lastAccessedAtMs is! int) {
      return null;
    }
    return ThumbnailRecord(
      fileId: fileId,
      thumbnailKey: _string(json['thumbnailKey']),
      assetId: _string(json['assetId']),
      fileName: _string(json['fileName']),
      mimeType: _string(json['mimeType']),
      isVideo: json['isVideo'] == true ||
          (_string(json['mimeType'])?.startsWith('video/') ?? false),
      createdAtMs: _int(json['createdAtMs']),
      uploadedAtMs: _int(json['uploadedAtMs']),
      originalSize: _int(json['originalSize']),
      thumbnailSize: thumbnailSize,
      cachedAtMs: cachedAtMs,
      lastAccessedAtMs: lastAccessedAtMs,
    );
  }

  static int? _preferPrecise(int? existing, int? incoming) {
    if (existing == null) return incoming;
    if (incoming == null) return existing;
    if (_isMidnight(existing) && !_isMidnight(incoming)) return incoming;
    return existing;
  }

  static bool _isMidnight(int epochMs) {
    final date = DateTime.fromMillisecondsSinceEpoch(epochMs);
    return date.hour == 0 &&
        date.minute == 0 &&
        date.second == 0 &&
        date.millisecond == 0;
  }

  static String? _string(Object? value) => value is String ? value : null;

  static int? _int(Object? value) => value is int ? value : null;
}
