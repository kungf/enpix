import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/presentation/screens/cloud_gallery/cloud_gallery_controller.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_media_repository.dart';
import 'package:enpix/services/cloud/photo_saver.dart';
import 'package:enpix/services/storage/s3_config_service.dart';

CloudMedia _media(String fileId, {int day = 7}) {
  final dateSegment = '202603${day.toString().padLeft(2, '0')}';
  return CloudMedia(
    fileId: fileId,
    thumbnailKey: 'enpix/dev/thumbs/$dateSegment/${fileId}_thumb.enc',
    originalKey: 'enpix/dev/files/$dateSegment/$fileId.enc',
    deviceId: 'dev',
    createdAt: DateTime(2026, 3, day),
    thumbnailSize: 100,
  );
}

class _FakeGateway implements CloudMediaGateway {
  _FakeGateway(this.items, {this.cachedItems = const []});

  final List<CloudMedia> items;
  final List<CloudMedia> cachedItems;
  final Set<String> failingDeletes = <String>{};
  final Map<String, CloudMediaContent> contents = <String, CloudMediaContent>{};
  Completer<void>? listGate;
  Completer<void>? deleteGate;
  int listCalls = 0;
  int cachedListCalls = 0;
  int deleteCalls = 0;
  int fetchCalls = 0;

  @override
  Future<List<CloudMedia>> listThumbnails() async {
    listCalls++;
    final gate = listGate;
    if (gate != null) await gate.future;
    return items;
  }

  @override
  Future<List<CloudMedia>> listCachedThumbnails() async {
    cachedListCalls++;
    return cachedItems;
  }

  @override
  Future<Uint8List> loadThumbnail(CloudMedia media) async => Uint8List(0);

  @override
  Future<CloudMediaContent> fetchOriginal(CloudMedia media) async {
    fetchCalls++;
    final content = contents[media.fileId];
    if (content == null) {
      throw const CloudMediaException('no content');
    }
    return content;
  }

  @override
  Future<CloudDeleteReport> deleteAll(Iterable<CloudMedia> media) async {
    deleteCalls++;
    final gate = deleteGate;
    if (gate != null) await gate.future;
    var deleted = 0;
    final failures = <CloudDeleteFailure>[];
    for (final item in media) {
      if (failingDeletes.contains(item.fileId)) {
        failures.add(
          CloudDeleteFailure(media: item, error: Exception('delete failed')),
        );
      } else {
        deleted++;
      }
    }
    return CloudDeleteReport(deleted: deleted, failures: failures);
  }
}

class _ThrowingGateway extends _FakeGateway {
  _ThrowingGateway([List<CloudMedia> cachedItems = const []])
      : super(const [], cachedItems: cachedItems);

  @override
  Future<List<CloudMedia>> listThumbnails() async {
    throw const CloudMediaException('boom');
  }
}

class _FakePhotoSaver implements PhotoSaver {
  final List<String> savedNames = <String>[];
  final List<String> savedVideos = <String>[];
  final List<String?> savedImageMimes = <String?>[];
  final List<String?> savedVideoMimes = <String?>[];
  Object? error;

  @override
  Future<void> saveImage(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
  }) async {
    final failure = error;
    if (failure != null) throw failure;
    savedNames.add(fileName);
    savedImageMimes.add(mimeType);
  }

  @override
  Future<void> saveVideo(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
  }) async {
    final failure = error;
    if (failure != null) throw failure;
    savedVideos.add(fileName);
    savedVideoMimes.add(mimeType);
  }
}

CloudGalleryController _controller(
  _FakeGateway gateway, {
  _FakePhotoSaver? saver,
  S3ConfigResult config = S3ConfigResult.configured,
  CloudDeletedCallback? onDeleted,
}) {
  return CloudGalleryController(
    repository: gateway,
    photoSaver: saver ?? _FakePhotoSaver(),
    ensureConfigured: () async => config,
    onDeleted: onDeleted,
    now: () => DateTime(2026, 3, 10),
  );
}

