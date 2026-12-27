import 'dart:io';
import 'dart:typed_data';

import 'package:photo_manager/photo_manager.dart';

import '../../core/constants/app_constants.dart';

/// Produces JPEG thumbnails/previews through the platform photo library.
///
/// Native decoding handles HEIC/HEIF, RAW, and video poster frames that the
/// pure-Dart `image` package cannot decode.
abstract interface class AssetThumbnailProvider {
  Future<Uint8List?> thumbnail(AssetEntity asset);
  Future<Uint8List?> preview(AssetEntity asset);
}

class PhotoManagerThumbnailProvider implements AssetThumbnailProvider {
  const PhotoManagerThumbnailProvider();

  @override
  Future<Uint8List?> thumbnail(AssetEntity asset) {
    return asset.thumbnailDataWithSize(
      const ThumbnailSize(
        AppConstants.thumbnailMaxWidth,
        AppConstants.thumbnailMaxHeight,
      ),
      format: ThumbnailFormat.jpeg,
      quality: AppConstants.thumbnailQuality,
    );
  }

  @override
  Future<Uint8List?> preview(AssetEntity asset) {
    const size = ThumbnailSize(
      AppConstants.previewMaxWidth,
      AppConstants.previewMaxHeight,
    );
    // `thumbnailDataWithSize` hard-codes aspect-fill on iOS, which would crop
    // a non-square preview. Ask for aspect-fit explicitly so the cloud viewer
    // shows the whole photo.
    final option = Platform.isIOS || Platform.isMacOS
        ? ThumbnailOption.ios(
            size: size,
            format: ThumbnailFormat.jpeg,
            quality: AppConstants.previewQuality,
            resizeContentMode: ResizeContentMode.fit,
          )
        : const ThumbnailOption(
            size: size,
            format: ThumbnailFormat.jpeg,
            quality: AppConstants.previewQuality,
          );
    return asset.thumbnailDataWithOption(option);
  }
}
