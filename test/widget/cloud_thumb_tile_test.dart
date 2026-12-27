import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/presentation/screens/cloud_gallery/widgets/cloud_thumb_tile.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/thumbnail/thumbnail_loader.dart';

final Uint8List _png = Uint8List.fromList(
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
    'AAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
  ),
);

final Uint8List _otherPng = Uint8List.fromList(
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC'
    'AAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
  ),
);

CloudMedia _media({required bool isVideo, String fileId = 'abc'}) => CloudMedia(
      fileId: fileId,
      thumbnailKey: 'enpix/dev/thumbs/20260307/${fileId}_thumb.enc',
      originalKey: 'enpix/dev/files/20260307/$fileId.enc',
      deviceId: 'dev',
      createdAt: DateTime(2026, 3, 7),
      thumbnailSize: 4,
      isVideo: isVideo,
    );

Uint8List _displayedBytes(WidgetTester tester) {
  final image = tester.widget<Image>(find.byType(Image));
  return (image.image as MemoryImage).bytes;
}

Widget _app(ThumbnailLoader<String> loader, CloudMedia media) {
  return ProviderScope(
    overrides: [cloudThumbnailLoaderProvider.overrideWithValue(loader)],
    child: MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 100,
          height: 100,
          child: CloudThumbTile(
            media: media,
            isSelected: false,
            isSelectionMode: false,
            onTap: () {},
            onLongPress: () {},
          ),
        ),
      ),
    ),
  );
}

Future<void> _pump(WidgetTester tester, {required bool isVideo}) async {
  final loader = ThumbnailLoader<String>();
  await loader.load('abc', () async => _png);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [cloudThumbnailLoaderProvider.overrideWithValue(loader)],
      child: MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 100,
            height: 100,
            child: CloudThumbTile(
              media: _media(isVideo: isVideo),
              isSelected: false,
              isSelectionMode: false,
              onTap: () {},
              onLongPress: () {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('shows a video badge on cloud video tiles', (tester) async {
    await _pump(tester, isVideo: true);

    expect(find.bySemanticsLabel('视频'), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
  });

  testWidgets('does not show a video badge on cloud photo tiles',
      (tester) async {
    await _pump(tester, isVideo: false);

    expect(find.bySemanticsLabel('视频'), findsNothing);
    expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
  });

  testWidgets('reloads thumbnail when tile is reused for a different item',
      (tester) async {
    final loader = ThumbnailLoader<String>();
    await loader.load('abc', () async => _png);
    await loader.load('def', () async => _otherPng);

    await tester.pumpWidget(_app(loader, _media(isVideo: false)));
    await tester.pump();
    expect(_displayedBytes(tester), _png);

    await tester.pumpWidget(
      _app(loader, _media(isVideo: true, fileId: 'def')),
    );
    await tester.pump();

    expect(_displayedBytes(tester), _otherPng);
    expect(find.bySemanticsLabel('视频'), findsOneWidget);
  });
}
