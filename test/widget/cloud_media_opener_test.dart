import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/presentation/screens/cloud_gallery/widgets/cloud_image_viewer.dart';
import 'package:enpix/presentation/screens/cloud_gallery/widgets/cloud_media_opener.dart';
import 'package:enpix/presentation/screens/cloud_gallery/widgets/cloud_video_viewer.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_media_repository.dart';
import 'package:enpix/services/cloud/cloud_providers.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/session/decrypted_media_temp_store.dart';
import 'package:enpix/services/storage/s3_service.dart';

import '../helpers/fake_video_player_platform.dart';

final Uint8List _png = Uint8List.fromList(
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
    'AAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
  ),
);

CloudMedia _media() => CloudMedia(
      fileId: 'hash1',
      thumbnailKey: 'enpix/dev/thumbs/20260309/hash1_thumb.enc',
      originalKey: 'enpix/dev/files/20260309/hash1.enc',
      deviceId: 'dev',
      createdAt: DateTime(2026, 3, 9),
      thumbnailSize: 4,
    );

class _MockSecureStorage extends Mock implements FlutterSecureStorage {}

class _FakeCrypto extends CryptoService {
  @override
  void secureFree(Uint8List b) {}
}

class _FakeRepository extends CloudMediaRepository {
  _FakeRepository()
      : super(
          s3: S3Service(),
          crypto: CryptoService(),
          sessionMasterKey: () => null,
        );

  int fetchCalls = 0;
  CloudMediaContent? content;
  Object? error;
  Completer<void>? gate;

  @override
  Future<CloudMediaContent> fetchViewerContent(CloudMedia media) async {
    fetchCalls++;
    final gate = this.gate;
    if (gate != null) await gate.future;
    final failure = error;
    if (failure != null) throw failure;
    return content!;
  }
}

class _FakeTempStore extends DecryptedMediaTempStore {
  _FakeTempStore() : super(rootProvider: () async => Directory.systemTemp);

  final List<File> written = <File>[];
  final List<File> deleted = <File>[];

  @override
  Future<File> write(
    Uint8List bytes, {
    String? fileName,
    String? mimeType,
    bool isVideo = false,
  }) async {
    final file = File('/tmp/enpix_viewer_test_${written.length}.mov');
    written.add(file);
    return file;
  }

  @override
  Future<void> delete(File file) async {
    deleted.add(file);
  }
}

class _Harness extends ConsumerWidget {
  const _Harness({required this.media});

  final CloudMedia media;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      body: Center(
        child: ElevatedButton(
          onPressed: () => openCloudMediaViewer(
            context: context,
            ref: ref,
            media: media,
          ),
          child: const Text('打开'),
        ),
      ),
    );
  }
}

CredentialService _credential({required bool unlocked}) {
  final cred = CredentialService(_FakeCrypto(), _MockSecureStorage());
  if (unlocked) cred.restoreWithMasterKey(Uint8List(32));
  return cred;
}

Future<_FakeTempStore> _pump(
  WidgetTester tester, {
  required CredentialService cred,
  required _FakeRepository repo,
}) async {
  final store = _FakeTempStore();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        credentialServiceProvider.overrideWithValue(cred),
        cloudMediaRepositoryProvider.overrideWithValue(repo),
        decryptedMediaTempStoreProvider.overrideWithValue(store),
      ],
      child: MaterialApp(home: _Harness(media: _media())),
    ),
  );
  return store;
}

void main() {
  testWidgets('opens the viewer with decrypted bytes', (tester) async {
    final cred = _credential(unlocked: true);
    final repo = _FakeRepository()
      ..content = CloudMediaContent(
        bytes: _png,
        fileName: 'photo.jpg',
        hashVerified: true,
      );

    await _pump(tester, cred: cred, repo: repo);
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(repo.fetchCalls, 1);
    expect(find.byType(CloudImageViewer), findsOneWidget);
  });

  testWidgets('opens the video viewer through a temp file and cleans it up',
      (tester) async {
    final platform = FakeVideoPlayerPlatform.install();
    final cred = _credential(unlocked: true);
    final repo = _FakeRepository()
      ..content = CloudMediaContent(
        bytes: Uint8List.fromList([1, 2, 3]),
        fileName: 'clip.MOV',
        hashVerified: true,
        mimeType: 'video/quicktime',
        isVideo: true,
      );

    final store = await _pump(tester, cred: cred, repo: repo);
    await tester.tap(find.text('打开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(repo.fetchCalls, 1);
    expect(find.byType(CloudVideoViewer), findsOneWidget);
    expect(find.byType(CloudImageViewer), findsNothing);
    expect(store.written, hasLength(1));

    await tester.tap(find.byTooltip('关闭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(find.byType(CloudVideoViewer), findsNothing);
    expect(platform.disposed, isNotEmpty);
    expect(store.deleted, contains(store.written.single));
  });

  testWidgets('asks for unlock when the session is locked', (tester) async {
    final cred = _credential(unlocked: false);
    final repo = _FakeRepository();

    await _pump(tester, cred: cred, repo: repo);
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(repo.fetchCalls, 0);
    expect(find.text('请先在设置中设置加密密码'), findsOneWidget);
    expect(find.byType(CloudImageViewer), findsNothing);
  });

  testWidgets('shows an error and closes the dialog when fetching fails',
      (tester) async {
    final cred = _credential(unlocked: true);
    final repo = _FakeRepository()..error = const CloudMediaException('boom');

    await _pump(tester, cred: cred, repo: repo);
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(repo.fetchCalls, 1);
    expect(find.textContaining('打开失败'), findsOneWidget);
    expect(find.byType(CloudImageViewer), findsNothing);
  });

  testWidgets('ignores a failed fetch after the host is unmounted',
      (tester) async {
    final cred = _credential(unlocked: true);
    final gate = Completer<void>();
    final repo = _FakeRepository()
      ..gate = gate
      ..error = const CloudMediaException('boom');

    await _pump(tester, cred: cred, repo: repo);
    await tester.tap(find.text('打开'));
    await tester.pump();

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    gate.complete();
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('打开失败'), findsNothing);
  });
}
