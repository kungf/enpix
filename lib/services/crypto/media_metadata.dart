import 'dart:convert';
import 'dart:typed_data';

import 'package:enpix/services/crypto/crypto_service.dart';

/// S3 user-metadata header holding the encrypted media metadata payload.
const String kEncryptedMetadataHeader = 'x-amz-meta-encmeta';

/// Metadata key passed to [S3Service.putObject] (it prefixes `x-amz-meta-`).
const String kEncryptedMetadataKey = 'encmeta';

/// Upper bound for the plaintext metadata JSON. Keeps the encrypted,
/// base64-encoded S3 user metadata comfortably within the 2 KB header limit.
const int kMaxMediaMetadataBytes = 1024;

/// Media metadata that is encrypted before being written to S3.
///
/// S3 object headers only ever carry ciphertext (`x-amz-meta-encmeta`);
/// filename, MIME type, and media flags are recovered after decrypting with
/// the object's per-file DEK.
class MediaMetadata {
  const MediaMetadata({
    this.fileName,
    this.mimeType,
    this.isVideo = false,
    this.hasPreview = false,
  });

  static const int schemaVersion = 1;
  static const int maxFileNameLength = 128;
  static const int maxMimeTypeLength = 64;

  final String? fileName;
  final String? mimeType;
  final bool isVideo;
  final bool hasPreview;

  Map<String, Object?> toJson() => {
        'v': schemaVersion,
        if (fileName != null) 'filename': fileName,
        if (mimeType != null) 'mimetype': mimeType,
        'isvideo': isVideo,
        'haspreview': hasPreview,
      };

  /// Parses and validates a decrypted metadata JSON object.
  ///
  /// Throws [FormatException] for malformed or unsupported payloads.
  static MediaMetadata fromJson(Object? json) {
    if (json is! Map) {
      throw const FormatException('Media metadata must be a JSON object');
    }
    final version = json['v'];
    if (version is! int || version != schemaVersion) {
      throw FormatException('Unsupported media metadata version: $version');
    }

    final fileNameRaw = json['filename'];
    if (fileNameRaw != null && fileNameRaw is! String) {
      throw const FormatException('Media metadata filename must be a string');
    }
    final fileName = fileNameRaw as String?;

    final mimeRaw = json['mimetype'];
    if (mimeRaw != null && mimeRaw is! String) {
      throw const FormatException('Media metadata mimetype must be a string');
    }
    final mimeType = mimeRaw as String?;
    _validateFields(fileName: fileName, mimeType: mimeType);

    final isVideoRaw = json['isvideo'];
    if (isVideoRaw != null && isVideoRaw is! bool) {
      throw const FormatException('Media metadata isvideo must be a bool');
    }
    final hasPreviewRaw = json['haspreview'];
    if (hasPreviewRaw != null && hasPreviewRaw is! bool) {
      throw const FormatException('Media metadata haspreview must be a bool');
    }

    return MediaMetadata(
      fileName: fileName == null || fileName.isEmpty ? null : fileName,
      mimeType: mimeType == null || mimeType.isEmpty ? null : mimeType,
      isVideo: isVideoRaw as bool? ?? false,
      hasPreview: hasPreviewRaw as bool? ?? false,
    );
  }

  static void _validateFields({String? fileName, String? mimeType}) {
    if (fileName != null && fileName.length > maxFileNameLength) {
      throw const FormatException('Media metadata filename is too long');
    }
    if (mimeType != null && mimeType.length > maxMimeTypeLength) {
      throw const FormatException('Media metadata mimetype is too long');
    }
  }
}

/// Encrypts/decrypts [MediaMetadata] with a per-file DEK.
class MediaMetadataCodec {
  const MediaMetadataCodec(this._crypto);

  final CryptoService _crypto;

  Future<Uint8List> encrypt(MediaMetadata metadata, Uint8List dek) async {
    MediaMetadata._validateFields(
      fileName: metadata.fileName,
      mimeType: metadata.mimeType,
    );
    final plain =
        Uint8List.fromList(utf8.encode(jsonEncode(metadata.toJson())));
    if (plain.length > kMaxMediaMetadataBytes) {
      _crypto.secureFree(plain);
      throw const FormatException('Media metadata payload is too large');
    }
    try {
      return await _crypto.encrypt(plain, dek, _crypto.generateNonce());
    } finally {
      _crypto.secureFree(plain);
    }
  }

  Future<MediaMetadata> decrypt(Uint8List encrypted, Uint8List dek) async {
    final plain = await _crypto.decrypt(encrypted, dek);
    try {
      if (plain.length > kMaxMediaMetadataBytes) {
        throw const FormatException('Media metadata payload is too large');
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(plain, allowMalformed: false));
      } on FormatException catch (e) {
        throw FormatException('Media metadata is not valid JSON: $e');
      }
      return MediaMetadata.fromJson(decoded);
    } finally {
      _crypto.secureFree(plain);
    }
  }

  Future<String> encryptToBase64(MediaMetadata metadata, Uint8List dek) async {
    return CryptoService.b64Encode(await encrypt(metadata, dek));
  }

  Future<MediaMetadata> decryptFromBase64(String encoded, Uint8List dek) async {
    final Uint8List raw;
    try {
      raw = CryptoService.b64Decode(encoded);
    } on FormatException catch (e) {
      throw FormatException('Media metadata is not valid base64: $e');
    }
    return decrypt(raw, dek);
  }
}
