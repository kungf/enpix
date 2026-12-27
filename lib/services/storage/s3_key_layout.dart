/// Segment names and suffixes in the Enpix S3 object-key layout:
/// `enpix/{prefix?}/{deviceId}/{kind}/YYYYMMDD/{fileId}{suffix}`.
const String kEnpixRoot = 'enpix';
const String kOriginalsSegment = 'files';
const String kThumbnailsSegment = 'thumbs';
const String kPreviewsSegment = 'previews';
const String kDebugSegment = 'debug';
const String kEncryptedSuffix = '.enc';
const String kThumbnailSuffix = '_thumb.enc';
const String kPreviewSuffix = '_preview.enc';

/// Reserved segment for the cloud recycle bin inside the app-owned `enpix/`
/// namespace, e.g. `enpix/.trash/{prefix?}/{deviceId}/files/...`.
const String kTrashSegment = '.trash';
const String kTrashPrefix = '$kEnpixRoot/$kTrashSegment/';

/// Prefixes an active object key with the recycle-bin namespace.
String trashKeyFor(String key) {
  if (!key.startsWith('$kEnpixRoot/')) {
    throw ArgumentError.value(key, 'key', 'must be under enpix/');
  }
  final relative = key.substring(kEnpixRoot.length + 1);
  if (relative.isEmpty || relative.startsWith('$kTrashSegment/')) {
    throw ArgumentError.value(key, 'key', 'invalid active key');
  }
  return '$kTrashPrefix$relative';
}

/// Returns the original (non-trash) key for a trashed object key, or null
/// when [trashKey] is not in the Enpix recycle-bin namespace.
String? logicalKeyForTrash(String trashKey) {
  if (!trashKey.startsWith(kTrashPrefix)) return null;
  final relative = trashKey.substring(kTrashPrefix.length);
  if (relative.isEmpty || relative.startsWith('$kTrashSegment/')) return null;
  return '$kEnpixRoot/$relative';
}
