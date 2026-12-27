import 'dart:math' as math;
import 'dart:typed_data';

/// Image MIME types Flutter's built-in codecs can display directly.
const Set<String> _webSafeImageMimes = {
  'image/jpeg',
  'image/jpg',
  'image/png',
  'image/gif',
  'image/webp',
  'image/bmp',
};

const Map<String, String> _extensionToMime = {
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'png': 'image/png',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'bmp': 'image/bmp',
  'heic': 'image/heic',
  'heif': 'image/heif',
  'tif': 'image/tiff',
  'tiff': 'image/tiff',
  'dng': 'image/x-adobe-dng',
  'raw': 'image/x-raw',
  'mov': 'video/quicktime',
  'mp4': 'video/mp4',
  'm4v': 'video/x-m4v',
  'webm': 'video/webm',
  '3gp': 'video/3gpp',
  'mkv': 'video/x-matroska',
  'avi': 'video/x-msvideo',
};

const Map<String, String> _mimeToExtension = {
  'image/jpeg': 'jpg',
  'image/jpg': 'jpg',
  'image/png': 'png',
  'image/gif': 'gif',
  'image/webp': 'webp',
  'image/bmp': 'bmp',
  'image/heic': 'heic',
  'image/heif': 'heif',
  'image/tiff': 'tiff',
  'image/x-adobe-dng': 'dng',
  'image/x-raw': 'raw',
  'video/quicktime': 'mov',
  'video/mp4': 'mp4',
  'video/x-m4v': 'm4v',
  'video/webm': 'webm',
  'video/3gpp': '3gp',
  'video/x-matroska': 'mkv',
  'video/x-msvideo': 'avi',
};

const Set<String> _nonPreviewImageExtensions = {
  'heic',
  'heif',
  'tif',
  'tiff',
  'dng',
  'raw',
};

/// ISO-BMFF brands that identify the HEIF/AVIF image family (not MP4/MOV).
const Set<String> _heifBrands = {
  'heic',
  'heix',
  'hevc',
  'hevx',
  'heim',
  'heis',
  'hevm',
  'hevs',
  'mif1',
  'msf1',
  'avif',
  'avis',
};

bool isVideoMimeType(String? mimeType) =>
    mimeType?.trim().toLowerCase().startsWith('video/') ?? false;

bool isVideoFileName(String? fileName) {
  final ext = _extensionOf(fileName);
  return _extensionToMime[ext]?.startsWith('video/') ?? false;
}

String _extensionOf(String? fileName) {
  if (fileName == null) return '';
  final slash = fileName.lastIndexOf('/');
  final base = slash >= 0 ? fileName.substring(slash + 1) : fileName;
  final dot = base.lastIndexOf('.');
  if (dot < 0 || dot == base.length - 1) return '';
  return base.substring(dot + 1).toLowerCase();
}

/// Resolves the best MIME type from metadata, extension, or media kind.
String resolveMimeType({
  required bool isVideo,
  String? mimeType,
  String? fileName,
}) {
  final explicit = mimeType?.trim().toLowerCase();
  if (explicit != null && explicit.isNotEmpty) return explicit;
  final fromExtension = _extensionToMime[_extensionOf(fileName)];
  if (fromExtension != null) return fromExtension;
  return isVideo ? 'video/mp4' : 'image/jpeg';
}

/// Whether a photo needs a JPEG preview alongside the encrypted original.
///
/// HEIC/HEIF, RAW, TIFF, and unknown image formats are not reliably decodable
/// by Flutter on every platform, so the native photo library also produces a
/// bounded JPEG preview for the cloud viewer.
bool requiresJpegPreview(
  Uint8List bytes, {
  String? mimeType,
  String? fileName,
  bool isVideo = false,
}) {
  final mime = mimeType?.trim().toLowerCase();
  if (isVideo || isVideoMimeType(mime) || isVideoFileName(fileName)) {
    return false;
  }
  // Trust the bytes first: a HEIC file can carry a generic/default MIME.
  if (_isHeifBytes(bytes)) return true;
  if (_isWebSafeBytes(bytes)) return false;
  if (mime != null && mime.isNotEmpty) {
    if (_webSafeImageMimes.contains(mime)) {
      // Real web-safe files matched the byte signature above. A web-safe
      // MIME paired with non-web-safe bytes of real size is a default or
      // mislabel (e.g. RAW/TIFF on iOS where asset.mimeType is null).
      return bytes.length >= 12;
    }
    if (mime.startsWith('image/')) return true;
    if (mime != 'application/octet-stream' && mime != 'binary/octet-stream') {
      return false;
    }
  }
  return _nonPreviewImageExtensions.contains(_extensionOf(fileName));
}

