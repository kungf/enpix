import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/cloud_gallery/cloud_gallery_controller.dart';
import 'package:enpix/presentation/screens/cloud_gallery/cloud_gallery_screen.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_media_repository.dart';
import 'package:enpix/services/cloud/cloud_providers.dart';
import 'package:enpix/services/cloud/photo_saver.dart';
import 'package:enpix/services/storage/s3_config_service.dart';

CloudMedia _cachedMedia() => CloudMedia(
      fileId: 'abc',
      thumbnailKey: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
      originalKey: 'enpix/dev/files/20260307/abc.enc',
      deviceId: 'dev',
      createdAt: DateTime(2026, 3, 7),
      thumbnailSize: 4,
    );

class _OfflineGateway implements CloudMediaGateway {
  int listCalls = 0;

  @override
  Future<List<CloudMedia>> listThumbnails() async {
    listCalls++;
    throw const CloudMediaException('offline');
  }

  @override
  Future<List<CloudMedia>> listCachedThumbnails() async => [_cachedMedia()];

  @override
  Future<Uint8List> loadThumbnail(CloudMedia media) async => Uint8List(0);

  @override
  Future<CloudMediaContent> fetchOriginal(CloudMedia media) async =>
      throw const CloudMediaException('offline');

  @override
  Future<CloudDeleteReport> deleteAll(Iterable<CloudMedia> items) async =>
      const CloudDeleteReport(deleted: 0, failures: []);
}

class _NoopPhotoSaver implements PhotoSaver {
  @override
  Future<void> saveImage(Uint8List bytes, {required String fileName}) async {}
}

void main() {
  testWidgets('shows the offline banner when the S3 listing fails',
      (tester) async {
    final previousOnError = FlutterError.onError;
    final flutterErrors = <FlutterErrorDetails>[];
    FlutterError.onError = flutterErrors.add;
    addTearDown(() {
      FlutterError.onError = previousOnError;
      final unexpected = flutterErrors
          .where((e) => !e.toString().contains('may be invisible'))
          .toList();
      expect(unexpected, isEmpty, reason: '$unexpected');
    });

    final gateway = _OfflineGateway();
    final controller = CloudGalleryController(
      repository: gateway,
      photoSaver: _NoopPhotoSaver(),
      ensureConfigured: () async => S3ConfigResult.configured,
      now: () => DateTime(2026, 3, 10),
    );

    final container = ProviderContainer(
      overrides: [
        cloudGalleryControllerProvider.overrideWith((_) => controller),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: const CloudGalleryScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('离线模式 · 显示本地缓存的缩略图'), findsOneWidget);
    expect(find.text('2026年3月7日'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, '重试'));
    await tester.pumpAndSettle();
    expect(gateway.listCalls, greaterThanOrEqualTo(2));
  });
}
