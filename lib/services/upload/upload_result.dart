import 'dart:typed_data';

class UploadResult {
  final bool success;
  final String? s3Key;
  final String? thumbnailKey;
  final String? fileHash;
  final int? size;
  final Uint8List? thumbData;
  final String? error;
  final bool remoteExists;

  UploadResult._({
    required this.success,
    this.s3Key,
    this.thumbnailKey,
    this.fileHash,
    this.size,
    this.thumbData,
    this.error,
    this.remoteExists = false,
  });

  factory UploadResult.success(
    String key,
    String hash,
    int size, {
    Uint8List? thumbData,
    String? thumbnailKey,
  }) =>
      UploadResult._(
        success: true,
        s3Key: key,
        thumbnailKey: thumbnailKey,
        fileHash: hash,
        size: size,
        thumbData: thumbData,
      );

  factory UploadResult.remoteExists(
    String key,
    String hash, {
    Uint8List? thumbData,
    String? thumbnailKey,
  }) =>
      UploadResult._(
        success: true,
        s3Key: key,
        thumbnailKey: thumbnailKey,
        fileHash: hash,
        thumbData: thumbData,
        remoteExists: true,
      );

  factory UploadResult.error(String msg) =>
      UploadResult._(success: false, error: msg);
}

/// Thrown by [UploadService.upload] when the caller's [isCancelled] callback
/// returns true.  Catch this in backup loops to abort the current upload
/// without marking it as failed.
class UploadCancelledException implements Exception {
  const UploadCancelledException();
}