/// Whether metadata alone suggests a JPEG preview object may exist for an
/// original (used by the cloud viewer before HEADing `/previews/`).
bool mayNeedJpegPreview({String? mimeType, String? fileName}) {
  final mime = mimeType?.trim().toLowerCase();
  if (isVideoMimeType(mime) || isVideoFileName(fileName)) return false;
  final ext = _extensionOf(fileName);
  if (_nonPreviewImageExtensions.contains(ext)) return true;
  if (mime != null && mime.isNotEmpty) {
    if (_webSafeImageMimes.contains(mime)) return false;
    if (mime.startsWith('image/')) return true;
    if (mime != 'application/octet-stream' && mime != 'binary/octet-stream') {
      return false;
    }
  }
  final fromExtension = _extensionToMime[ext];
  if (fromExtension != null && fromExtension.startsWith('image/')) {
    return !_webSafeImageMimes.contains(fromExtension);
  }
  return false;
}

/// Extension (without the dot) for a temp file playing/saving decrypted media.
///
/// Only known image/video extensions are accepted so untrusted metadata
/// cannot influence the temp file name.
String extensionForMedia({
  String? fileName,
  String? mimeType,
  bool isVideo = false,
}) {
  final fromName = _extensionOf(fileName);
  if (_extensionToMime.containsKey(fromName)) return fromName;
  final mime = mimeType?.trim().toLowerCase();
  if (mime != null && mime.isNotEmpty) {
    final mapped = _mimeToExtension[mime];
    if (mapped != null) return mapped;
    if (mime.startsWith('video/')) return 'mp4';
    if (mime.startsWith('image/')) return 'jpg';
  }
  return isVideo ? 'mp4' : 'bin';
}

bool _isWebSafeBytes(Uint8List bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return true; // JPEG
  }
  if (bytes.length >= 4 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return true; // PNG
  }
  if (bytes.length >= 6 && _asciiAt(bytes, 0, 'GIF8')) return true;
  if (bytes.length >= 12 &&
      _asciiAt(bytes, 0, 'RIFF') &&
      _asciiAt(bytes, 8, 'WEBP')) {
    return true;
  }
  if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
    return true; // BMP
  }
  return false;
}

/// True when the bytes are an ISO-BMFF HEIF/HEIC/AVIF file. MP4/MOV files
/// also start with `ftyp` but use video brands such as `qt  ` / `isom`.
bool _isHeifBytes(Uint8List bytes) {
  if (bytes.length < 12 || !_asciiAt(bytes, 4, 'ftyp')) return false;
  if (_isHeifBrand(_brandAt(bytes, 8))) return true;
  final boxSize =
      (bytes[0] << 24) | (bytes[1] << 16) | (bytes[2] << 8) | bytes[3];
  final end = boxSize >= 16 ? math.min(boxSize, bytes.length) : bytes.length;
  for (var offset = 16; offset + 4 <= end; offset += 4) {
    if (_isHeifBrand(_brandAt(bytes, offset))) return true;
  }
  return false;
}

String _brandAt(Uint8List bytes, int offset) =>
    String.fromCharCodes(bytes.sublist(offset, offset + 4));

bool _isHeifBrand(String brand) => _heifBrands.contains(brand);

bool _asciiAt(Uint8List bytes, int offset, String text) {
  if (offset + text.length > bytes.length) return false;
  for (var i = 0; i < text.length; i++) {
    if (bytes[offset + i] != text.codeUnitAt(i)) return false;
  }
  return true;
}
