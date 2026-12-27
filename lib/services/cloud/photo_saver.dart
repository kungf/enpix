import 'dart:io';
import 'dart:typed_data';

import 'package:gal/gal.dart';

import 'package:enpix/services/session/decrypted_media_temp_store.dart';

/// Thrown when the system photo library refuses a save (no permission,
/// storage full, unsupported format).
class PhotoSaveException implements Exception {
  const PhotoSaveException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => 'PhotoSaveException: $message';
}

/// Platform boundary for writing decrypted photos into the system library.
///
/// An interface keeps the cloud download flow testable without touching
/// the photo library.
abstract interface class PhotoSaver {
  /// Saves [bytes] as an image. [fileName]/[mimeType] pick the temp
  /// extension so formats like HEIC keep their real type.
  Future<void> saveImage(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
  });

  /// Saves [bytes] as a video. [fileName]/[mimeType] pick the temp extension.
  Future<void> saveVideo(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
  });
}

/// [PhotoSaver] backed by the `gal` plugin.
class GalPhotoSaver implements PhotoSaver {
  GalPhotoSaver({DecryptedMediaTempStore? tempStore})
      : _tempStore = tempStore ?? DecryptedMediaTempStore();

  final DecryptedMediaTempStore _tempStore;

  @override
  Future<void> saveImage(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
  }) async {
    await _save(
      bytes,
      fileName: fileName,
      mimeType: mimeType,
      isVideo: false,
      errorMessage: '保存到相册失败',
    );
  }

  @override
  Future<void> saveVideo(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
  }) async {
    await _save(
      bytes,
      fileName: fileName,
      mimeType: mimeType,
      isVideo: true,
      errorMessage: '保存视频到相册失败',
    );
  }

  Future<void> _save(
    Uint8List bytes, {
    required String fileName,
    required String? mimeType,
    required bool isVideo,
    required String errorMessage,
  }) async {
    final granted = await Gal.hasAccess() || await Gal.requestAccess();
    if (!granted) {
      throw const PhotoSaveException('没有相册写入权限');
    }
    File? temp;
    try {
      temp = await _tempStore.write(
        bytes,
        fileName: fileName,
        mimeType: mimeType,
        isVideo: isVideo,
      );
      if (isVideo) {
        await Gal.putVideo(temp.path);
      } else {
        await Gal.putImage(temp.path);
      }
    } on Exception catch (e) {
      throw PhotoSaveException(errorMessage, cause: e);
    } finally {
      if (temp != null) await _tempStore.delete(temp);
    }
  }
}
