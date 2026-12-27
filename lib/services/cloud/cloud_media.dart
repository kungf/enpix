import 'package:enpix/services/cache/thumbnail_record.dart';
import 'package:enpix/services/storage/s3_key_layout.dart';
import 'package:enpix/services/storage/s3_service.dart';

export 'package:enpix/services/storage/s3_key_layout.dart';

/// Parsed identity of a backed-up object, recovered from its S3 key.
///
/// Key layout written by [S3Service.generateThumbKey]:
/// `enpix/{prefix?}/{deviceId}/thumbs/YYYYMMDD/{fileId}_thumb.enc`
class CloudMediaKey {
  const CloudMediaKey({
    required this.fileId,
    required this.deviceId,
    required this.createdAt,
  });

  final String fileId;
  final String deviceId;
  final DateTime createdAt;

  /// Parses a thumbnail key. Returns null for any key that is not a
  /// well-formed thumbnail object — callers skip those.
  static CloudMediaKey? parse(String key) {
    if (!key.endsWith(kThumbnailSuffix)) return null;
    final parts = key.split('/');
    if (parts.length < 4 || parts.first != kEnpixRoot) return null;
    if (parts.contains(kTrashSegment)) return null;
    if (!parts.every(_isSafeSegment)) return null;

    // The thumbnail kind segment sits right before date/file, so prefixes
    // that happen to contain a "thumbs" segment cannot confuse the parse.
    final thumbsIndex = parts.length - 3;
    if (parts[thumbsIndex] != kThumbnailsSegment) return null;

    final fileName = parts.last;
    final fileId =
        fileName.substring(0, fileName.length - kThumbnailSuffix.length);
    if (fileId.isEmpty) return null;

    final createdAt = _parseDate(parts[thumbsIndex + 1]);
    if (createdAt == null) return null;

    return CloudMediaKey(
      fileId: fileId,
      deviceId: parts[thumbsIndex - 1],
      createdAt: createdAt,
    );
  }

  /// Parses an 8-digit `YYYYMMDD` segment, rejecting impossible dates.
  static DateTime? _parseDate(String segment) {
    if (segment.length != 8) return null;
    final value = int.tryParse(segment);
    if (value == null) return null;
    final year = value ~/ 10000;
    final month = (value ~/ 100) % 100;
    final day = value % 100;
    if (month < 1 || month > 12 || day < 1 || day > 31) return null;
    final date = DateTime(year, month, day);
    // Reject overflow like 20260231 → March 3.
    if (date.month != month || date.day != day) return null;
    return date;
  }

  /// Rejects empty, dot, backslash, and control-character path segments.
  static bool _isSafeSegment(String segment) {
    if (segment.isEmpty || segment == '.' || segment == '..') return false;
    for (final unit in segment.codeUnits) {
      if (unit == 0x5C || unit < 0x20 || unit == 0x7F) return false;
    }
    return true;
  }
}

/// A backed-up photo as seen from the cloud: its encrypted thumbnail plus
/// everything needed to derive the original object's key.
class CloudMedia {
  const CloudMedia({
    required this.fileId,
    required this.thumbnailKey,
    required this.originalKey,
    required this.deviceId,
    required this.createdAt,
    required this.thumbnailSize,
    this.uploadedAt,
    this.isVideo = false,
    this.mimeType,
  });

  final String fileId;
  final String thumbnailKey;

  /// Encrypted original object key — derived by swapping the `thumbs`
  /// segment for `files` and dropping the `_thumb` suffix.
  final String originalKey;
  final String deviceId;
  final DateTime createdAt;
  final int thumbnailSize;
  final bool isVideo;
  final String? mimeType;

  /// Upload time from the S3 listing (`LastModified`), when available.
  final DateTime? uploadedAt;

  /// Encrypted JPEG viewing preview key, or null when the key layout does
  /// not carry one.
  String? get previewKey => previewKeyFor(thumbnailKey);

