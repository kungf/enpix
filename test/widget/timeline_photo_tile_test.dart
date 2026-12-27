import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/local_gallery/widgets/timeline_photo_tile.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/timeline/unified_timeline.dart';

final Uint8List _png = Uint8List.fromList(
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
    'AAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
  ),
);

CloudMedia _cloudMedia() => CloudMedia(
      fileId: 'hash1',
      thumbnailKey: 'enpix/dev/thumbs/20260309/hash1_thumb.enc',
      originalKey: 'enpix/dev/files/20260309/hash1.enc',
      deviceId: 'dev',
      createdAt: DateTime(2026, 3, 9),
      thumbnailSize: 4,
    );

TimelineItem _item(
  TimelineItemStatus status, {
  String key = 'local:a',
  String? assetId = 'a',
  bool isVideo = false,
}) {
  return TimelineItem(
    key: key,
    createdAt: DateTime(2026, 3, 9),
    status: status,
    assetId: assetId,
    cloudMedia: status == TimelineItemStatus.cloudOnly
        ? _cloudMedia()
        : (status == TimelineItemStatus.backedUp ? _cloudMedia() : null),
    isVideo: isVideo,
  );
}

Widget _wrap(Widget child) => MaterialApp(
      theme: AppTheme.lightTheme,
      home: Scaffold(
        body: Center(
          child: SizedBox(width: 120, height: 120, child: child),
        ),
      ),
    );

void main() {
  testWidgets('shows the 已备份 badge for backed-up photos', (tester) async {
    final handle = tester.ensureSemantics();

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(TimelineItemStatus.backedUp),
          loadThumbnail: () async => _png,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel('已备份'), findsOneWidget);
    expect(find.byIcon(Icons.cloud_done_rounded), findsOneWidget);
    handle.dispose();
  });

  testWidgets('shows the 仅本地 badge for local-only photos', (tester) async {
    final handle = tester.ensureSemantics();

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(TimelineItemStatus.localOnly),
          loadThumbnail: () async => _png,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel('仅本地'), findsOneWidget);
    expect(find.byIcon(Icons.cloud_upload_rounded), findsOneWidget);
    handle.dispose();
  });

  testWidgets('shows the 仅云端 badge for cloud-only photos', (tester) async {
    final handle = tester.ensureSemantics();

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(
            TimelineItemStatus.cloudOnly,
            key: 'cloud:hash1',
            assetId: null,
          ),
          selectable: false,
          loadThumbnail: () async => _png,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel('仅云端'), findsOneWidget);
    expect(find.byIcon(Icons.cloud_rounded), findsOneWidget);
    handle.dispose();
  });

  testWidgets('retry button reloads a failed thumbnail without hijacking tap',
      (tester) async {
    var calls = 0;
    var taps = 0;

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(TimelineItemStatus.localOnly),
          onTap: () => taps++,
          loadThumbnail: () async {
            calls++;
            return calls == 1 ? null : _png;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(calls, 1);
    expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
    expect(find.byType(Image), findsNothing);
    expect(find.byIcon(Icons.refresh_rounded), findsOneWidget);

    await tester.tap(find.byType(TimelinePhotoTile));
    await tester.pump();
    expect(taps, 1);
    expect(calls, 1);

    await tester.tap(find.byIcon(Icons.refresh_rounded));
    await tester.pumpAndSettle();

    expect(calls, 2);
    expect(find.byType(Image), findsOneWidget);
    expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
  });

  testWidgets('taps still work while the thumbnail is loading', (tester) async {
    final gate = Completer<Uint8List?>();
    var taps = 0;

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(TimelineItemStatus.backedUp),
          loadThumbnail: () => gate.future,
          onTap: () => taps++,
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byType(TimelinePhotoTile));
    await tester.pump();
    expect(taps, 1);

    gate.complete(_png);
    await tester.pumpAndSettle();
  });

  testWidgets('drops a stale thumbnail result after the item key changes',
      (tester) async {
    final first = Completer<Uint8List?>();
    final second = Completer<Uint8List?>();

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(TimelineItemStatus.backedUp, key: 'local:a'),
          loadThumbnail: () => first.future,
        ),
      ),
    );
    await tester.pump();

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(
            TimelineItemStatus.localOnly,
            key: 'local:b',
            assetId: 'b',
          ),
          loadThumbnail: () => second.future,
        ),
      ),
    );
    await tester.pump();

    second.complete(_png);
    await tester.pumpAndSettle();
    first.complete(null);
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
    expect(find.byType(Image), findsOneWidget);
    final image = tester.widget<Image>(find.byType(Image));
    expect((image.image as MemoryImage).bytes, same(_png));
  });

  testWidgets('forwards taps and long presses for selectable photos',
      (tester) async {
    var taps = 0;
    var longs = 0;

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(TimelineItemStatus.backedUp),
          loadThumbnail: () async => _png,
          onTap: () => taps++,
          onLongPress: () => longs++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(TimelinePhotoTile));
    await tester.pump();
    expect(taps, 1);

    await tester.longPress(find.byType(TimelinePhotoTile));
    await tester.pump();
    expect(longs, 1);
  });

  testWidgets('cloud-only photos ignore long presses and selection',
      (tester) async {
    final handle = tester.ensureSemantics();
    var longs = 0;

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(
            TimelineItemStatus.cloudOnly,
            key: 'cloud:hash1',
            assetId: null,
          ),
          selectable: false,
          isSelectionMode: true,
          loadThumbnail: () async => _png,
          onLongPress: () => longs++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.byType(TimelinePhotoTile));
    await tester.pump();

    expect(longs, 0);
    expect(find.bySemanticsLabel('仅云端'), findsOneWidget);
    expect(find.byIcon(Icons.radio_button_unchecked_rounded), findsNothing);
    handle.dispose();
  });

  testWidgets('shows selection state for selectable photos in selection mode',
      (tester) async {
    final handle = tester.ensureSemantics();

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(TimelineItemStatus.backedUp),
          isSelectionMode: true,
          isSelected: true,
          loadThumbnail: () async => _png,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
    expect(find.bySemanticsLabel('已备份'), findsNothing);

    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(TimelineItemStatus.localOnly),
          isSelectionMode: true,
          isSelected: false,
          loadThumbnail: () async => _png,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.radio_button_unchecked_rounded), findsOneWidget);
    expect(find.bySemanticsLabel('仅本地'), findsNothing);
    handle.dispose();
  });

  testWidgets('shows the duration overlay for videos', (tester) async {
    await tester.pumpWidget(
      _wrap(
        TimelinePhotoTile(
          item: _item(TimelineItemStatus.localOnly, isVideo: true),
          duration: const Duration(minutes: 1, seconds: 2),
          loadThumbnail: () async => _png,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('1:02'), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
  });
}
