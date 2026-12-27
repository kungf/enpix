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
