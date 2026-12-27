import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/session/decrypted_media_temp_store.dart';
import 'package:enpix/services/upload/media_formats.dart';

void main() {
  late Directory root;
  late DecryptedMediaTempStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('enpix_temp_store_test_');
    store = DecryptedMediaTempStore(
      rootProvider: () async => root,
      random: Random(7),
    );
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('writes plaintext into the dedicated subdirectory with safe extension',
      () async {
    final file = await store.write(
      Uint8List.fromList([1, 2, 3]),
      fileName: '../../evil.exe',
      mimeType: 'video/quicktime',
      isVideo: true,
    );

    expect(file.path, contains('/$kDecryptedTempDirName/'));
    expect(file.path, endsWith('.mov'));
    expect(file.uri.pathSegments.last, isNot(contains('..')));
    expect(await file.readAsBytes(), [1, 2, 3]);
  });

  test('delete removes a single temp file and ignores missing files', () async {
    final file = await store.write(Uint8List.fromList([4, 5]));
    await store.delete(file);
    expect(await file.exists(), isFalse);
    await store.delete(file); // idempotent
  });

  test('purgeAll removes leftover temp files and legacy root temp files',
      () async {
    final file = await store.write(Uint8List.fromList([6, 7]));
    final legacy = File('${root.path}/enpix_view_123456.mov');
    await legacy.writeAsBytes([8]);
    final unrelated = File('${root.path}/unrelated.txt');
    await unrelated.writeAsBytes([9]);

    final removed = await store.purgeAll();

    expect(removed, 2);
    expect(await file.exists(), isFalse);
    expect(await legacy.exists(), isFalse);
    expect(await unrelated.exists(), isTrue);
  });

  test('purgeOlderThan only removes files past the age threshold', () async {
    final oldFile = await store.write(Uint8List.fromList([1]));
    final freshFile = await store.write(Uint8List.fromList([2]));
    final old = DateTime.now().subtract(const Duration(hours: 2));
    await oldFile.setLastModified(old);

    final removed = await store.purgeOlderThan(const Duration(hours: 1));

    expect(removed, 1);
    expect(await oldFile.exists(), isFalse);
    expect(await freshFile.exists(), isTrue);
  });

  test('purgeAll degrades safely when the temp root is unavailable', () async {
    final failing = DecryptedMediaTempStore(
      rootProvider: () async => throw const FileSystemException('unavailable'),
    );

    expect(await failing.purgeAll(), 0);
  });

  test('media extension allowlist keeps known formats', () {
    expect(extensionForMedia(fileName: 'IMG.HEIC'), 'heic');
    expect(extensionForMedia(fileName: 'clip.MOV'), 'mov');
  });
}
