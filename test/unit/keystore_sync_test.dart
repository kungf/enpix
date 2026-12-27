import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/keystore_sync.dart';
import 'package:enpix/services/storage/s3_service.dart';

class _MockCredentialService extends Mock implements CredentialService {}

Uint8List _payload({String vaultId = 'vault-a'}) {
  return Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'v': 1,
        'vault_id': vaultId,
        'salt': 'salt-a',
        'wrapped_master_key': 'wrapped-a',
      }),
    ),
  );
}

class _FakeS3 extends S3Service {
  bool remoteExists = false;
  bool putIfAbsentResult = true;
  Uint8List remotePayload = _payload();
  final events = <String>[];
  final putKeys = <String>[];
  final absentKeys = <String>[];
  Object? putError;
  Object? getError;

  @override
  Future<bool> objectExistsStrict(String key) async {
    events.add('exists:$key');
    return remoteExists;
  }

  @override
  Future<Uint8List> getObject(String key) async {
    events.add('get:$key');
    final err = getError;
    if (err != null) throw err;
    return remotePayload;
  }

  @override
  Future<void> putObject(
    String key,
    Uint8List data, {
    Map<String, String>? metadata,
    String? contentType,
  }) async {
    events.add('put:$key');
    final err = putError;
    if (err != null) throw err;
    putKeys.add(key);
  }

  @override
  Future<bool> putObjectIfAbsent(
    String key,
    Uint8List data, {
    String? contentType,
  }) async {
    events.add('putAbsent:$key');
    if (!putIfAbsentResult) return false;
    absentKeys.add(key);
    return true;
  }
}

void main() {
  late _MockCredentialService cred;
  late _FakeS3 s3;
  late Uint8List localPayload;

  setUp(() {
    cred = _MockCredentialService();
    s3 = _FakeS3();
    localPayload = _payload();
    when(() => cred.isKeystoreOverwriteBlocked())
        .thenAnswer((_) async => false);
    when(() => cred.buildKeystorePayload())
        .thenAnswer((_) async => localPayload);
    when(() => cred.markKeystoreSyncPending()).thenAnswer((_) async {
      s3.events.add('markPending');
    });
    when(() => cred.clearKeystoreSyncPending()).thenAnswer((_) async {
      s3.events.add('clearPending');
    });
  });

  test('uploads keystore and warning then clears pending marker', () async {
    await syncKeystoreToS3(cred: cred, s3: s3);

    expect(s3.putKeys, [keystorePath, warningPath]);
    expect(
      s3.events,
      [
        'markPending',
        'put:$keystorePath',
        'put:$warningPath',
        'clearPending',
      ],
    );
  });

  test('refuses and does not upload when overwrite guard is set', () async {
    when(() => cred.isKeystoreOverwriteBlocked()).thenAnswer((_) async => true);

    await expectLater(
      syncKeystoreToS3(cred: cred, s3: s3),
      throwsA(isA<KeystoreOverwriteBlockedException>()),
    );

    expect(s3.events, isEmpty);
    verifyNever(() => cred.markKeystoreSyncPending());
  });

  test('missing password material fails before marking pending', () async {
    when(() => cred.buildKeystorePayload()).thenThrow(StateError('not set up'));

    await expectLater(
      syncKeystoreToS3(cred: cred, s3: s3),
      throwsA(isA<StateError>()),
    );

    verifyNever(() => cred.markKeystoreSyncPending());
    verify(() => cred.clearKeystoreSyncPending()).called(1);
    expect(s3.putKeys, isEmpty);
  });

  test('migration refuses when a remote keystore already exists', () async {
    s3.remoteExists = true;

    await expectLater(
      syncKeystoreToS3(cred: cred, s3: s3, skipIfRemoteExists: true),
      throwsA(isA<KeystoreOverwriteBlockedException>()),
    );

    expect(s3.events, ['exists:$keystorePath']);
    verifyNever(() => cred.markKeystoreSyncPending());
    expect(s3.putKeys, isEmpty);
  });

  test('migration uses conditional put and clears pending on success',
      () async {
    await syncKeystoreToS3(cred: cred, s3: s3, skipIfRemoteExists: true);

    expect(s3.absentKeys, [keystorePath]);
    expect(s3.putKeys, [warningPath]);
    expect(
      s3.events,
      [
        'exists:$keystorePath',
        'markPending',
        'putAbsent:$keystorePath',
        'put:$warningPath',
        'clearPending',
      ],
    );
  });

  test('migration clears pending and throws when conditional put loses race',
      () async {
    s3.putIfAbsentResult = false;

    await expectLater(
      syncKeystoreToS3(cred: cred, s3: s3, skipIfRemoteExists: true),
      throwsA(isA<KeystoreOverwriteBlockedException>()),
    );

    expect(s3.putKeys, isEmpty);
    expect(
      s3.events,
      [
        'exists:$keystorePath',
        'markPending',
        'putAbsent:$keystorePath',
        'clearPending',
      ],
    );
  });

  test('verifyRemoteIdentity allows overwriting a matching vault', () async {
    s3.remoteExists = true;
    s3.remotePayload = _payload(vaultId: 'vault-a');

    await syncKeystoreToS3(
      cred: cred,
      s3: s3,
      verifyRemoteIdentity: true,
    );

    expect(s3.putKeys, [keystorePath, warningPath]);
    expect(s3.absentKeys, isEmpty);
    expect(s3.events, contains('get:$keystorePath'));
  });

  test('verifyRemoteIdentity blocks a foreign vault without marking pending',
      () async {
    s3.remoteExists = true;
    s3.remotePayload = _payload(vaultId: 'vault-other');

    await expectLater(
      syncKeystoreToS3(
        cred: cred,
        s3: s3,
        verifyRemoteIdentity: true,
      ),
      throwsA(isA<KeystoreOverwriteBlockedException>()),
    );

    verifyNever(() => cred.markKeystoreSyncPending());
    expect(s3.putKeys, isEmpty);
  });

  test('propagates remote read failure before marking pending', () async {
    s3.remoteExists = true;
    s3.getError = const StorageException(message: 'GET failed');

    await expectLater(
      syncKeystoreToS3(
        cred: cred,
        s3: s3,
        verifyRemoteIdentity: true,
      ),
      throwsA(isA<StorageException>()),
    );

    verifyNever(() => cred.markKeystoreSyncPending());
    expect(s3.putKeys, isEmpty);
  });

  test('upload failure keeps pending marker for retry', () async {
    s3.putError = const StorageException(message: 'PUT failed');

    await expectLater(
      syncKeystoreToS3(cred: cred, s3: s3),
      throwsA(isA<StorageException>()),
    );

    verify(() => cred.markKeystoreSyncPending()).called(1);
    verifyNever(() => cred.clearKeystoreSyncPending());
  });
}
