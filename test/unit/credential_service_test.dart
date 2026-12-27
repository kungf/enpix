import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/services/biometric/biometric_service.dart';
import 'package:enpix/services/crypto/credential_service.dart';
import 'package:enpix/services/crypto/crypto_service.dart';

class _FakeSecureStorage extends Mock implements FlutterSecureStorage {}

/// Scriptable biometric gate for auto-unlock tests.
class _FakeBiometric implements BiometricAuth {
  _FakeBiometric({this.available = true, this.authResult = true});

  bool available;
  bool authResult;
  int authCalls = 0;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<bool> authenticate({required String reason}) async {
    authCalls++;
    return authResult;
  }
}

/// Create a storage mock backed by [backing] for isolated vault instances.
_FakeSecureStorage _stubStorage(Map<String, String> backing) {
  final storage = _FakeSecureStorage();
  when(() => storage.read(key: any(named: 'key'))).thenAnswer(
    (inv) async => backing[inv.namedArguments[#key] as String],
  );
  when(
    () => storage.write(
      key: any(named: 'key'),
      value: any(named: 'value'),
    ),
  ).thenAnswer((inv) async {
    final key = inv.namedArguments[#key] as String;
    final value = inv.namedArguments[#value] as String?;
    if (value == null) {
      backing.remove(key);
    } else {
      backing[key] = value;
    }
  });
  when(() => storage.delete(key: any(named: 'key'))).thenAnswer(
    (inv) async => backing.remove(inv.namedArguments[#key] as String),
  );
  return storage;
}

/// Backs the mock with a real map so reads return what was written,
/// mimicking actual Keychain behavior across calls.
void main() {
  late _FakeSecureStorage storage;
  late Map<String, String> backing;
  late CredentialService cred;

  const slow = Timeout(Duration(minutes: 2));

  setUp(() {
    backing = {};
    storage = _FakeSecureStorage();
    when(() => storage.read(key: any(named: 'key'))).thenAnswer(
      (inv) async => backing[inv.namedArguments[#key] as String],
    );
    when(
      () => storage.write(
        key: any(named: 'key'),
        value: any(named: 'value'),
      ),
    ).thenAnswer((inv) async {
      final key = inv.namedArguments[#key] as String;
      final value = inv.namedArguments[#value] as String?;
      if (value == null) {
        backing.remove(key);
      } else {
        backing[key] = value;
      }
    });
    when(() => storage.delete(key: any(named: 'key'))).thenAnswer(
      (inv) async => backing.remove(inv.namedArguments[#key] as String),
    );
    cred = CredentialService(CryptoService(), storage);
  });

  group('auto-unlock after setup', () {
    test(
      'setupPassphrase persists passphrase so autoUnlock restores session',
      () async {
        // Opted-in user — auto-unlock flag set before setup.
        backing['auto_unlock_enabled'] = 'true';
        await cred.setupPassphrase('correct horse battery staple');
        cred.endSession();
        expect(cred.isSessionActive, isFalse);

        final unlocked = await cred.autoUnlock();

        expect(unlocked, isTrue);
        expect(cred.isSessionActive, isTrue);
      },
      timeout: slow,
    );

    test(
      'session is fully active (with master key) right after setupPassphrase',
      () async {
        await cred.setupPassphrase('correct horse battery staple');

        expect(cred.isSessionActive, isTrue);
        expect(cred.sessionMasterKey, isNotNull);
      },
      timeout: slow,
    );
  });

  group('stable S3 path prefix', () {
    test(
      'path prefix stays the same across passphrase changes',
      () async {
        await cred.setupPassphrase('old password 123');
        final before = await cred.getPathPrefix();

        await cred.changePassphrase('old password 123', 'new password 456');
        final after = await cred.getPathPrefix();

        expect(before, isNot(equals('shared')));
        expect(after, equals(before));
      },
      timeout: slow,
    );

    test(
      'path prefix stays the same across recovery + resetPassphrase',
      () async {
        await cred.setupPassphrase('forgotten password 1');
        final before = await cred.getPathPrefix();
        await cred.unlockWithPassphrase('forgotten password 1');
        final mk = Uint8List.fromList(cred.sessionMasterKey!);
        cred.endSession();

        cred.restoreWithMasterKey(Uint8List.fromList(mk));
        await cred.resetPassphrase('brand new password 2');

        expect(await cred.getPathPrefix(), equals(before));
      },
      timeout: slow,
    );
  });

  group('resetPassphrase (active session)', () {
    test(
      'preserves master key; new password unlocks, old one is rejected',
      () async {
        await cred.setupPassphrase('forgotten password 1');
        await cred.unlockWithPassphrase('forgotten password 1');
        final mk = Uint8List.fromList(cred.sessionMasterKey!);
        cred.endSession();

        // Simulate a restored Master Key session, then reset the password.
        cred.restoreWithMasterKey(Uint8List.fromList(mk));
        await cred.resetPassphrase('brand new password 2');

        expect(cred.isSessionActive, isTrue);
        expect(cred.sessionMasterKey, equals(mk));

        cred.endSession();
        await expectLater(
          cred.unlockWithPassphrase('forgotten password 1'),
          throwsA(isA<WrongPassphraseException>()),
        );
        await cred.unlockWithPassphrase('brand new password 2');
        expect(cred.sessionMasterKey, equals(mk));
      },
      timeout: slow,
    );

    test(
      'autoUnlock works after resetPassphrase',
      () async {
        // Opted-in user — auto-unlock flag set before setup.
        backing['auto_unlock_enabled'] = 'true';
        await cred.setupPassphrase('forgotten password 1');
        await cred.unlockWithPassphrase('forgotten password 1');
        final mk = Uint8List.fromList(cred.sessionMasterKey!);
        cred.endSession();

        cred.restoreWithMasterKey(Uint8List.fromList(mk));
        await cred.resetPassphrase('brand new password 2');
        cred.endSession();

        expect(await cred.autoUnlock(), isTrue);
        expect(cred.sessionMasterKey, equals(mk));
      },
      timeout: slow,
    );

    test(
      'throws without an active master-key session',
      () async {
        expect(
          () => cred.resetPassphrase('whatever pass 1'),
          throwsStateError,
        );
      },
    );
  });

  group('changePassphrase session lifecycle', () {
    test(
      'keeps session active and saves new passphrase for auto-unlock',
      () async {
        // Opted-in user — auto-unlock flag set before setup.
        backing['auto_unlock_enabled'] = 'true';
        await cred.setupPassphrase('old password 123');
        await cred.unlockWithPassphrase('old password 123');
        final mk = Uint8List.fromList(cred.sessionMasterKey!);

        await cred.changePassphrase('old password 123', 'new password 456');

        expect(cred.isSessionActive, isTrue);
        expect(cred.sessionMasterKey, equals(mk));

        cred.endSession();
        expect(await cred.autoUnlock(), isTrue);
        expect(cred.sessionMasterKey, equals(mk));
      },
      timeout: slow,
    );
  });

  group('auto-unlock opt-in (default off)', () {
    test(
      'fresh setup persists no unlock material; autoUnlock returns false',
      () async {
        await cred.setupPassphrase('correct horse battery staple');
        cred.endSession();

        expect(await cred.isAutoUnlockEnabled(), isFalse);
        expect(backing.containsKey('saved_passphrase'), isFalse);
        expect(backing.containsKey('wrapped_kek_v1'), isFalse);

        expect(await cred.autoUnlock(), isFalse);
        expect(cred.isSessionActive, isFalse);
      },
      timeout: slow,
    );

    test(
      'manual unlock works without persisting material',
      () async {
        await cred.setupPassphrase('correct horse battery staple');
        cred.endSession();

        await cred.unlockWithPassphrase('correct horse battery staple');
        expect(cred.isSessionActive, isTrue);
        expect(backing.containsKey('saved_passphrase'), isFalse);
        expect(backing.containsKey('wrapped_kek_v1'), isFalse);
      },
      timeout: slow,
    );

    test(
      'changePassphrase with flag off does not persist new passphrase',
      () async {
        await cred.setupPassphrase('old password 123');
        await cred.changePassphrase('old password 123', 'new password 456');

        expect(backing.containsKey('saved_passphrase'), isFalse);

        cred.endSession();
        await cred.unlockWithPassphrase('new password 456');
        expect(cred.isSessionActive, isTrue);
      },
      timeout: slow,
    );
  });

  group('auto-unlock migration (legacy users)', () {
    test(
      'legacy saved_passphrase without flag is treated as enabled',
      () async {
        await cred.setupPassphrase('correct horse battery staple');
        cred.endSession();
        // Simulate a pre-toggle Keychain: material present, flag absent.
        backing['saved_passphrase'] = 'correct horse battery staple';

        expect(await cred.isAutoUnlockEnabled(), isTrue);
        expect(await cred.autoUnlock(), isTrue);
        expect(cred.isSessionActive, isTrue);
      },
      timeout: slow,
    );
  });

  group('enableAutoUnlock / disableAutoUnlock', () {
    test(
      'enable from active session persists KEK + flag; fast path restores',
      () async {
        await cred.setupPassphrase('correct horse battery staple');
        await cred.enableAutoUnlock();
        cred.endSession();

        expect(await cred.isAutoUnlockEnabled(), isTrue);
        expect(backing.containsKey('wrapped_kek_v1'), isTrue);
        expect(await cred.autoUnlock(), isTrue);
        expect(cred.isSessionActive, isTrue);
      },
      timeout: slow,
    );

    test('enable without an active session throws StateError', () async {
      await expectLater(cred.enableAutoUnlock(), throwsA(isA<StateError>()));
    });

    test(
      'disable clears materials; manual unlock still works',
      () async {
        await cred.setupPassphrase('correct horse battery staple');
        await cred.enableAutoUnlock();
        await cred.disableAutoUnlock();

        expect(await cred.isAutoUnlockEnabled(), isFalse);
        expect(backing.containsKey('saved_passphrase'), isFalse);
        expect(backing.containsKey('wrapped_kek_v1'), isFalse);

        cred.endSession();
        expect(await cred.autoUnlock(), isFalse);
        await cred.unlockWithPassphrase('correct horse battery staple');
        expect(cred.isSessionActive, isTrue);
      },
      timeout: slow,
    );
  });

  group('biometric gate on autoUnlock', () {
    test(
      'gate blocks auto-unlock when authentication fails',
      () async {
        final bio = _FakeBiometric(authResult: false);
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        await gated.setupPassphrase('correct horse battery staple');
        await gated.enableAutoUnlock();
        gated.endSession();

        expect(await gated.autoUnlock(), isFalse);
        expect(gated.isSessionActive, isFalse);
        expect(bio.authCalls, 1);
        // Materials untouched — a retry after successful biometrics works.
        expect(backing.containsKey('wrapped_kek_v1'), isTrue);
      },
      timeout: slow,
    );

    test(
      'gate passes when authentication succeeds',
      () async {
        final bio = _FakeBiometric();
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        await gated.setupPassphrase('correct horse battery staple');
        await gated.enableAutoUnlock();
        gated.endSession();

        expect(await gated.autoUnlock(), isTrue);
        expect(gated.isSessionActive, isTrue);
        expect(bio.authCalls, 1);
      },
      timeout: slow,
    );

    test(
      'gate skipped when biometrics unavailable',
      () async {
        final bio = _FakeBiometric(available: false);
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        await gated.setupPassphrase('correct horse battery staple');
        await gated.enableAutoUnlock();
        gated.endSession();

        expect(await gated.autoUnlock(), isTrue);
        expect(bio.authCalls, 0);
      },
      timeout: slow,
    );
  });

  group('device-key unlock', () {
    test(
      'setupDeviceKey activates a session and hasUnlockMaterial',
      () async {
        await cred.setupDeviceKey();

        expect(cred.isSessionActive, isTrue);
        expect(cred.sessionMasterKey, isNotNull);
        expect(await cred.hasDeviceKey(), isTrue);
        expect(await cred.hasUnlockMaterial(), isTrue);
        expect(await cred.hasPassphrase(), isFalse);
        expect(await cred.isDeviceUnlockEnabled(), isTrue);
      },
    );

    test(
      'autoUnlock restores the session with biometrics',
      () async {
        final bio = _FakeBiometric();
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        await gated.setupDeviceKey();
        final mk = Uint8List.fromList(gated.sessionMasterKey!);
        gated.endSession();

        expect(await gated.autoUnlock(), isTrue);
        expect(gated.isSessionActive, isTrue);
        expect(gated.sessionMasterKey, equals(mk));
        expect(bio.authCalls, 1);
      },
    );

    test(
      'biometric gate blocks device unlock; materials survive for retry',
      () async {
        final bio = _FakeBiometric(authResult: false);
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        await gated.setupDeviceKey();
        gated.endSession();

        expect(await gated.autoUnlock(), isFalse);
        expect(gated.isSessionActive, isFalse);
        expect(bio.authCalls, 1);
        expect(backing.containsKey('device_kek_v1'), isTrue);

        bio.authResult = true;
        expect(await gated.autoUnlock(), isTrue);
        expect(gated.isSessionActive, isTrue);
        expect(bio.authCalls, 2);
      },
    );

    test(
      'does not fail open when biometrics are unavailable',
      () async {
        final bio = _FakeBiometric(available: false);
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        await gated.setupDeviceKey();
        gated.endSession();

        expect(await gated.autoUnlock(), isFalse);
        expect(gated.isSessionActive, isFalse);
        expect(bio.authCalls, 0);
      },
    );

    test(
      'enabling device unlock clears legacy auto-unlock and fails closed without biometrics',
      () async {
        final bio = _FakeBiometric();
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        backing['auto_unlock_enabled'] = 'true';
        await gated.setupPassphrase('correct horse battery staple');
        expect(backing.containsKey('saved_passphrase'), isTrue);
        await gated.enableDeviceUnlock();
        expect(backing['auto_unlock_enabled'], 'false');
        expect(backing.containsKey('saved_passphrase'), isFalse);
        expect(backing.containsKey('wrapped_kek_v1'), isFalse);
        final mk = Uint8List.fromList(gated.sessionMasterKey!);
        gated.endSession();

        bio.available = false;
        expect(await gated.autoUnlock(), isFalse);
        expect(gated.isSessionActive, isFalse);

        // With biometrics available the device key still unlocks.
        bio.available = true;
        expect(await gated.autoUnlock(), isTrue);
        expect(gated.sessionMasterKey, equals(mk));
      },
      timeout: slow,
    );

    test(
      'disableDeviceUnlock leaves no silent legacy auto-unlock fallback',
      () async {
        final bio = _FakeBiometric();
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        backing['auto_unlock_enabled'] = 'true';
        await gated.setupPassphrase('correct horse battery staple');
        await gated.enableDeviceUnlock();
        await gated.disableDeviceUnlock();

        expect(await gated.isAutoUnlockEnabled(), isFalse);
        expect(backing.containsKey('saved_passphrase'), isFalse);
        gated.endSession();
        bio.available = false;
        expect(await gated.autoUnlock(), isFalse);
        expect(gated.isSessionActive, isFalse);
      },
      timeout: slow,
    );

    test('autoUnlock degrades cleanly when secure storage reads fail',
        () async {
      final failing = _FakeSecureStorage();
      when(
        () => failing.read(key: any(named: 'key')),
      ).thenThrow(Exception('keystore invalidated'));
      final gated = CredentialService(
        CryptoService(),
        failing,
        biometric: _FakeBiometric(),
      );

      expect(await gated.autoUnlock(), isFalse);
      expect(await gated.hasPassphrase(), isFalse);
      expect(await gated.hasDeviceKey(), isFalse);
      expect(await gated.hasVaultMaterial(), isFalse);
    });

    test(
      'enableDeviceUnlock throws when biometrics are unavailable',
      () async {
        final bio = _FakeBiometric(available: false);
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        await gated.setupDeviceKey();
        await expectLater(gated.enableDeviceUnlock(), throwsStateError);
      },
    );

    test(
      'setupPassphrase is rejected when a passphrase already exists',
      () async {
        backing['has_passphrase'] = 'true';
        await expectLater(
          cred.setupPassphrase('whatever password 1'),
          throwsStateError,
        );
      },
    );

    test(
      'disableDeviceUnlock requires a passphrase fallback',
      () async {
        await cred.setupDeviceKey();
        await expectLater(cred.disableDeviceUnlock(), throwsStateError);
        expect(await cred.hasDeviceKey(), isTrue);
      },
    );

    test(
      'setupPassphrase is rejected when a device key exists',
      () async {
        await cred.setupDeviceKey();
        await expectLater(
          cred.setupPassphrase('whatever password 1'),
          throwsStateError,
        );
      },
    );

    test(
      'enableDeviceUnlock wraps existing session key; disable clears it',
      () async {
        final bio = _FakeBiometric();
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        await gated.setupPassphrase('correct horse battery staple');
        final mk = Uint8List.fromList(gated.sessionMasterKey!);
        await gated.enableDeviceUnlock();
        expect(backing.containsKey('device_kek_v1'), isTrue);

        gated.endSession();
        expect(await gated.autoUnlock(), isTrue);
        expect(gated.sessionMasterKey, equals(mk));

        await gated.disableDeviceUnlock();
        expect(await gated.hasDeviceKey(), isFalse);
        expect(backing.containsKey('device_kek_v1'), isFalse);
        expect(await gated.isDeviceUnlockEnabled(), isFalse);

        gated.endSession();
        expect(await gated.autoUnlock(), isFalse);
        await gated.unlockWithPassphrase('correct horse battery staple');
        expect(gated.sessionMasterKey, equals(mk));
      },
      timeout: slow,
    );

    test(
      'enableDeviceUnlockIfNeverConfigured creates once, respects opt-out',
      () async {
        // Legacy opted-in user (auto-unlock enabled before device keys).
        backing['auto_unlock_enabled'] = 'true';
        await cred.setupPassphrase('correct horse battery staple');
        await cred.enableDeviceUnlockIfNeverConfigured();
        expect(await cred.hasDeviceKey(), isTrue);

        await cred.disableDeviceUnlock();
        await cred.enableDeviceUnlockIfNeverConfigured();
        expect(await cred.hasDeviceKey(), isFalse);
      },
      timeout: slow,
    );

    test(
      'enableDeviceUnlockIfNeverConfigured respects legacy opt-out',
      () async {
        backing['auto_unlock_enabled'] = 'false';
        await cred.setupPassphrase('correct horse battery staple');
        await cred.enableDeviceUnlockIfNeverConfigured();
        expect(await cred.hasDeviceKey(), isFalse);
      },
      timeout: slow,
    );

    test(
      'enableDeviceUnlockIfNeverConfigured skips fresh setups without legacy flag',
      () async {
        await cred.setupPassphrase('correct horse battery staple');
        await cred.enableDeviceUnlockIfNeverConfigured();
        expect(await cred.hasDeviceKey(), isFalse);
      },
      timeout: slow,
    );

    test(
      'restoreFromKeystore drops stale device key and restores the new Master Key',
      () async {
        final bio = _FakeBiometric();
        final gated =
            CredentialService(CryptoService(), storage, biometric: bio);
        await gated.setupDeviceKey();
        expect(await gated.hasDeviceKey(), isTrue);

        // Build a keystore from a different vault.
        final sourceBacking = <String, String>{};
        final source = CredentialService(
          CryptoService(),
          _stubStorage(sourceBacking),
        );
        await source.setupPassphrase('source password 1');
        final newMk = Uint8List.fromList(source.sessionMasterKey!);
        final payload = await source.buildKeystorePayload();

        await gated.restoreFromKeystore('source password 1', payload);

        expect(gated.sessionMasterKey, equals(newMk));
        expect(await gated.hasDeviceKey(), isFalse);
        expect(backing.containsKey('device_kek_v1'), isFalse);

        await gated.enableDeviceUnlockIfAvailable();
        expect(await gated.hasDeviceKey(), isTrue);
        gated.endSession();
        expect(await gated.autoUnlock(), isTrue);
        expect(gated.sessionMasterKey, equals(newMk));
      },
      timeout: slow,
    );

    group('restoreFromKeystore payload validation', () {
      Uint8List payload(Map<String, Object?> json) =>
          Uint8List.fromList(utf8.encode(jsonEncode(json)));

      final valid = <String, Object?>{
        'v': 1,
        'salt': CryptoService.b64Encode(Uint8List(16)),
        'wrapped_master_key': CryptoService.b64Encode(Uint8List(72)),
        'argon2_memory': 32,
        'argon2_ops': 1,
      };

      test('rejects unsupported version', () async {
        final m = Map<String, Object?>.from(valid)..['v'] = 2;
        await expectLater(
          cred.restoreFromKeystore('pw', payload(m)),
          throwsA(isA<StorageException>()),
        );
      });

      test('rejects missing or out-of-range Argon2 params', () async {
        final missingOps = Map<String, Object?>.from(valid)
          ..remove('argon2_ops');
        await expectLater(
          cred.restoreFromKeystore('pw', payload(missingOps)),
          throwsA(isA<StorageException>()),
        );
        final huge = Map<String, Object?>.from(valid)
          ..['argon2_memory'] = 1 << 40;
        await expectLater(
          cred.restoreFromKeystore('pw', payload(huge)),
          throwsA(isA<StorageException>()),
        );
        final negativeOps = Map<String, Object?>.from(valid)
          ..['argon2_ops'] = -1;
        await expectLater(
          cred.restoreFromKeystore('pw', payload(negativeOps)),
          throwsA(isA<StorageException>()),
        );
      });

      test('rejects wrong types, short wrapped key, and bad JSON', () async {
        final wrongType = Map<String, Object?>.from(valid)..['salt'] = 42;
        await expectLater(
          cred.restoreFromKeystore('pw', payload(wrongType)),
          throwsA(isA<StorageException>()),
        );
        final shortKey = Map<String, Object?>.from(valid)
          ..['wrapped_master_key'] = CryptoService.b64Encode(Uint8List(16));
        await expectLater(
          cred.restoreFromKeystore('pw', payload(shortKey)),
          throwsA(isA<StorageException>()),
        );
        await expectLater(
          cred.restoreFromKeystore('pw', Uint8List.fromList([1, 2, 3])),
          throwsA(isA<StorageException>()),
        );
      });
    });

    test(
      'setting a password on a device-key session preserves the Master Key',
      () async {
        await cred.setupDeviceKey();
        final mk = Uint8List.fromList(cred.sessionMasterKey!);

        await cred.resetPassphrase('brand new password 2');

        expect(cred.isSessionActive, isTrue);
        expect(cred.sessionMasterKey, equals(mk));
        expect(await cred.hasPassphrase(), isTrue);
        expect(await cred.hasDeviceKey(), isTrue);

        cred.endSession();
        await cred.unlockWithPassphrase('brand new password 2');
        expect(cred.sessionMasterKey, equals(mk));
      },
      timeout: slow,
    );

    test(
      'resetAll clears device-key material and pending sync marker',
      () async {
        await cred.setupDeviceKey();
        await cred.markKeystoreSyncPending();
        expect(await cred.isKeystoreSyncPending(), isTrue);

        await cred.resetAll();

        expect(await cred.hasDeviceKey(), isFalse);
        expect(await cred.hasUnlockMaterial(), isFalse);
        expect(backing.containsKey('device_kek_v1'), isFalse);
        expect(backing.containsKey('device_wrapped_master_key_v1'), isFalse);
        expect(await cred.isKeystoreSyncPending(), isFalse);
      },
    );
  });

  group('keystore identity and overwrite guard', () {
    Map<String, dynamic> decodePayload(Uint8List payload) =>
        jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;

    test(
      'hasPasswordKeystore requires password-wrapped material',
      () async {
        expect(await cred.hasPasswordKeystore(), isFalse);

        await cred.setupDeviceKey();
        expect(await cred.hasPasswordKeystore(), isFalse);

        await cred.resetPassphrase('password one 123');
        expect(await cred.hasPasswordKeystore(), isTrue);
      },
      timeout: slow,
    );

    test(
      'buildKeystorePayload keeps vault_id stable across password changes',
      () async {
        await cred.setupPassphrase('old password 123');
        final first = decodePayload(await cred.buildKeystorePayload());
        expect(first['vault_id'], isA<String>());
        expect((first['vault_id'] as String).isNotEmpty, isTrue);

        await cred.resetPassphrase('new password 456');
        final second = decodePayload(await cred.buildKeystorePayload());

        expect(second['vault_id'], first['vault_id']);
        expect(second['salt'], isNot(first['salt']));
      },
      timeout: slow,
    );

    test(
      'restoreFromKeystore adopts payload vault_id and clears overwrite block',
      () async {
        await cred.markKeystoreOverwriteBlocked();
        expect(await cred.isKeystoreOverwriteBlocked(), isTrue);

        final sourceBacking = <String, String>{};
        final source = CredentialService(
          CryptoService(),
          _stubStorage(sourceBacking),
        );
        await source.setupPassphrase('source password 123');
        final payload = await source.buildKeystorePayload();
        final sourceVaultId = decodePayload(payload)['vault_id'];

        await cred.restoreFromKeystore('source password 123', payload);

        expect(await cred.isKeystoreOverwriteBlocked(), isFalse);
        final restored = decodePayload(await cred.buildKeystorePayload());
        expect(restored['vault_id'], sourceVaultId);
      },
      timeout: slow,
    );

    test(
      'restoring a legacy payload without vault_id generates an identity',
      () async {
        final sourceBacking = <String, String>{};
        final source = CredentialService(
          CryptoService(),
          _stubStorage(sourceBacking),
        );
        await source.setupPassphrase('source password 123');
        final raw = decodePayload(await source.buildKeystorePayload())
          ..remove('vault_id');
        final legacyPayload = Uint8List.fromList(utf8.encode(jsonEncode(raw)));

        await cred.restoreFromKeystore('source password 123', legacyPayload);

        final restored = decodePayload(await cred.buildKeystorePayload());
        expect(restored['vault_id'], isA<String>());
        expect((restored['vault_id'] as String).isNotEmpty, isTrue);
        expect(restored['salt'], raw['salt']);
        expect(restored['wrapped_master_key'], raw['wrapped_master_key']);
      },
      timeout: slow,
    );

    test('resetAll clears the overwrite guard flag', () async {
      await cred.markKeystoreOverwriteBlocked();
      expect(await cred.isKeystoreOverwriteBlocked(), isTrue);

      await cred.clearKeystoreOverwriteBlocked();
      expect(await cred.isKeystoreOverwriteBlocked(), isFalse);

      await cred.markKeystoreOverwriteBlocked();
      await cred.resetAll();
      expect(await cred.isKeystoreOverwriteBlocked(), isFalse);
      expect(backing.containsKey('vault_id_v1'), isFalse);
    });
  });

  group('S3 addressing preference', () {
    test('returns null until set, then persists true and false', () async {
      expect(await cred.getS3UsePathStyle(), isNull);

      await cred.saveS3UsePathStyle(false);
      expect(await cred.getS3UsePathStyle(), isFalse);

      await cred.saveS3UsePathStyle(true);
      expect(await cred.getS3UsePathStyle(), isTrue);
    });
  });
}
