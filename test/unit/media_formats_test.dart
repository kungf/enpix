import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/upload/media_formats.dart';

Uint8List _heicHeader() => Uint8List.fromList([
      ...List<int>.filled(4, 0),
      ...ascii.encode('ftyp'),
      ...ascii.encode('heic'),
      ...List<int>.filled(16, 0),
    ]);

Uint8List _movHeader() => Uint8List.fromList([
      0,
      0,
      0,
      0x20,
      ...ascii.encode('ftyp'),
      ...ascii.encode('qt  '),
      ...List<int>.filled(4, 0),
      ...ascii.encode('isom'),
      ...List<int>.filled(16, 0),
    ]);

void main() {
  group('resolveMimeType', () {
    test('prefers an explicit mime type', () {
      expect(
        resolveMimeType(
          isVideo: false,
          mimeType: 'image/HEIC',
          fileName: 'photo.jpg',
        ),
        'image/heic',
      );
    });

    test('infers common image and video types from the file extension', () {
      expect(
        resolveMimeType(isVideo: false, fileName: 'IMG_0001.HEIC'),
        'image/heic',
      );
      expect(
        resolveMimeType(isVideo: true, fileName: 'clip.MOV'),
        'video/quicktime',
      );
      expect(
        resolveMimeType(isVideo: false, fileName: 'photo.png'),
        'image/png',
      );
    });

    test('falls back by media kind', () {
      expect(resolveMimeType(isVideo: false), 'image/jpeg');
      expect(resolveMimeType(isVideo: true), 'video/mp4');
    });
  });

  group('requiresJpegPreview', () {
    test('web-safe image formats never need a preview', () {
      final jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47]);
      final gif = Uint8List.fromList(ascii.encode('GIF89a'));
      final webp = Uint8List.fromList([
        ...ascii.encode('RIFF'),
        0,
        0,
        0,
        0,
        ...ascii.encode('WEBP'),
      ]);
      final bmp = Uint8List.fromList(ascii.encode('BM'));

      expect(requiresJpegPreview(jpeg, mimeType: 'image/jpeg'), isFalse);
      expect(requiresJpegPreview(png, mimeType: 'image/png'), isFalse);
      expect(requiresJpegPreview(gif, mimeType: 'image/gif'), isFalse);
      expect(requiresJpegPreview(webp, mimeType: 'image/webp'), isFalse);
      expect(requiresJpegPreview(bmp, mimeType: 'image/bmp'), isFalse);
    });

    test('HEIC/HEIF need a JPEG preview', () {
      expect(
        requiresJpegPreview(_heicHeader(), mimeType: 'image/heic'),
        isTrue,
      );
      expect(
        requiresJpegPreview(Uint8List.fromList([1, 2, 3]), fileName: 'a.heif'),
        isTrue,
      );
    });

    test('detects HEIF family bytes when the mime type is missing or generic',
        () {
      expect(requiresJpegPreview(_heicHeader()), isTrue);
      expect(
        requiresJpegPreview(_heicHeader(), mimeType: 'image/jpeg'),
        isTrue,
      );
    });

    test('raw and tiff images need a JPEG preview', () {
      expect(
        requiresJpegPreview(
          Uint8List.fromList([1, 2, 3]),
          mimeType: 'image/x-adobe-dng',
        ),
        isTrue,
      );
      expect(
        requiresJpegPreview(
          Uint8List.fromList([1, 2, 3]),
          fileName: 'scan.tiff',
        ),
        isTrue,
      );
    });

    test('videos and unknown bytes do not request a preview', () {
      expect(
        requiresJpegPreview(
          Uint8List.fromList([1, 2, 3]),
          mimeType: 'video/mp4',
        ),
        isFalse,
      );
      expect(requiresJpegPreview(Uint8List.fromList([1, 2, 3])), isFalse);
    });

    test('MP4/MOV ftyp brands are not treated as HEIF', () {
      expect(requiresJpegPreview(_movHeader()), isFalse);
      expect(
        requiresJpegPreview(_movHeader(), mimeType: 'video/quicktime'),
        isFalse,
      );
      expect(
        requiresJpegPreview(_heicHeader(), isVideo: true),
        isFalse,
      );
    });

    test('a web-safe MIME with real non-web-safe bytes requires a preview', () {
      final rawLike = Uint8List.fromList(List<int>.filled(32, 7));
      expect(
        requiresJpegPreview(rawLike, mimeType: 'image/jpeg'),
        isTrue,
      );
    });
  });

  group('extensionForMedia', () {
    test('uses the file name extension', () {
      expect(extensionForMedia(fileName: 'IMG_1.HEIC'), 'heic');
      expect(extensionForMedia(fileName: 'clip.MOV'), 'mov');
    });

    test('falls back to the mime type or media kind', () {
      expect(extensionForMedia(mimeType: 'video/quicktime'), 'mov');
      expect(extensionForMedia(mimeType: 'image/heic'), 'heic');
      expect(extensionForMedia(mimeType: 'application/octet-stream'), 'bin');
      expect(
        extensionForMedia(mimeType: 'application/octet-stream', isVideo: true),
        'mp4',
      );
    });

    test('rejects unknown or path-like file extensions', () {
      expect(extensionForMedia(fileName: '../../evil.exe'), 'bin');
      expect(
        extensionForMedia(fileName: '../clip.MOV'),
        'mov',
      );
      expect(
        extensionForMedia(
          fileName: 'noext',
          mimeType: 'application/octet-stream',
          isVideo: true,
        ),
        'mp4',
      );
      expect(extensionForMedia(fileName: 'photo.JPEG'), 'jpeg');
    });
  });

  group('mayNeedJpegPreview', () {
    test('uses metadata to decide whether a preview may exist', () {
      expect(mayNeedJpegPreview(mimeType: 'image/heic'), isTrue);
      expect(mayNeedJpegPreview(mimeType: 'image/x-adobe-dng'), isTrue);
      expect(mayNeedJpegPreview(fileName: 'IMG_0001.HEIC'), isTrue);
      expect(mayNeedJpegPreview(mimeType: 'image/jpeg'), isFalse);
      expect(mayNeedJpegPreview(fileName: 'photo.jpg'), isFalse);
      expect(mayNeedJpegPreview(mimeType: 'video/quicktime'), isFalse);
      expect(mayNeedJpegPreview(fileName: 'clip.MOV'), isFalse);
      expect(mayNeedJpegPreview(), isFalse);
    });
  });

  group('video helpers', () {
    test('detects video names and MIME types', () {
      expect(isVideoFileName('clip.MOV'), isTrue);
      expect(isVideoFileName('photo.heic'), isFalse);
      expect(isVideoMimeType('video/quicktime'), isTrue);
      expect(isVideoMimeType('image/heic'), isFalse);
    });
  });
}
