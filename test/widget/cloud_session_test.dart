import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/cloud_gallery/cloud_gallery_controller.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_media_repository.dart';
import 'package:enpix/services/cloud/cloud_providers.dart';
import 'package:enpix/services/cloud/photo_saver.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/session/decrypted_media_temp_store.dart';
import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/services/thumbnail/thumbnail_loader.dart';

CloudMedia _media() => CloudMedia(
      fileId: 'abc',
      thumbnailKey: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
      originalKey: 'enpix/dev/files/20260307/abc.enc',
      deviceId: 'dev',
      createdAt: DateTime(2026, 3, 7),
      thumbnailSize: 4,
    );

class _Gateway implements CloudMediaGateway {
  @override
  Future<List<CloudMedia>> listThumbnails() async => [_media()];

  @override
  Future<List<CloudMedia>> listCachedThumbnails() async => const [];

  @override
  Future<Uint8List> loadThumbnail(CloudMedia media) async => Uint8List(0);

  @override
  Future<CloudMediaContent> fetchOriginal(CloudMedia media) async =>
      throw const CloudMediaException('none');

  @override
  Future<CloudDeleteReport> deleteAll(Iterable<CloudMedia> items) async =>
      const CloudDeleteReport(deleted: 0, failures: []);
}

class _RecordingTempStore extends DecryptedMediaTempStore {
  _RecordingTempStore() : super(rootProvider: () async => Directory.systemTemp);

  int purgeCalls = 0;

  @override
  Future<int> purgeAll() async {
    purgeCalls++;
    return 0;
  }
}

class _NoopSaver implements PhotoSaver {
  @override
  Future<void> saveImage(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
  }) async {}

  @override
  Future<void> saveVideo(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
  }) async {}
}

void main() {
  testWidgets('clearCloudSession clears loader cache and controller state',
      (tester) async {
    final controller = CloudGalleryController(
      repository: _Gateway(),
      photoSaver: _NoopSaver(),
      ensureConfigured: () async => S3ConfigResult.configured,
      now: () => DateTime(2026, 3, 10),
    );
    final loader = ThumbnailLoader<String>();
    final tempStore = _RecordingTempStore();
    final container = ProviderContainer(
      overrides: [
        cloudGalleryControllerProvider.overrideWith((_) => controller),
        cloudThumbnailLoaderProvider.overrideWithValue(loader),
        decryptedMediaTempStoreProvider.overrideWithValue(tempStore),
      ],
    );
    addTearDown(container.dispose);

    await controller.load();
    expect(controller.state.days, isNotEmpty);
    var fetches = 0;
    await loader.load('k', () async {
      fetches++;
      return Uint8List.fromList([1]);
    });
    expect(fetches, 1);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () => clearCloudSession(
                  ref,
                  message: kCloudSessionLockedMessage,
                ),
                child: const Text('clear'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('clear'));
    await tester.pump();

    expect(controller.state.hasError, isTrue);
    expect(controller.state.errorMessage, kCloudSessionLockedMessage);
    expect(controller.state.allDays, isEmpty);
    expect(tempStore.purgeCalls, 1);

    await loader.load('k', () async {
      fetches++;
      return Uint8List.fromList([2]);
    });
    expect(fetches, 2);
  });

  testWidgets('clearCloudSessionIfLoaded keeps an existing reset message',
      (tester) async {
    final controller = CloudGalleryController(
      repository: _Gateway(),
      photoSaver: _NoopSaver(),
      ensureConfigured: () async => S3ConfigResult.configured,
      now: () => DateTime(2026, 3, 10),
    );
    final container = ProviderContainer(
      overrides: [
        cloudGalleryControllerProvider.overrideWith((_) => controller),
        cloudThumbnailLoaderProvider
            .overrideWithValue(ThumbnailLoader<String>()),
      ],
    );
    addTearDown(container.dispose);
    await controller.load();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () {
                  clearCloudSessionIfLoaded(
                    ref,
                    message: kCloudSessionLockedMessage,
                  );
                  controller.clearSessionData(message: '加密数据已重置');
                  clearCloudSessionIfLoaded(
                    ref,
                    message: kCloudSessionLockedMessage,
                  );
                },
                child: const Text('clear'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('clear'));
    await tester.pump();

    expect(controller.state.errorMessage, '加密数据已重置');
  });
}
