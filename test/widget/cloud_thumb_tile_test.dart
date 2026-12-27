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

CloudMedia _media({required bool isVideo}) => CloudMedia(
      fileId: 'abc',
      thumbnailKey: 'enpix/dev/thumbs/20260307/abc_thumb.enc',
      originalKey: 'enpix/dev/files/20260307/abc.enc',
      deviceId: 'dev',
      createdAt: DateTime(2026, 3, 7),
      thumbnailSize: 4,
      isVideo: isVideo,
    );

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
}