void main() {
  group('load', () {
    test('groups items by day, newest first', () async {
      final controller = _controller(
        _FakeGateway([_media('a', day: 7), _media('b', day: 8)]),
      );
      addTearDown(controller.dispose);

      await controller.load();

      expect(controller.state.status, CloudGalleryStatus.ready);
      expect(controller.state.days.length, 2);
      expect(controller.state.days.first.dateKey, '2026-03-08');
      expect(controller.state.days.first.label, '2026年3月8日');
    });

    test('reports a missing endpoint without listing', () async {
      final gateway = _FakeGateway([_media('a')]);
      final controller = _controller(
        gateway,
        config: S3ConfigResult.missingEndpoint,
      );
      addTearDown(controller.dispose);

      await controller.load();

      expect(controller.state.hasError, isTrue);
      expect(controller.state.errorMessage, contains('Endpoint'));
      expect(gateway.listCalls, 0);
    });

    test('reports a listing failure', () async {
      final controller = _controller(_ThrowingGateway());
      addTearDown(controller.dispose);

      await controller.load();

      expect(controller.state.hasError, isTrue);
      expect(controller.state.errorMessage, contains('boom'));
    });

    test('shows cached items and marks offline when S3 fails', () async {
      final cached = _media('cached', day: 6);
      final gateway = _ThrowingGateway([cached]);
      final controller = _controller(gateway);
      addTearDown(controller.dispose);

      await controller.load();

      expect(controller.state.status, CloudGalleryStatus.ready);
      expect(controller.state.isOffline, isTrue);
      expect(controller.state.errorMessage, isEmpty);
      expect(
        controller.state.allDays
            .expand((day) => day.items)
            .map((m) => m.fileId),
        ['cached'],
      );
      expect(gateway.cachedListCalls, 1);
    });

    test('replaces cached items with the S3 listing when online', () async {
      final cached = _media('cached', day: 6);
      final online = _media('online', day: 7);
      final gateway = _FakeGateway([online], cachedItems: [cached]);
      final controller = _controller(gateway);
      addTearDown(controller.dispose);

      await controller.load();

      expect(controller.state.status, CloudGalleryStatus.ready);
      expect(controller.state.isOffline, isFalse);
      expect(
        controller.state.allDays
            .expand((day) => day.items)
            .map((m) => m.fileId),
        ['online'],
      );
      expect(gateway.cachedListCalls, 1);
    });
  });

  group('selection', () {
    test('toggles by thumbnail key and exits when empty', () async {
      final media = _media('a');
      final controller = _controller(_FakeGateway([media]));
      addTearDown(controller.dispose);

      controller.toggleSelection(media.thumbnailKey);
      expect(controller.state.isSelectionMode, isTrue);
      expect(controller.state.selectedCount, 1);

      controller.toggleSelection(media.thumbnailKey);
      expect(controller.state.isSelectionMode, isFalse);
    });

    test('select-all only covers visible days', () async {
      final a = _media('a');
      final b = _media('b');
      final controller = _controller(_FakeGateway([a, b]));
      addTearDown(controller.dispose);
      await controller.load();

      controller.selectAllVisible();

      expect(controller.state.selectedCount, 2);
    });
  });

  group('deleteSelected', () {
    test('removes succeeded items and keeps failed ones', () async {
      final a = _media('a');
      final b = _media('b');
      final gateway = _FakeGateway([a, b])..failingDeletes.add('b');
      final controller = _controller(gateway);
      addTearDown(controller.dispose);
      await controller.load();
      controller
        ..toggleSelection(a.thumbnailKey)
        ..toggleSelection(b.thumbnailKey);

      final report = await controller.deleteSelected();

      expect(report!.deleted, 1);
      expect(report.failures.single.media.fileId, 'b');
      final remaining = controller.state.allDays
          .expand((day) => day.items)
          .map((item) => item.fileId)
          .toList();
      expect(remaining, ['b']);
      expect(controller.state.isWorking, isFalse);
      expect(controller.state.selectedCount, 0);
    });
  });

  group('downloadSelected', () {
    test('saves decrypted bytes with the original file name', () async {
      final media = _media('a');
      final gateway = _FakeGateway([media])
        ..contents['a'] = CloudMediaContent(
          bytes: Uint8List.fromList([1, 2, 3]),
          fileName: 'IMG_0001.jpg',
          hashVerified: true,
        );
      final saver = _FakePhotoSaver();
      final controller = _controller(gateway, saver: saver);
      addTearDown(controller.dispose);
      await controller.load();
      controller.toggleSelection(media.thumbnailKey);

      final report = await controller.downloadSelected();

      expect(report!.saved, 1);
      expect(report.hasFailures, isFalse);
      expect(saver.savedNames, ['IMG_0001.jpg']);
      expect(saver.savedImageMimes, [null]);
    });

    test('saves cloud videos through the video saver with mime type', () async {
      final media = _media('v');
      final gateway = _FakeGateway([media])
        ..contents['v'] = CloudMediaContent(
          bytes: Uint8List.fromList([1, 2, 3]),
          fileName: 'clip.MOV',
          hashVerified: true,
          mimeType: 'video/quicktime',
          isVideo: true,
        );
      final saver = _FakePhotoSaver();
      final controller = _controller(gateway, saver: saver);
      addTearDown(controller.dispose);
      await controller.load();
      controller.toggleSelection(media.thumbnailKey);

      final report = await controller.downloadSelected();

      expect(report!.saved, 1);
      expect(saver.savedVideos, ['clip.MOV']);
      expect(saver.savedVideoMimes, ['video/quicktime']);
      expect(saver.savedNames, isEmpty);
    });

    test('counts per-item failures and continues', () async {
      final a = _media('a');
      final b = _media('b');
      final gateway = _FakeGateway([a, b])
        ..contents['a'] = CloudMediaContent(
          bytes: Uint8List(2),
          fileName: 'a.jpg',
          hashVerified: true,
        );
      final saver = _FakePhotoSaver();
      final controller = _controller(gateway, saver: saver);
      addTearDown(controller.dispose);
      await controller.load();
      controller
        ..toggleSelection(a.thumbnailKey)
        ..toggleSelection(b.thumbnailKey);

      final report = await controller.downloadSelected();

      expect(report!.saved, 1);
      expect(report.failures.length, 1);
      expect(controller.state.isWorking, isFalse);
    });

    test('reports a save failure from the photo library', () async {
      final media = _media('a');
      final gateway = _FakeGateway([media])
        ..contents['a'] = CloudMediaContent(
          bytes: Uint8List(2),
          fileName: 'a.jpg',
          hashVerified: true,
        );
      final saver = _FakePhotoSaver()..error = Exception('denied');
      final controller = _controller(gateway, saver: saver);
      addTearDown(controller.dispose);
      await controller.load();
      controller.toggleSelection(media.thumbnailKey);

      final report = await controller.downloadSelected();

      expect(report!.saved, 0);
      expect(report.failures.length, 1);
    });
  });

  test('onSessionUnlocked re-lists', () async {
    final gateway = _FakeGateway([_media('a')]);
    final controller = _controller(gateway);
    addTearDown(controller.dispose);
    await controller.load();
    expect(gateway.listCalls, 1);

    await controller.onSessionUnlocked();

    expect(gateway.listCalls, 2);
  });

  group('refresh', () {
    test('preserves selection keys that still exist', () async {
      final a = _media('a');
      final b = _media('b');
      final gateway = _FakeGateway([a, b]);
      final controller = _controller(gateway);
      addTearDown(controller.dispose);
      await controller.load();
      controller.toggleSelection(a.thumbnailKey);

      await controller.refresh();

      expect(controller.state.selectedKeys, {a.thumbnailKey});
      expect(gateway.listCalls, 2);
    });

    test('drops selection keys that disappeared after refresh', () async {
      final a = _media('a');
      final b = _media('b');
      final gateway = _FakeGateway([a, b]);
      final controller = _controller(gateway);
      addTearDown(controller.dispose);
      await controller.load();
      controller
        ..toggleSelection(a.thumbnailKey)
        ..toggleSelection(b.thumbnailKey);
      gateway.items.removeWhere((item) => item.fileId == 'a');

      await controller.refresh();

      expect(controller.state.selectedKeys, {b.thumbnailKey});
    });

    test('skips while a delete operation is in progress', () async {
      final a = _media('a');
      final gateway = _FakeGateway([a])..deleteGate = Completer<void>();
      final controller = _controller(gateway);
      addTearDown(controller.dispose);
      await controller.load();
      controller.toggleSelection(a.thumbnailKey);

      final deleting = controller.deleteSelected();
      await pumpEventQueue();
      expect(controller.state.isWorking, isTrue);

      await controller.refresh();
      expect(gateway.listCalls, 1);

      gateway.deleteGate!.complete();
      await deleting;
      expect(controller.state.isWorking, isFalse);
      expect(controller.state.selectedCount, 0);
    });

    test('queues a follow-up refresh when triggered while loading', () async {
      final gateway = _FakeGateway([_media('a')])..listGate = Completer<void>();
      final controller = _controller(gateway);
      addTearDown(controller.dispose);

      final first = controller.load();
      await pumpEventQueue();
      expect(controller.state.isLoading, isTrue);
      final queued = controller.refresh();

      gateway.listGate!.complete();
      gateway.listGate = null;
      await Future.wait([first, queued]);
      await pumpEventQueue();

      expect(gateway.listCalls, 2);
      expect(controller.state.status, CloudGalleryStatus.ready);
    });

    test('keeps selection toggles made while a refresh is loading', () async {
      final a = _media('a');
      final b = _media('b');
      final gateway = _FakeGateway([a, b]);
      final controller = _controller(gateway);
      addTearDown(controller.dispose);
      await controller.load();
      controller.toggleSelection(a.thumbnailKey);
      gateway.listGate = Completer<void>();

      final refreshing = controller.refresh();
      await pumpEventQueue();
      expect(controller.state.isLoading, isTrue);
      controller
        ..toggleSelection(a.thumbnailKey)
        ..toggleSelection(b.thumbnailKey);

      gateway.listGate!.complete();
      gateway.listGate = null;
      await refreshing;

      expect(controller.state.selectedKeys, {b.thumbnailKey});
    });

    test('rejects delete and download while a refresh is loading', () async {
      final a = _media('a');
      final gateway = _FakeGateway([a])
        ..contents['a'] = CloudMediaContent(
          bytes: Uint8List(2),
          fileName: 'a.jpg',
          hashVerified: true,
        );
      final controller = _controller(gateway);
      addTearDown(controller.dispose);
      await controller.load();
      controller.toggleSelection(a.thumbnailKey);
      gateway.listGate = Completer<void>();

      final refreshing = controller.refresh();
      await pumpEventQueue();
      expect(controller.state.isLoading, isTrue);

      expect(await controller.deleteSelected(), isNull);
      expect(await controller.downloadSelected(), isNull);
      expect(gateway.deleteCalls, 0);
      expect(gateway.fetchCalls, 0);

      gateway.listGate!.complete();
      gateway.listGate = null;
      await refreshing;
    });
  });

  group('clearSessionData', () {
    test('drops state and ignores an in-flight load', () async {
      final gateway = _FakeGateway([_media('a')])..listGate = Completer<void>();
      final controller = _controller(gateway);
      addTearDown(controller.dispose);

      final loading = controller.load();
      await pumpEventQueue();
      expect(controller.state.isLoading, isTrue);

      controller.clearSessionData(message: '会话已锁定，请先解锁');

      expect(controller.state.hasError, isTrue);
      expect(controller.state.errorMessage, '会话已锁定，请先解锁');
      expect(controller.state.allDays, isEmpty);
      expect(controller.state.selectedKeys, isEmpty);

      gateway.listGate!.complete();
      await loading;
      await pumpEventQueue();
      expect(controller.state.allDays, isEmpty);
      expect(controller.state.errorMessage, '会话已锁定，请先解锁');

      gateway.listGate = null;
      await controller.load();
      expect(controller.state.status, CloudGalleryStatus.ready);
      expect(controller.state.days, hasLength(1));
    });

    test('resets to idle when no message is given', () async {
      final controller = _controller(_FakeGateway([_media('a')]));
      addTearDown(controller.dispose);
      await controller.load();
      expect(controller.state.status, CloudGalleryStatus.ready);

      controller.clearSessionData();

      expect(controller.state.status, CloudGalleryStatus.idle);
      expect(controller.state.allDays, isEmpty);
      expect(controller.state.errorMessage, isEmpty);
    });
  });

  test('deleteSelected reports deleted file ids to onDeleted', () async {
    final a = _media('a');
    final b = _media('b');
    final gateway = _FakeGateway([a, b])..failingDeletes.add('b');
    final deleted = <Set<String>>[];
    final controller = _controller(
      gateway,
      onDeleted: (fileIds) async => deleted.add(fileIds),
    );
    addTearDown(controller.dispose);
    await controller.load();
    controller
      ..toggleSelection(a.thumbnailKey)
      ..toggleSelection(b.thumbnailKey);

    await controller.deleteSelected();

    expect(deleted, [
      {'a'},
    ]);
  });
}
