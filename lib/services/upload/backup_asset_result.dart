import 'dart:typed_data';

/// Outcome of processing one asset in a backup run.
class AssetResult {
  final String assetId;
  final String fileName;
  final bool success;
  final bool remoteExists;
  final int size;
  final Uint8List? thumbData;
  final String? thumbnailKey;
  final String? error;
  final String? fileHash;
  final DateTime? createdAt;
  final DateTime? uploadedAt;
  final String? mimeType;
  final int? originalSize;
  final bool isVideo;

  const AssetResult({
    required this.assetId,
    required this.fileName,
    required this.success,
    this.remoteExists = false,
    this.size = 0,
    this.thumbData,
    this.thumbnailKey,
    this.error,
    this.fileHash,
    this.createdAt,
    this.uploadedAt,
    this.mimeType,
    this.originalSize,
    this.isVideo = false,
  });
}
