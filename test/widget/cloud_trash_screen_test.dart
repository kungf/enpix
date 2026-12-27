import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/theme/app_theme.dart';
import 'package:enpix/presentation/screens/cloud_gallery/cloud_trash_screen.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_providers.dart';
import 'package:enpix/services/cloud/cloud_trash.dart';
import 'package:enpix/services/cloud/cloud_trash_repository.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/upload/upload_tracker.dart';

class _FakeTrashGateway implements CloudTrashGateway {
  _FakeTrashGateway(this.items);

  List<TrashedCloudMedia> items;
  final List<String> restoredKeys = [];
  int listCalls = 0;
  Object? restoreError;

  @override
  Future<List<TrashedCloudMedia>> listTrash() async {
    listCalls++;
    return items;
  }

  @override
  Future<CloudRestoreReport> restoreAll(
    Iterable<TrashedCloudMedia> toRestore,
  ) async {
    final error = restoreError;
    if (error != null) throw error;
    var restored = 0;
    final failures = <CloudRestoreFailure>[];
    final restoredFileIds = <String>[];
    for (final item in toRestore) {
      restoredKeys.add(item.media.originalKey);
      if (item.media.fileId == 'broken') {
        failures.add(
          CloudRestoreFailure(media: item, error: Exception('missing')),
        );
        continue;
      }
      items =
          items.where((candidate) => candidate.fileId != item.fileId).toList();
      restored++;
      restoredFileIds.add(item.fileId);
    }
    return CloudRestoreReport(
      restored: restored,
      failures: failures,
      restoredFileIds: restoredFileIds,
    );
  }

  @override
  Future<CloudPurgeReport> purgeExpired({
    DateTime? now,
    Duration retention = kTrashRetention,
    Future<void> Function(String fileId)? onBeforeDelete,
  }) async =>
      const CloudPurgeReport(purged: 0, fileIds: [], failures: []);
}

class _MockTracker extends Mock implements UploadTracker {}

TrashedCloudMedia _trashed(String fileId, DateTime deletedAt) =>
    TrashedCloudMedia(
      media: CloudMedia(
        fileId: fileId,
        thumbnailKey: 'enpix/dev/thumbs/20260307/${fileId}_thumb.enc',
        originalKey: 'enpix/dev/files/20260307/$fileId.enc',
        deviceId: 'dev',
        createdAt: DateTime(2026, 3, 7),
        thumbnailSize: 10,
      ),
      deletedAt: deletedAt,
    );

void main() {
  late _MockTracker tracker;

  setUp(() {
    tracker = _MockTracker();
    when(() => tracker.markRestoredByFileIds(any())).thenAnswer((_) async => 1);
  });

  CredentialService credential({required bool active}) {
    final cred = CredentialService(
      CryptoService(),
      const FlutterSecureStorage(),
    );
    if (active) cred.restoreWithMasterKey(Uint8List(32));
    return cred;
  }

  Future<void> pumpScreen(
    WidgetTester tester,
    _FakeTrashGateway gateway, {
    bool activeSession = true,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          cloudTrashGatewayProvider.overrideWithValue(gateway),
          credentialServiceProvider.overrideWithValue(
            credential(active: activeSession),
          ),
          uploadTrackerProvider.overrideWithValue(tracker),
        ],
        child: MaterialApp(
          theme: AppTheme.lightTheme,
          home: const CloudTrashScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('shows trash items with retention dates and restores one', (
    tester,
  ) async {
    final gateway = _FakeTrashGateway([
      _trashed('abc', DateTime.utc(2026, 3, 1)),
    ]);
    await pumpScreen(tester, gateway);

    expect(find.text('回收站'), findsOneWidget);
    expect(
      find.textContaining('保留 30 天'),
      findsOneWidget,
    );
    expect(find.textContaining('删除于 2026-03-01'), findsOneWidget);
    expect(find.textContaining('保留至 2026-03-31'), findsOneWidget);

    await tester.tap(
      find.byKey(
        const Key('trash_restore_enpix/dev/files/20260307/abc.enc'),
      ),
    );
    await tester.pumpAndSettle();

    expect(gateway.restoredKeys, ['enpix/dev/files/20260307/abc.enc']);
    expect(find.text('已恢复到云端'), findsOneWidget);
    expect(find.text('回收站为空'), findsOneWidget);
    verify(() => tracker.markRestoredByFileIds(['abc'])).called(1);
  });

  testWidgets('shows empty state', (tester) async {
    await pumpScreen(tester, _FakeTrashGateway([]));

    expect(find.text('回收站为空'), findsOneWidget);
    expect(find.textContaining('保留 30 天'), findsOneWidget);
  });

  testWidgets('keeps item and reports failure when restore fails', (
    tester,
  ) async {
    final gateway = _FakeTrashGateway([
      _trashed('broken', DateTime.utc(2026, 3, 1)),
    ]);
    await pumpScreen(tester, gateway);

    await tester.tap(
      find.byKey(
        const Key('trash_restore_enpix/dev/files/20260307/broken.enc'),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('恢复失败，请稍后重试'), findsOneWidget);
    expect(
      find.byKey(
        const Key('trash_item_enpix/dev/files/20260307/broken.enc'),
      ),
      findsOneWidget,
    );
    verifyNever(() => tracker.markRestoredByFileIds(any()));
  });

  testWidgets('shows locked state without loading when session is locked', (
    tester,
  ) async {
    final gateway = _FakeTrashGateway([
      _trashed('abc', DateTime.utc(2026, 3, 1)),
    ]);
    await pumpScreen(tester, gateway, activeSession: false);

    expect(find.text('会话已锁定'), findsOneWidget);
    expect(gateway.listCalls, 0);
  });
}
