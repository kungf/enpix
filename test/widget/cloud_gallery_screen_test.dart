import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/cloud_gallery/cloud_gallery_controller.dart';
import 'package:enpix/presentation/screens/cloud_gallery/cloud_gallery_screen.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_media_repository.dart';
import 'package:enpix/services/cloud/cloud_providers.dart';
import 'package:enpix/services/cloud/photo_saver.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/storage/s3_config_service.dart';
import 'package:enpix/services/thumbnail/thumbnail_loader.dart';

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

class _ListGateway implements CloudMediaGateway {
  Completer<void>? listGate;
  int listCalls = 0;
  int deleteCalls = 0;

  @override
  Future<List<CloudMedia>> listThumbnails() async {
    listCalls++;
    final gate = listGate;
    if (gate != null) await gate.future;
    return [_cachedMedia()];
  }

  @override
  Future<List<CloudMedia>> listCachedThumbnails() async => const [];

  @override
  Future<Uint8List> loadThumbnail(CloudMedia media) async => Uint8List(0);

  @override
  Future<CloudMediaContent> fetchOriginal(CloudMedia media) async =>
      throw const CloudMediaException('none');

  @override
  Future<CloudDeleteReport> deleteAll(Iterable<CloudMedia> items) async {
    deleteCalls++;
    return CloudDeleteReport(deleted: items.length, failures: const []);
  }
}

class _NoopPhotoSaver implements PhotoSaver {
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

  testWidgets(
    'inactive tab defers loading until activated, only active tab refreshes',
    (tester) async {
      final gateway = _OfflineGateway();
      final controller = CloudGalleryController(
        repository: gateway,
        photoSaver: _NoopPhotoSaver(),
        ensureConfigured: () async => S3ConfigResult.configured,
        now: () => DateTime(2026, 3, 10),
      );
      final cred =
          CredentialService(CryptoService(), const FlutterSecureStorage());
      cred.restoreWithMasterKey(Uint8List(32));
      final loader = ThumbnailLoader<String>();
      await loader.load(
        'abc',
        () async => Uint8List.fromList(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
            'AAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
          ),
        ),
      );
      final container = ProviderContainer(
        overrides: [
          cloudGalleryControllerProvider.overrideWith((_) => controller),
          credentialServiceProvider.overrideWithValue(cred),
          cloudThumbnailLoaderProvider.overrideWithValue(loader),
        ],
      );
      addTearDown(container.dispose);

      Widget app({required bool isActive}) => UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.lightTheme,
              home: CloudGalleryScreen(isActive: isActive),
            ),
          );

      await tester.pumpWidget(app(isActive: false));
      await tester.pump();
      expect(gateway.listCalls, 0);
      expect(controller.state.status, CloudGalleryStatus.idle);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(gateway.listCalls, 0);

      await tester.pumpWidget(app(isActive: true));
      await tester.pumpAndSettle();
      expect(gateway.listCalls, 1);
      expect(find.text('离线模式 · 显示本地缓存的缩略图'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(gateway.listCalls, 2);
    },
  );

  testWidgets('disables selection actions while a refresh is loading',
      (tester) async {
    final gateway = _ListGateway();
    final controller = CloudGalleryController(
      repository: gateway,
      photoSaver: _NoopPhotoSaver(),
      ensureConfigured: () async => S3ConfigResult.configured,
      now: () => DateTime(2026, 3, 10),
    );
    final loader = ThumbnailLoader<String>();
    await loader.load(
      'abc',
      () async => Uint8List.fromList(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
          'AAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
        ),
      ),
    );
    final container = ProviderContainer(
      overrides: [
        cloudGalleryControllerProvider.overrideWith((_) => controller),
        cloudThumbnailLoaderProvider.overrideWithValue(loader),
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
    controller.toggleSelection('enpix/dev/thumbs/20260307/abc_thumb.enc');
    await tester.pump();

    gateway.listGate = Completer<void>();
    final refreshing = controller.refresh();
    await tester.pump();

    expect(find.text('正在刷新…'), findsOneWidget);
    final deleteButton = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('删除'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(deleteButton.onPressed, isNull);
    final downloadButton = tester.widget<FilledButton>(
      find.ancestor(
        of: find.textContaining('保存到相册'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(downloadButton.onPressed, isNull);

    gateway.listGate!.complete();
    gateway.listGate = null;
    await refreshing;
    await tester.pumpAndSettle();
    expect(find.text('正在刷新…'), findsNothing);
    final enabledDelete = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('删除'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(enabledDelete.onPressed, isNotNull);
  });

  testWidgets('cloud delete confirms moving selection to recycle bin', (
    tester,
  ) async {
    final gateway = _ListGateway();
    final controller = CloudGalleryController(
      repository: gateway,
      photoSaver: _NoopPhotoSaver(),
      ensureConfigured: () async => S3ConfigResult.configured,
      now: () => DateTime(2026, 3, 10),
    );
    final loader = ThumbnailLoader<String>();
    await loader.load(
      'abc',
      () async => Uint8List.fromList(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
          'AAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
        ),
      ),
    );
    final container = ProviderContainer(
      overrides: [
        cloudGalleryControllerProvider.overrideWith((_) => controller),
        cloudThumbnailLoaderProvider.overrideWithValue(loader),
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
    controller.toggleSelection(_cachedMedia().thumbnailKey);
    await tester.pump();

    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('移入回收站？'), findsOneWidget);
    expect(
      find.textContaining('保留 30 天，期间可恢复'),
      findsOneWidget,
    );

    await tester.tap(find.text('移入回收站'));
    await tester.pumpAndSettle();

    expect(gateway.deleteCalls, 1);
    expect(find.text('已移入回收站 1 张'), findsOneWidget);
    expect(find.text('还没有云端照片'), findsOneWidget);
  });
}
