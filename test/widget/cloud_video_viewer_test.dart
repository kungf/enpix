import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/presentation/screens/cloud_gallery/widgets/cloud_video_viewer.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/session/decrypted_media_temp_store.dart';

import '../helpers/fake_video_player_platform.dart';

class _MockSecureStorage extends Mock implements FlutterSecureStorage {}

class _FakeCrypto extends CryptoService {
  @override
  void secureFree(Uint8List b) {}
}

class _RecordingTempStore extends DecryptedMediaTempStore {
  _RecordingTempStore({this.onDelete})
      : super(rootProvider: () async => Directory.systemTemp);

  final void Function()? onDelete;
  final List<File> deleted = <File>[];

  @override
  Future<void> delete(File file) async {
    onDelete?.call();
    deleted.add(file);
  }
}

ProviderScope _scope({
  required _RecordingTempStore store,
  required Widget child,
  CredentialService? cred,
}) {
  return ProviderScope(
    overrides: [
      decryptedMediaTempStoreProvider.overrideWithValue(store),
      if (cred != null) credentialServiceProvider.overrideWithValue(cred),
    ],
    child: MaterialApp(home: child),
  );
}

void main() {
  final file = File('/tmp/enpix_video_viewer_widget_test.mov');

  testWidgets('disposes the controller before deleting the temp file',
      (tester) async {
    final platform = FakeVideoPlayerPlatform.install();
    late _RecordingTempStore store;
    store = _RecordingTempStore(
      onDelete: () => expect(platform.disposed, isNotEmpty),
    );

    await tester.pumpWidget(
      _scope(
        store: store,
        child: CloudVideoViewer(file: file, fileName: 'clip.mov'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(platform.created, [1]);
    expect(find.text('无法播放视频'), findsNothing);
    expect(find.byTooltip('暂停'), findsOneWidget);

    await tester.pumpWidget(
      _scope(store: store, child: const SizedBox.shrink()),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(platform.disposed, [1]);
    expect(store.deleted, contains(file));
  });

  testWidgets('shows an error and cleans up when initialization fails',
      (tester) async {
    FakeVideoPlayerPlatform.install(failOnCreate: true);
    final store = _RecordingTempStore();

    await tester.pumpWidget(
      _scope(
        store: store,
        child: CloudVideoViewer(file: file, fileName: 'clip.mov'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('无法播放视频'), findsOneWidget);

    await tester.pumpWidget(
      _scope(store: store, child: const SizedBox.shrink()),
    );
    await tester.pump(const Duration(milliseconds: 50));

    expect(store.deleted, contains(file));
  });

  testWidgets('closes and cleans up when the encryption session locks',
      (tester) async {
    FakeVideoPlayerPlatform.install();
    final store = _RecordingTempStore();
    final cred = CredentialService(_FakeCrypto(), _MockSecureStorage())
      ..restoreWithMasterKey(Uint8List(32));
    final container = ProviderContainer(
      overrides: [
        decryptedMediaTempStoreProvider.overrideWithValue(store),
        credentialServiceProvider.overrideWithValue(cred),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => CloudVideoViewer(
                        file: file,
                        fileName: 'clip.mov',
                      ),
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(CloudVideoViewer), findsOneWidget);

    cred.endSession();
    container.read(sessionTickProvider.notifier).state++;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(find.byType(CloudVideoViewer), findsNothing);
    expect(store.deleted, contains(file));
  });
}
