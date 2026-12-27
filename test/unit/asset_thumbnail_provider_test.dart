import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:photo_manager/photo_manager.dart';

import 'package:enpix/core/constants/app_constants.dart';
import 'package:enpix/services/upload/asset_thumbnail_provider.dart';

class _MockAsset extends Mock implements AssetEntity {}

void main() {
  late _MockAsset asset;

  setUpAll(() {
    registerFallbackValue(const ThumbnailSize(1, 1));
    registerFallbackValue(ThumbnailFormat.jpeg);
    registerFallbackValue(
      const ThumbnailOption(size: ThumbnailSize(1, 1)),
    );
  });

  setUp(() {
    asset = _MockAsset();
  });

  test('requests a bounded JPEG thumbnail through the native photo library',
      () async {
    final bytes = Uint8List.fromList([1, 2, 3]);
    when(
      () => asset.thumbnailDataWithSize(
        const ThumbnailSize(
          AppConstants.thumbnailMaxWidth,
          AppConstants.thumbnailMaxHeight,
        ),
        format: ThumbnailFormat.jpeg,
        quality: AppConstants.thumbnailQuality,
      ),
    ).thenAnswer((_) async => bytes);

    final result = await const PhotoManagerThumbnailProvider().thumbnail(asset);

    expect(result, bytes);
    verify(
      () => asset.thumbnailDataWithSize(
        const ThumbnailSize(
          AppConstants.thumbnailMaxWidth,
          AppConstants.thumbnailMaxHeight,
        ),
        format: ThumbnailFormat.jpeg,
        quality: AppConstants.thumbnailQuality,
      ),
    ).called(1);
  });

  test('requests an aspect-fit 2048px JPEG preview for HEIC/RAW viewing',
      () async {
    final bytes = Uint8List.fromList([4, 5, 6]);
    ThumbnailOption? captured;
    when(() => asset.thumbnailDataWithOption(any())).thenAnswer((inv) async {
      captured = inv.positionalArguments.first as ThumbnailOption;
      return bytes;
    });

    final result = await const PhotoManagerThumbnailProvider().preview(asset);

    expect(result, bytes);
    expect(captured, isNotNull);
    expect(
      captured!.size,
      const ThumbnailSize(
        AppConstants.previewMaxWidth,
        AppConstants.previewMaxHeight,
      ),
    );
    expect(captured!.format, ThumbnailFormat.jpeg);
    expect(captured!.quality, AppConstants.previewQuality);
    if (Platform.isIOS || Platform.isMacOS) {
      expect(
        captured!.toMap()['resizeContentMode'],
        ResizeContentMode.fit.index,
      );
    }
  });

  test('returns null when the native provider has no thumbnail', () async {
    when(
      () => asset.thumbnailDataWithSize(
        any(),
        format: any(named: 'format'),
        quality: any(named: 'quality'),
      ),
    ).thenAnswer((_) async => null);

    expect(
      await const PhotoManagerThumbnailProvider().thumbnail(asset),
      isNull,
    );
  });
}
