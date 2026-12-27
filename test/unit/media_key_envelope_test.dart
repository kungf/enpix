import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/crypto/crypto_service.dart';
import 'package:enpix/services/crypto/media_key_envelope.dart';

void main() {
  final crypto = CryptoService();
  late Uint8List masterKey;
  late Uint8List dek;

  setUp(() {
    masterKey = crypto.generateMasterKey();
    dek = crypto.generateDek();
  });

  tearDown(() {
    crypto.secureFree(masterKey);
    crypto.secureFree(dek);
  });

  test('wraps and unwraps a versioned media DEK', () async {
    final wrapped = await wrapMediaDek(crypto, dek, masterKey);
    final unwrapped = await unwrapMediaDek(crypto, wrapped, masterKey);
    addTearDown(() => crypto.secureFree(unwrapped.dek));

    expect(unwrapped.isVersioned, isTrue);
    expect(unwrapped.dek, dek);
  });

  test('recognizes legacy raw wrapped DEKs as unversioned', () async {
    final wrapped = await crypto.wrapKey(dek, masterKey);
    final unwrapped = await unwrapMediaDek(crypto, wrapped, masterKey);
    addTearDown(() => crypto.secureFree(unwrapped.dek));

    expect(unwrapped.isVersioned, isFalse);
    expect(unwrapped.dek, dek);
  });

  test('rejects a wrapped key with an unknown format marker', () async {
    final payload = Uint8List(33)..[0] = 99;
    payload.setAll(1, dek);
    final wrapped = await crypto.wrapKey(payload, masterKey);

    await expectLater(
      unwrapMediaDek(crypto, wrapped, masterKey),
      throwsA(isA<FormatException>()),
    );
  });

  test('rejects malformed bytes and wrong master keys', () async {
    await expectLater(
      unwrapMediaDek(crypto, Uint8List(72), masterKey),
      throwsA(anything),
    );

    final wrapped = await wrapMediaDek(crypto, dek, masterKey);
    final wrongMaster = crypto.generateMasterKey();
    addTearDown(() => crypto.secureFree(wrongMaster));
    await expectLater(
      unwrapMediaDek(crypto, wrapped, wrongMaster),
      throwsA(anything),
    );
  });

  test('base64 helper unwraps versioned keys', () async {
    final wrapped = await wrapMediaDek(crypto, dek, masterKey);
    final unwrapped = await unwrapMediaDekFromBase64(
      crypto,
      CryptoService.b64Encode(wrapped),
      masterKey,
    );
    addTearDown(() => crypto.secureFree(unwrapped.dek));

    expect(unwrapped.isVersioned, isTrue);
    expect(unwrapped.dek, dek);
  });
}
