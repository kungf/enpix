import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
// ignore: implementation_imports
import 'package:gal/src/gal_platform_interface.dart';

import 'package:enpix/services/cloud/photo_saver.dart';
import 'package:enpix/services/session/decrypted_media_temp_store.dart';

final class _FakeGalPlatform extends GalPlatform {
  _FakeGalPlatform();

  bool access = true;
  bool request = true;
  Object? putError;
  final List<String> imagePaths = [];
  final List<String> videoPaths = [];
  final Map<String, Uint8List> savedBytes = {};

  @override
  Future<bool> hasAccess({bool toAlbum = false}) async => access;

  @override
  Future<bool> requestAccess({bool toAlbum = false}) async => request;

  @override
  Future<void> putImage(String path, {String? album}) async {
    _record(path, imagePaths);
  }

  @override
  Future<void> putVideo(String path, {String? album}) async {
    _record(path, videoPaths);
  }

  void _record(String path, List<String> paths) {
    final failure = putError;
    if (failure != null) throw failure;
    final file = File(path);
    if (!file.existsSync()) throw StateError('temp file missing: $path');
    savedBytes[path] = file.readAsBytesSync();
    paths.add(path);
  }
}

void main() {
  late Directory root;
  late _FakeGalPlatform platform;
  late GalPhotoSaver saver;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('enpix_photo_saver_test_');
    final original = GalPlatform.instance;
    platform = _FakeGalPlatform();
    GalPlatform.instance = platform;
    addTearDown(() async {
      GalPlatform.instance = original;
      if (await root.exists()) await root.delete(recursive: true);
    });
    saver = GalPhotoSaver(
      tempStore: DecryptedMediaTempStore(rootProvider: () async => root),
    );
  });

  Future<List<FileSystemEntity>> tempFiles() async {
    final dir = Directory('${root.path}/$kDecryptedTempDirName');
    if (!await dir.exists()) return const [];
    return dir.list().toList();
  }

  test('saves videos through a temp .mov file and removes it afterward',
      () async {
    final bytes = Uint8List.fromList([1, 2, 3]);

    await saver.saveVideo(
      bytes,
      fileName: 'clip.MOV',
      mimeType: 'video/quicktime',
    );

    expect(platform.videoPaths, hasLength(1));
    expect(platform.videoPaths.single, endsWith('.mov'));
    expect(platform.savedBytes[platform.videoPaths.single], bytes);
    expect(await tempFiles(), isEmpty);
  });

  test('saves HEIC images through a temp .heic file preserving bytes',
      () async {
    final bytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0x01]);

    await saver.saveImage(
      bytes,
      fileName: 'IMG_0001.HEIC',
      mimeType: 'image/heic',
    );

    expect(platform.imagePaths, hasLength(1));
    expect(platform.imagePaths.single, endsWith('.heic'));
    expect(platform.savedBytes[platform.imagePaths.single], bytes);
    expect(await tempFiles(), isEmpty);
  });

  test('throws and does not write when photo access is denied', () async {
    platform
      ..access = false
      ..request = false;

    await expectLater(
      saver.saveVideo(
        Uint8List.fromList([1]),
        fileName: 'clip.mov',
        mimeType: 'video/quicktime',
      ),
      throwsA(isA<PhotoSaveException>()),
    );
    expect(platform.videoPaths, isEmpty);
    expect(await tempFiles(), isEmpty);
  });

  test('deletes the temp file when the gallery plugin rejects the save',
      () async {
    platform.putError = Exception('not supported');

    await expectLater(
      saver.saveVideo(
        Uint8List.fromList([1]),
        fileName: 'clip.mkv',
        mimeType: 'video/x-matroska',
      ),
      throwsA(isA<PhotoSaveException>()),
    );
    expect(await tempFiles(), isEmpty);
  });
}