  CloudMedia copyWith({bool? isVideo, String? mimeType}) => CloudMedia(
        fileId: fileId,
        thumbnailKey: thumbnailKey,
        originalKey: originalKey,
        deviceId: deviceId,
        createdAt: createdAt,
        thumbnailSize: thumbnailSize,
        uploadedAt: uploadedAt,
        isVideo: isVideo ?? this.isVideo,
        mimeType: mimeType ?? this.mimeType,
      );

  /// `YYYY-MM-DD`, used to group items by day.
  String get dateKey => formatDateKey(createdAt);

  /// Builds a cloud item from a listed thumbnail object.
  /// Returns null when the key does not match the expected layout.
  static CloudMedia? fromObject(S3Object object) {
    final parsed = CloudMediaKey.parse(object.key);
    if (parsed == null) return null;
    final originalKey = originalKeyFor(object.key);
    if (originalKey == null) return null;
    return CloudMedia(
      fileId: parsed.fileId,
      thumbnailKey: object.key,
      originalKey: originalKey,
      deviceId: parsed.deviceId,
      createdAt: parsed.createdAt,
      thumbnailSize: object.size,
      uploadedAt: DateTime.tryParse(object.lastModified),
    );
  }

  /// Builds a cloud item from a cached thumbnail record, without S3.
  ///
  /// Returns null when the record has no usable thumbnail key (legacy
  /// entries) or that key does not match the record's file id.
  static CloudMedia? fromRecord(ThumbnailRecord record) {
    final thumbnailKey = record.thumbnailKey;
    if (thumbnailKey == null) return null;
    final parsed = CloudMediaKey.parse(thumbnailKey);
    if (parsed == null || parsed.fileId != record.fileId) return null;
    final originalKey = originalKeyFor(thumbnailKey);
    if (originalKey == null) return null;
    final createdAtMs = record.createdAtMs;
    final uploadedAtMs = record.uploadedAtMs;
    return CloudMedia(
      fileId: record.fileId,
      thumbnailKey: thumbnailKey,
      originalKey: originalKey,
      deviceId: parsed.deviceId,
      createdAt: createdAtMs != null
          ? DateTime.fromMillisecondsSinceEpoch(createdAtMs)
          : parsed.createdAt,
      thumbnailSize: record.thumbnailSize,
      uploadedAt: uploadedAtMs != null
          ? DateTime.fromMillisecondsSinceEpoch(uploadedAtMs)
          : null,
      isVideo:
          record.isVideo || (record.mimeType?.startsWith('video/') ?? false),
      mimeType: record.mimeType,
    );
  }

  /// Derives the original object key from a thumbnail key.
  static String? originalKeyFor(String thumbnailKey) {
    final derived =
        _deriveKey(thumbnailKey, kOriginalsSegment, kEncryptedSuffix);
    return derived;
  }

  /// Derives the encrypted JPEG preview key from a thumbnail key.
  static String? previewKeyFor(String thumbnailKey) {
    return _deriveKey(thumbnailKey, kPreviewsSegment, kPreviewSuffix);
  }

  static String? _deriveKey(
    String thumbnailKey,
    String kindSegment,
    String suffix,
  ) {
    final parsed = CloudMediaKey.parse(thumbnailKey);
    if (parsed == null) return null;
    final parts = thumbnailKey.split('/');
    final thumbsIndex = parts.length - 3;
    final base = parts.sublist(0, thumbsIndex).join('/');
    final date = parts[thumbsIndex + 1];
    return '$base/$kindSegment/$date/${parsed.fileId}$suffix';
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CloudMedia &&
          other.thumbnailKey == thumbnailKey &&
          other.originalKey == originalKey;

  @override
  int get hashCode => Object.hash(thumbnailKey, originalKey);
}

/// `YYYY-MM-DD` for grouping and stable section keys.
String formatDateKey(DateTime date) => '${date.year}-'
    '${date.month.toString().padLeft(2, '0')}-'
    '${date.day.toString().padLeft(2, '0')}';

/// One day's worth of cloud items.
class CloudMediaDay {
  const CloudMediaDay({
    required this.dateKey,
    required this.label,
    required this.items,
  });

  final String dateKey;
  final String label;
  final List<CloudMedia> items;
}
