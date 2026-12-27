import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:logging/logging.dart';
import '../../core/constants/crypto_constants.dart';
import '../../core/errors/storage_exception.dart';
import '../biometric/biometric_service.dart';
import 'crypto_service.dart';

/// Service for securely storing and retrieving user credentials.
///
/// Keychain stores:
///   - AK/SK — plaintext (iOS Keychain / Android EncryptedSharedPreferences
///     provide hardware-backed encryption at rest — no per-user KEK wrapping
///     needed for local credential storage)
///   - KEK — derived from passphrase via Argon2id, held in memory during
///     active session, used to wrap/unwrap per-photo DEKs for end-to-end
///     photo encryption
///
/// Session model:
///   - Default (device key): a Master Key wrapped by a random device KEK
///     stored in Keychain; autoUnlock() restores the session on app start,
///     gated on biometrics when the device has them enrolled.
///   - Encryption password: the Master Key is also wrapped by an Argon2id
///     KEK derived from the passphrase; the wrapped form is uploaded to S3
///     (`enpix/.sys/keystore`) for recovery / switching devices.
///   - Legacy opt-in passphrase auto-unlock: stores the passphrase KEK in
///     Keychain (see [isAutoUnlockEnabled]) when explicitly enabled.
///   - Session KEK must be in memory to upload new photos or decrypt cloud photos
///   - S3 connection (AK/SK) does NOT require a session — credentials are
///     always readable from Keychain
class CredentialService {
  final Logger _log = Logger('CredentialService');
  final CryptoService _crypto;
  final FlutterSecureStorage _storage;
  final BiometricAuth? _biometric;

  // Keychain keys
  static const _akKey = 'access_key_v2';
  static const _skKey = 'secret_key_v2';
  // NOTE: KEK is stored plaintext (Keychain is hardware-encrypted at rest).
  static const _kekKey = 'wrapped_kek_v1'; // key name kept for backward compat
  static const _kekSaltKey = 'kek_salt_v1';
  static const _kekFingerprintKey = 'kek_fingerprint_v1';
  static const _hasPassphraseKey = 'has_passphrase';
  static const _savedPassphraseKey = 'saved_passphrase';
  static const _autoUnlockKey = 'auto_unlock_enabled';
  // Device key (frictionless biometric unlock) — wraps the Master Key.
  static const _deviceKekKey = 'device_kek_v1';
  static const _deviceWrappedMasterKeyKey = 'device_wrapped_master_key_v1';
  static const _deviceUnlockEnabledKey = 'device_unlock_enabled';
  static const _s3EndpointKey = 's3_endpoint';
  static const _s3BucketKey = 's3_bucket';
  static const _s3RegionKey = 's3_region';
  static const _s3UsePathStyleKey = 's3_use_path_style';

  // Master Key chain keys (v2 — Master Key + password-wrapped keystore)
  static const _wrappedMasterKeyKey = 'wrapped_master_key_v1';
  static const _argon2MemoryKey = 'argon2_memory_v1';
  static const _argon2OpsKey = 'argon2_ops_v1';

  /// Stable S3 path prefix. Set once at passphrase setup and never changed
  /// afterwards — the KEK fingerprint changes on every password change or
  /// recovery, and using it as the S3 prefix would orphan previously
  /// uploaded photos. The KEK fingerprint is kept solely for unlock
  /// verification.
  static const _pathPrefixKey = 's3_path_prefix_v1';
  static const _keystoreSyncPendingKey = 'keystore_sync_pending_v1';
  static const _keystoreOverwriteBlockedKey = 'keystore_overwrite_blocked_v1';
  static const _vaultIdKey = 'vault_id_v1';

  // Keystore payload validation bounds (defense against tampered S3 data).
  static const int _minArgon2MemoryKib = 8 * CryptoConstants.argon2Parallelism;
  static const int _maxArgon2MemoryKib = 2 * 1024 * 1024; // 2 GiB
  static const int _maxArgon2Ops = 32;
  static const int _minWrappedKeyLength = CryptoConstants.keyWrapNonceLength +
      CryptoConstants.xchacha20KeyLength +
      16;

  // Session state
  Uint8List? _sessionKek;
  Uint8List? _sessionMasterKey;
  bool _sessionActive = false;

  /// The current session KEK. Null if session not active.
  Uint8List? get sessionKek => _sessionActive ? _sessionKek : null;

  /// The current session Master Key. Null if session not active.
  Uint8List? get sessionMasterKey => _sessionActive ? _sessionMasterKey : null;

  CredentialService(this._crypto, this._storage, {BiometricAuth? biometric})
      : _biometric = biometric;

  // ── Session Management ───────────────────────────────────────

  /// Whether a session is currently active (via device key or password).
  bool get isSessionActive => _sessionActive && _sessionMasterKey != null;

  /// Start a session by providing the unwrapped KEK.
  /// The KEK is held in memory until [endSession] is called or the app terminates.
  void startSession(Uint8List kek) {
    _sessionKek = kek;
    _sessionActive = true;
    _log.info('KEK session started');
  }

  /// End the session and zero KEK + Master Key from memory.
  void endSession() {
    if (_sessionKek != null) {
      _crypto.secureFree(_sessionKek!);
      _sessionKek = null;
    }
    if (_sessionMasterKey != null) {
      _crypto.secureFree(_sessionMasterKey!);
      _sessionMasterKey = null;
    }
    _sessionActive = false;
    _log.info('Session ended (KEK + Master Key zeroed)');
  }

  // ── Device Key Unlock (frictionless) ─────────────────────────

  /// Read from secure storage, degrading to null on platform failures
  /// (e.g. Android backup restore / Keystore invalidation) so callers can
  /// fall back to the password path instead of crashing.
  Future<String?> _safeRead(String key) async {
    try {
      return await _storage.read(key: key);
    } on Exception catch (e) {
      _log.warning('Secure storage read failed ($key): $e');
      return null;
    }
  }

  /// Whether a device key (wrapping the Master Key for biometric unlock)
  /// is stored on this device.
  Future<bool> hasDeviceKey() async {
    final kek = await _safeRead(_deviceKekKey);
    final wrappedMk = await _safeRead(_deviceWrappedMasterKeyKey);
    return kek != null && wrappedMk != null;
  }

  /// Whether any unlock material exists on this device: an encryption
  /// password or a device key.
  Future<bool> hasUnlockMaterial() async =>
      await hasPassphrase() || await hasDeviceKey();

  /// Whether this device already holds vault material (password, device key,
  /// wrapped Master Key, or KEK salt). Used to skip onboarding for existing
  /// installations upgrading from versions without onboarding.
  Future<bool> hasVaultMaterial() async {
    if (await hasUnlockMaterial()) return true;
    final wrapped = await _safeRead(_wrappedMasterKeyKey);
    final salt = await _safeRead(_kekSaltKey);
    return wrapped != null || salt != null;
  }

  /// Whether biometric authentication can be used on this device. When no
  /// [BiometricAuth] was injected (unit tests / desktop) biometrics are
  /// assumed available.
  Future<bool> canUseBiometrics() async {
    final bio = _biometric;
    if (bio == null) return true;
    try {
      return await bio.isAvailable();
    } on Exception catch (e) {
      _log.warning('Biometric availability check failed: $e');
      return false;
    }
  }

  /// Whether biometric (device-key) unlock is enabled. Defaults to on when
  /// a device key exists.
  Future<bool> isDeviceUnlockEnabled() async {
    final flag = await _safeRead(_deviceUnlockEnabledKey);
    if (flag != null) return flag == 'true';
    return hasDeviceKey();
  }

  /// Store a fresh device KEK wrapping [masterKey]. Returns the device KEK
  /// (caller owns the buffer); zeroes it on failure.
  Future<Uint8List> _storeDeviceKey(Uint8List masterKey) async {
    final deviceKek = _crypto.generateMasterKey();
    try {
      final wrappedMk = await _crypto.wrapKey(masterKey, deviceKek);
      await _storage.write(
        key: _deviceKekKey,
        value: CryptoService.b64Encode(deviceKek),
      );
      await _storage.write(
        key: _deviceWrappedMasterKeyKey,
        value: CryptoService.b64Encode(wrappedMk),
      );
      await _storage.write(key: _deviceUnlockEnabledKey, value: 'true');
      return deviceKek;
    } catch (_) {
      _crypto.secureFree(deviceKek);
      rethrow;
    }
  }

  /// Create a fresh Master Key bound to this device so the user can unlock
  /// with biometrics without setting a password.
  Future<void> setupDeviceKey() async {
    _log.info('Setting up device key...');
    final masterKey = _crypto.generateMasterKey();
    final deviceKek = await _storeDeviceKey(masterKey);
    _sessionKek = deviceKek;
    _sessionMasterKey = masterKey;
    _sessionActive = true;
    _log.info('Device-key session set up');
  }

  /// Wrap the active session's Master Key under a device key (or re-enable
  /// an existing one) so future launches can unlock with biometrics.
  Future<void> enableDeviceUnlock() async {
    final masterKey = _sessionMasterKey;
    if (!_sessionActive || masterKey == null) {
      throw StateError('开启刷脸解锁前需要先解锁');
    }
    if (!await canUseBiometrics()) {
      throw StateError('设备未启用面容 ID 或指纹，无法开启刷脸解锁');
    }
    if (await hasDeviceKey()) {
      await _storage.write(key: _deviceUnlockEnabledKey, value: 'true');
    } else {
      final deviceKek = await _storeDeviceKey(masterKey);
      _crypto.secureFree(deviceKek);
    }
    // The device key is now the only auto-unlock path — drop legacy
    // passphrase/KEK material so disabling device unlock later cannot
    // silently fall back to it.
    await _clearLegacyAutoUnlockMaterial();
    _log.info('Device unlock enabled');
  }

  /// Clear legacy passphrase auto-unlock material so it cannot restore the
  /// session once the device-key path is the source of truth.
  Future<void> _clearLegacyAutoUnlockMaterial() async {
    await _storage.delete(key: _savedPassphraseKey);
    await _storage.delete(key: _kekKey);
    await _storage.write(key: _autoUnlockKey, value: 'false');
  }

  /// Enable device unlock when biometrics are available; no-op otherwise.
  /// Used after vault setup/restore to pick the device-key default safely.
  Future<void> enableDeviceUnlockIfAvailable() async {
    if (!await canUseBiometrics()) return;
    await enableDeviceUnlock();
  }

  /// Create a device key after a successful unlock when the user has never
  /// made an explicit choice — migration for existing users only.
  ///
  /// Respects an explicit legacy auto-unlock opt-out (`false`) and skips
  /// fresh setups that never opted into auto-unlock.
  Future<void> enableDeviceUnlockIfNeverConfigured() async {
    if (!_sessionActive || _sessionMasterKey == null) return;
    if (await hasDeviceKey()) return;
    final flag = await _safeRead(_deviceUnlockEnabledKey);
    if (flag == 'false') return;
    if (flag == null && !await isAutoUnlockEnabled()) return;
    if (!await canUseBiometrics()) return;
    await enableDeviceUnlock();
  }

  /// Disable device unlock and clear its key material. Requires a password
  /// fallback — otherwise the user would be locked out after a restart.
  Future<void> disableDeviceUnlock() async {
    if (!await hasPassphrase()) {
      throw StateError('请先设置加密密码，再关闭刷脸解锁');
    }
    await _storage.delete(key: _deviceKekKey);
    await _storage.delete(key: _deviceWrappedMasterKeyKey);
    await _storage.write(key: _deviceUnlockEnabledKey, value: 'false');
    await _clearLegacyAutoUnlockMaterial();
    _log.info('Device unlock disabled (device key + legacy material cleared)');
  }

  Future<bool> _loadSessionFromDeviceKey() async {
    Uint8List? deviceKek;
    try {
      final kekB64 = await _storage.read(key: _deviceKekKey);
      final wrappedMkB64 = await _storage.read(key: _deviceWrappedMasterKeyKey);
      if (kekB64 == null || wrappedMkB64 == null) return false;

      final kek = CryptoService.b64Decode(kekB64);
      deviceKek = kek;
      final wrappedMk = CryptoService.b64Decode(wrappedMkB64);
      final masterKey = await _crypto.unwrapKey(wrappedMk, kek);
      if (masterKey.length != CryptoConstants.xchacha20KeyLength) {
        throw const FormatException(
          'Device-wrapped Master Key has invalid length',
        );
      }

      startSession(kek);
      _sessionMasterKey = masterKey;
      deviceKek = null; // ownership transferred to the session
      _log.info('Session loaded from device key');
      return true;
    } on Exception catch (e) {
      final kek = deviceKek;
      if (kek != null) _crypto.secureFree(kek);
      _log.warning('Device-key session load failed: $e');
      return false;
    }
  }

  // ── Passphrase Setup ─────────────────────────────────────────

  /// Persist the KEK as fast-path auto-unlock material — only when the
  /// user opted in (see [isAutoUnlockEnabled]).
  Future<void> _persistKekForAutoUnlock(Uint8List kek) async {
    if (!await isAutoUnlockEnabled()) return;
    await _storage.write(key: _kekKey, value: CryptoService.b64Encode(kek));
  }

  /// Persist the passphrase as slow-path auto-unlock material (fallback
  /// when Keychain data is corrupt) — only when the user opted in.
  Future<void> _persistPassphraseForAutoUnlock(String passphrase) async {
    if (!await isAutoUnlockEnabled()) return;
    await _storage.write(key: _savedPassphraseKey, value: passphrase);
  }

  /// Whether a passphrase has been set up.
  Future<bool> hasPassphrase() async {
    final val = await _safeRead(_hasPassphraseKey);
    return val == 'true';
  }

  /// Set up a new passphrase: derive KEK (adaptive params), generate Master Key,
  /// wrap Master Key with KEK, store everything. Returns the derived KEK so
  /// callers (e.g. [changePassphrase]) can use it before it is zeroed.
  Future<Uint8List> setupPassphrase(String passphrase) async {
    if (await hasDeviceKey() ||
        await hasPassphrase() ||
        await _storage.read(key: _wrappedMasterKeyKey) != null) {
      throw StateError('主密钥已存在，请解锁后使用 resetPassphrase 设置加密密码');
    }
    _log.info('Setting up passphrase...');
    await _ensureVaultId();

    // Generate salt
    final salt = _crypto.generateSalt();

    // Probe adaptive Argon2id params
    final params = await _crypto.probeArgon2Params(passphrase, salt);
    _log.info(
      'Adaptive Argon2id: memory=${params.memory} KiB, ops=${params.ops}',
    );

    // Derive KEK with probed params
    final kek = await _crypto.deriveKekWithParams(
      passphrase,
      salt,
      memory: params.memory,
      iterations: params.ops,
    );

    // Compute fingerprint for verification
    final fingerprint = await _crypto.computeFingerprint(kek);

    // Generate Master Key (random, never changes)
    final masterKey = _crypto.generateMasterKey();

    // Wrap Master Key with KEK
    final wrappedMk = await _crypto.wrapKey(masterKey, kek);

    // Store to Keychain
    await _storage.write(
      key: _kekSaltKey,
      value: CryptoService.b64Encode(salt),
    );
    await _persistKekForAutoUnlock(kek);
    await _storage.write(key: _kekFingerprintKey, value: fingerprint);
    await _storage.write(key: _hasPassphraseKey, value: 'true');
    await _storage.write(
      key: _wrappedMasterKeyKey,
      value: CryptoService.b64Encode(wrappedMk),
    );
    await _storage.write(
      key: _argon2MemoryKey,
      value: params.memory.toString(),
    );
    await _storage.write(key: _argon2OpsKey, value: params.ops.toString());

    // Stable S3 path prefix — derived from the initial KEK fingerprint and
    // never updated again (see [_pathPrefixKey]).
    await _storage.write(
      key: _pathPrefixKey,
      value: fingerprint.length >= 12 ? fingerprint.substring(0, 12) : 'shared',
    );

    // Save the passphrase for auto-unlock on next app start — opt-in only.
    // When auto-unlock is off the user unlocks manually in Settings.
    await _persistPassphraseForAutoUnlock(passphrase);

    // Activate the full session immediately — KEK and Master Key in memory.
    // Previously only the KEK was set by callers, leaving sessionMasterKey
    // null and isSessionActive false, so backups were blocked right after
    // the user set their password.
    _sessionKek = kek;
    _sessionMasterKey = masterKey;
    _sessionActive = true;

    _log.info(
      'Passphrase setup complete (adaptive params, Master Key generated)',
    );
    return kek;
  }

  /// The S3 path prefix — always empty (prefix configuration removed).
  Future<String> getPathPrefix() async => '';

  static String _generateVaultId() {
    final random = Random.secure();
    final bytes = Uint8List.fromList(
      List<int>.generate(16, (_) => random.nextInt(256)),
    );
    return CryptoService.b64Encode(bytes);
  }

  Future<String> _ensureVaultId() async {
    final existing = await _storage.read(key: _vaultIdKey);
    if (existing != null && existing.trim().isNotEmpty) return existing.trim();
    final id = _generateVaultId();
    await _storage.write(key: _vaultIdKey, value: id);
    return id;
  }

  /// The data that should be uploaded to enpix/.sys/keystore so the user
  /// can recover with their password on a new device.
  Future<Uint8List> buildKeystorePayload() async {
    final salt = await _storage.read(key: _kekSaltKey);
    final wrappedMk = await _storage.read(key: _wrappedMasterKeyKey);
    if (salt == null || wrappedMk == null) {
      throw StateError('Keystore data not available — set up passphrase first');
    }
    final vaultId = await _ensureVaultId();
    final memory = await _storage.read(key: _argon2MemoryKey);
    final ops = await _storage.read(key: _argon2OpsKey);
    final json = jsonEncode({
      'v': 1,
      'vault_id': vaultId,
      'salt': salt,
      'wrapped_master_key': wrappedMk,
      if (memory != null && int.tryParse(memory) != null)
        'argon2_memory': int.parse(memory),
      if (ops != null && int.tryParse(ops) != null)
        'argon2_ops': int.parse(ops),
    });
    return Uint8List.fromList(utf8.encode(json));
  }

  /// Validate and decode a keystore payload from S3. Throws [StorageException]
  /// for malformed, incomplete, or out-of-range payloads.
  ({
    Uint8List salt,
    Uint8List wrappedMk,
    int? memory,
    int? ops,
    String? vaultId
  }) _parseKeystorePayload(Uint8List payload) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(payload, allowMalformed: false));
    } on FormatException catch (e) {
      throw StorageException(message: 'Keystore data is not valid JSON: $e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const StorageException(message: 'Keystore data is malformed');
    }
    final version = decoded['v'];
    if (version is! int || version != 1) {
      throw const StorageException(message: 'Unsupported keystore version');
    }
    final saltB64 = decoded['salt'];
    final wrappedMkB64 = decoded['wrapped_master_key'];
    if (saltB64 is! String || wrappedMkB64 is! String) {
      throw const StorageException(message: 'Keystore data is incomplete');
    }
    final Uint8List salt;
    final Uint8List wrappedMk;
    try {
      salt = CryptoService.b64Decode(saltB64);
      wrappedMk = CryptoService.b64Decode(wrappedMkB64);
    } on FormatException catch (e) {
      throw StorageException(message: 'Keystore data is malformed: $e');
    }
    if (salt.length < CryptoConstants.argon2SaltLength) {
      throw const StorageException(message: 'Keystore salt is invalid');
    }
    if (wrappedMk.length < _minWrappedKeyLength) {
      throw const StorageException(message: 'Keystore key data is invalid');
    }

    final memRaw = decoded['argon2_memory'];
    final opsRaw = decoded['argon2_ops'];
    if ((memRaw == null) != (opsRaw == null)) {
      throw const StorageException(
        message: 'Keystore Argon2 params are incomplete',
      );
    }
    int? memory;
    int? ops;
    if (memRaw != null) {
      if (memRaw is! int ||
          opsRaw is! int ||
          memRaw < _minArgon2MemoryKib ||
          memRaw > _maxArgon2MemoryKib ||
          opsRaw < 1 ||
          opsRaw > _maxArgon2Ops) {
        throw const StorageException(
          message: 'Keystore Argon2 params are out of range',
        );
      }
      memory = memRaw;
      ops = opsRaw;
    }
    final vaultIdRaw = decoded['vault_id'];
    final vaultId = vaultIdRaw is String && vaultIdRaw.trim().isNotEmpty
        ? vaultIdRaw.trim()
        : null;
    return (
      salt: salt,
      wrappedMk: wrappedMk,
      memory: memory,
      ops: ops,
      vaultId: vaultId
    );
  }

  /// Restore the Master Key from a keystore payload (downloaded from
  /// enpix/.sys/keystore). The XChaCha20-Poly1305 unwrap implicitly
  /// verifies the password — a wrong password produces a MAC failure.
  Future<Uint8List> restoreFromKeystore(
    String password,
    Uint8List payload,
  ) async {
    final parsed = _parseKeystorePayload(payload);
    final salt = parsed.salt;
    // Use adaptive Argon2id params if available, fall back to legacy fixed
    // params for keystores uploaded before adaptive params were included.
    final memory = parsed.memory;
    final ops = parsed.ops;

    final Uint8List kek;
    try {
      if (memory != null && ops != null) {
        kek = await _crypto.deriveKekWithParams(
          password,
          salt,
          memory: memory,
          iterations: ops,
        );
      } else {
        kek = await _crypto.deriveKek(password, salt);
      }
    } on Exception catch (e) {
      throw StorageException(message: 'Keystore key derivation failed: $e');
    }

    final Uint8List masterKey;
    try {
      masterKey = await _crypto.unwrapKey(parsed.wrappedMk, kek);
    } on Exception catch (_) {
      _crypto.secureFree(kek);
      throw const WrongPassphraseException();
    }
    if (masterKey.length != CryptoConstants.xchacha20KeyLength) {
      _crypto.secureFree(kek);
      throw const StorageException(message: 'Keystore key data is invalid');
    }

    // The restored vault may hold a different Master Key than the local
    // device key. Drop the old session and stale device-key material so
    // biometric unlock cannot resurrect the previous Master Key.
    endSession();
    await _storage.delete(key: _deviceKekKey);
    await _storage.delete(key: _deviceWrappedMasterKeyKey);
    await _storage.delete(key: _deviceUnlockEnabledKey);

    // Persist everything to Keychain so the session survives restarts.
    final fingerprint = await _crypto.computeFingerprint(kek);
    final saltB64 = CryptoService.b64Encode(salt);
    final wrappedMkB64 = CryptoService.b64Encode(parsed.wrappedMk);
    await _storage.write(key: _kekSaltKey, value: saltB64);
    await _persistKekForAutoUnlock(kek);
    await _storage.write(key: _kekFingerprintKey, value: fingerprint);
    await _storage.write(key: _hasPassphraseKey, value: 'true');
    await _storage.write(key: _wrappedMasterKeyKey, value: wrappedMkB64);
    await _storage.write(
      key: _vaultIdKey,
      value: parsed.vaultId ?? _generateVaultId(),
    );
    await _persistPassphraseForAutoUnlock(password);
    if (memory != null && ops != null) {
      await _storage.write(key: _argon2MemoryKey, value: memory.toString());
      await _storage.write(key: _argon2OpsKey, value: ops.toString());
    } else {
      // Legacy payload without adaptive params — clear stale params so
      // unlockWithPassphrase uses the matching fixed-parameter fallback.
      await _storage.delete(key: _argon2MemoryKey);
      await _storage.delete(key: _argon2OpsKey);
    }

    await _storage.delete(key: _keystoreOverwriteBlockedKey);
    startSession(kek);
    _sessionMasterKey = masterKey;

    _log.info('Session restored from keystore');
    return masterKey;
  }

  // ── KEK Unlock ───────────────────────────────────────────────

  /// Unlock the KEK and Master Key using the passphrase.
  /// Returns the unwrapped KEK (caller must call startSession or zero after use).
  Future<Uint8List> unlockWithPassphrase(String passphrase) async {
    final saltB64 = await _storage.read(key: _kekSaltKey);
    final fingerprint = await _storage.read(key: _kekFingerprintKey);

    if (saltB64 == null || fingerprint == null) {
      throw StateError('No passphrase has been set up');
    }

    final salt = CryptoService.b64Decode(saltB64);

    // Try adaptive params first, fall back to legacy fixed params.
    final memStr = await _storage.read(key: _argon2MemoryKey);
    final opsStr = await _storage.read(key: _argon2OpsKey);

    Uint8List kek;
    if (memStr != null && opsStr != null) {
      kek = await _crypto.deriveKekWithParams(
        passphrase,
        salt,
        memory: int.parse(memStr),
        iterations: int.parse(opsStr),
      );
    } else {
      // Legacy user — use fixed params.
      kek = await _crypto.deriveKek(passphrase, salt);
    }

    // Verify fingerprint
    final computed = await _crypto.computeFingerprint(kek);
    if (computed != fingerprint) {
      _crypto.secureFree(kek);
      throw const WrongPassphraseException();
    }

    // Unwrap Master Key — required for a valid session.
    final wrappedMkB64 = await _storage.read(key: _wrappedMasterKeyKey);
    if (wrappedMkB64 == null) {
      _crypto.secureFree(kek);
      throw const StorageException(message: '密钥数据不完整，请尝试从云端恢复');
    }
    final Uint8List masterKey;
    try {
      final wrappedMk = CryptoService.b64Decode(wrappedMkB64);
      masterKey = await _crypto.unwrapKey(wrappedMk, kek);
    } on Exception catch (e) {
      _crypto.secureFree(kek);
      throw StorageException(message: '密钥数据损坏，无法解锁: $e', cause: e);
    }
    if (masterKey.length != CryptoConstants.xchacha20KeyLength) {
      _crypto.secureFree(kek);
      throw const StorageException(message: '密钥数据损坏，无法解锁');
    }

    // Start session
    startSession(kek);
    _sessionMasterKey = masterKey;

    // Save passphrase for auto-unlock on next app start — opt-in only.
    await _persistPassphraseForAutoUnlock(passphrase);

    return kek;
  }

  /// Restore access with an externally recovered Master Key (e.g. after a
  /// keystore restore or in tests). Keeps the Keychain material unchanged;
  /// callers typically set a password next via [resetPassphrase].
  void restoreWithMasterKey(Uint8List masterKey) {
    _sessionMasterKey = masterKey;
    _sessionActive = true;
    _log.info('Session restored with Master Key (no KEK)');
  }

  /// Whether the session has a Master Key (device key or password unlock).
  bool get hasMasterKey => _sessionActive && _sessionMasterKey != null;

  /// Load the KEK directly from Keychain — no Argon2id derivation needed.
  /// Verifies integrity via fingerprint, then unwraps the Master Key.
  /// Returns true if a valid session was loaded.
  Future<bool> _loadSessionFromKeychain() async {
    try {
      final kekB64 = await _storage.read(key: _kekKey);
      final fingerprint = await _storage.read(key: _kekFingerprintKey);
      if (kekB64 == null || fingerprint == null) return false;

      final kek = CryptoService.b64Decode(kekB64);

      // Verify KEK integrity (fingerprint must match).
      final computed = await _crypto.computeFingerprint(kek);
      if (computed != fingerprint) {
        _crypto.secureFree(kek);
        return false;
      }

      // Unwrap Master Key — required for a valid session.
      final wrappedMkB64 = await _storage.read(key: _wrappedMasterKeyKey);
      if (wrappedMkB64 == null) {
        _crypto.secureFree(kek);
        return false;
      }
      final Uint8List masterKey;
      try {
        final wrappedMk = CryptoService.b64Decode(wrappedMkB64);
        masterKey = await _crypto.unwrapKey(wrappedMk, kek);
      } on Exception catch (e) {
        _crypto.secureFree(kek);
        _log.warning('Fast session load failed: $e');
        return false;
      }
      if (masterKey.length != CryptoConstants.xchacha20KeyLength) {
        _crypto.secureFree(kek);
        return false;
      }

      startSession(kek);
      _sessionMasterKey = masterKey;
      _log.info('Session loaded from Keychain (fast path)');
      return true;
    } on Exception catch (e) {
      _log.warning('Fast session load failed: $e');
      return false;
    }
  }

  /// Whether auto-unlock (restoring the session on app start without
  /// typing the passphrase) is enabled.
  ///
  /// Migration: users who saved unlock material before this flag existed
  /// are treated as enabled — the opt-in default only applies to new
  /// setups.
  Future<bool> isAutoUnlockEnabled() async {
    final flag = await _safeRead(_autoUnlockKey);
    if (flag != null) return flag == 'true';
    final saved = await _safeRead(_savedPassphraseKey);
    final kek = await _safeRead(_kekKey);
    return saved != null || kek != null;
  }

  /// Enable auto-unlock. Requires an active session — the current KEK is
  /// persisted as the fast-path restore material. The passphrase itself
  /// is (re)saved on the next manual unlock or passphrase change.
  Future<void> enableAutoUnlock() async {
    final kek = _sessionKek;
    if (!_sessionActive || kek == null) {
      throw StateError('开启自动解锁前需要先解锁');
    }
    await _storage.write(key: _kekKey, value: CryptoService.b64Encode(kek));
    await _storage.write(key: _autoUnlockKey, value: 'true');
    _log.info('Auto-unlock enabled');
  }

  /// Disable auto-unlock and clear all restore material from Keychain.
  /// Manual unlock (encryption password) is unaffected.
  Future<void> disableAutoUnlock() async {
    await _clearLegacyAutoUnlockMaterial();
    _log.info('Auto-unlock disabled (restore materials cleared)');
  }

  /// Run the biometric prompt.
  ///
  /// Returns true/false for a real prompt outcome, or null when biometrics
  /// are unavailable. Device-key unlock treats null as fail-closed and
  /// never restores the Master Key without a successful prompt.
  Future<bool?> _runBiometricGate() async {
    final bio = _biometric;
    if (bio == null) return null;
    try {
      if (!await bio.isAvailable()) return null;
      return await bio.authenticate(reason: '验证身份以恢复加密会话');
    } on Exception catch (e) {
      _log.warning('Biometric prompt failed: $e');
      return false;
    }
  }

  /// Try to auto-unlock the session on cold start.
  ///
  /// Device-key path: requires a successful biometric prompt; if biometrics
  /// are unavailable or the prompt fails the session stays locked (falls back
  /// to manual passphrase unlock).
  ///
  /// Legacy passphrase auto-unlock: opt-in only (see [isAutoUnlockEnabled]);
  /// fast path reads KEK directly from Keychain, slow path re-derives KEK
  /// from the saved passphrase.
  ///
  /// Returns true if unlock succeeded.
  Future<bool> autoUnlock() async {
    if (isSessionActive) return true;

    // Device-key path (biometric-gated). Fail closed: unavailable biometrics
    // or corrupt device-key material must never restore the Master Key
    // silently or fall through to legacy material.
    if (await hasDeviceKey() && await isDeviceUnlockEnabled()) {
      final gate = await _runBiometricGate();
      if (gate != true) return false;
      return _loadSessionFromDeviceKey();
    }

    // Auto-unlock is opt-in — when disabled the user unlocks manually
    // in Settings (passphrase).
    if (!await isAutoUnlockEnabled()) return false;

    // Biometric gate: when biometrics are usable, restoring requires user
    // presence. Legacy opted-in users on devices without biometrics keep
    // the historical restore behavior.
    final gate = await _runBiometricGate();
    if (gate == false) return false;

    // Fast path: load KEK directly from Keychain.
    if (await _loadSessionFromKeychain()) return true;

    // Slow path: re-derive KEK from saved passphrase.
    try {
      final passphrase = await _storage.read(key: _savedPassphraseKey);
      if (passphrase == null) return false;
      await unlockWithPassphrase(passphrase);
      return true;
    } on Exception catch (e) {
      _log.warning('Auto-unlock failed: $e');
      // Clear invalid saved passphrase
      await _storage.delete(key: _savedPassphraseKey);
      return false;
    }
  }

  /// Verify the passphrase without starting a session.
  Future<bool> verifyPassphrase(String passphrase) async {
    try {
      await unlockWithPassphrase(passphrase);
      endSession();
      return true;
    } on WrongPassphraseException {
      return false;
    } on StateError {
      return false; // No passphrase set up
    } on Exception catch (_) {
      // Corrupted Keychain data or other unexpected failure.
      return false;
    }
  }

  /// Change the passphrase: re-derive KEK with new password, re-wrap the
  /// existing Master Key. Master Key itself never changes.
  Future<void> changePassphrase(
    String oldPassphrase,
    String newPassphrase,
  ) async {
    _log.info('Changing passphrase...');
    await _ensureVaultId();

    // Read existing S3 credentials before ending the old session.
    final creds = await loadS3Credentials();

    // Unlock with old KEK to verify the old password is correct.
    final oldKek = await unlockWithPassphrase(oldPassphrase);

    // Preserve the Master Key before ending the old session.
    // Deep copy — endSession() will zero the original buffer.
    final masterKey = _sessionMasterKey != null
        ? Uint8List.fromList(_sessionMasterKey!)
        : null;

    // End old session, then zero the local reference.
    endSession();
    _crypto.secureFree(oldKek);

    // Derive new KEK with adaptive params.
    final salt = _crypto.generateSalt();
    final params = await _crypto.probeArgon2Params(newPassphrase, salt);
    final newKek = await _crypto.deriveKekWithParams(
      newPassphrase,
      salt,
      memory: params.memory,
      iterations: params.ops,
    );
    final fingerprint = await _crypto.computeFingerprint(newKek);

    // Re-wrap the same Master Key with the new KEK.
    Uint8List? wrappedMk;
    if (masterKey != null) {
      wrappedMk = await _crypto.wrapKey(masterKey, newKek);
    }

    // Store updated Keychain entries.
    await _storage.write(
      key: _kekSaltKey,
      value: CryptoService.b64Encode(salt),
    );
    await _persistKekForAutoUnlock(newKek);
    await _storage.write(key: _kekFingerprintKey, value: fingerprint);
    await _storage.write(
      key: _argon2MemoryKey,
      value: params.memory.toString(),
    );
    await _storage.write(key: _argon2OpsKey, value: params.ops.toString());
    if (wrappedMk != null) {
      await _storage.write(
        key: _wrappedMasterKeyKey,
        value: CryptoService.b64Encode(wrappedMk),
      );
    }

    // Re-save S3 credentials.
    if (creds != null) {
      await saveS3Credentials(creds.accessKey, creds.secretKey);
    }

    // Save the NEW passphrase for auto-unlock — previously the saved
    // passphrase stayed the old one, so the next launch failed auto-unlock
    // and cleared it, locking the user out with no unlock UI.
    await _persistPassphraseForAutoUnlock(newPassphrase);

    // Resume the session with the new KEK and the preserved Master Key
    // (both now owned by the session — do NOT zero them). Previously the
    // session was left dead after a password change.
    _sessionKek = newKek;
    _sessionMasterKey = masterKey;
    _sessionActive = true;

    _log.info('Passphrase changed successfully (Master Key preserved)');
  }

  /// Set or reset the encryption password on an active session.
  ///
  /// Re-wraps the EXISTING session Master Key with a KEK derived from
  /// [newPassphrase] — the Master Key never changes, so all previously
  /// uploaded photos remain decryptable. The stable S3 path prefix
  /// (see [getPathPrefix]) is intentionally left untouched.
  ///
  /// Requires an active session holding a Master Key (e.g. a device-key
  /// session or [restoreWithMasterKey]); throws [StateError] otherwise.
  Future<void> resetPassphrase(String newPassphrase) async {
    final masterKey = _sessionMasterKey;
    if (!_sessionActive || masterKey == null) {
      throw StateError('设置加密密码前需要先解锁');
    }
    _log.info('Resetting passphrase on active session...');
    await _ensureVaultId();

    // Derive new KEK with adaptive params.
    final salt = _crypto.generateSalt();
    final params = await _crypto.probeArgon2Params(newPassphrase, salt);
    final newKek = await _crypto.deriveKekWithParams(
      newPassphrase,
      salt,
      memory: params.memory,
      iterations: params.ops,
    );
    final fingerprint = await _crypto.computeFingerprint(newKek);

    // Re-wrap the same Master Key with the new KEK.
    final wrappedMk = await _crypto.wrapKey(masterKey, newKek);

    // Store updated Keychain entries.
    await _storage.write(
      key: _kekSaltKey,
      value: CryptoService.b64Encode(salt),
    );
    await _persistKekForAutoUnlock(newKek);
    await _storage.write(key: _kekFingerprintKey, value: fingerprint);
    await _storage.write(key: _hasPassphraseKey, value: 'true');
    await _storage.write(
      key: _wrappedMasterKeyKey,
      value: CryptoService.b64Encode(wrappedMk),
    );
    await _storage.write(
      key: _argon2MemoryKey,
      value: params.memory.toString(),
    );
    await _storage.write(key: _argon2OpsKey, value: params.ops.toString());
    await _persistPassphraseForAutoUnlock(newPassphrase);

    // Refresh the session with the new KEK; Master Key stays as-is.
    final oldKek = _sessionKek;
    _sessionKek = newKek;
    _sessionActive = true;
    if (oldKek != null) _crypto.secureFree(oldKek);

    _log.info('Passphrase reset complete (Master Key preserved)');
  }

  // ── S3 Credential Storage ────────────────────────────────────

  /// Save S3 credentials to Keychain (hardware-encrypted by the platform).
  Future<void> saveS3Credentials(String accessKey, String secretKey) async {
    await _storage.write(key: _akKey, value: accessKey);
    await _storage.write(key: _skKey, value: secretKey);
    _log.info('S3 credentials saved');
  }

  /// Load S3 credentials directly from Keychain.
  Future<({String accessKey, String secretKey})?> loadS3Credentials() async {
    final ak = await _storage.read(key: _akKey);
    final sk = await _storage.read(key: _skKey);
    if (ak == null || sk == null) return null;
    return (accessKey: ak, secretKey: sk);
  }

  /// Get the KEK fingerprint (12-char prefix used for S3 path isolation).
  Future<String?> getKekFingerprint() async {
    return _storage.read(key: _kekFingerprintKey);
  }

  /// Whether S3 credentials have been saved.
  Future<bool> hasS3Credentials() async {
    final ak = await _storage.read(key: _akKey);
    return ak != null;
  }

  /// Save S3 connection details (endpoint, bucket, region).
  Future<void> saveS3Endpoint(String endpoint) async =>
      await _storage.write(key: _s3EndpointKey, value: endpoint);

  Future<void> saveS3Bucket(String bucket) async =>
      await _storage.write(key: _s3BucketKey, value: bucket);

  Future<void> saveS3Region(String region) async =>
      await _storage.write(key: _s3RegionKey, value: region);

  Future<void> saveS3UsePathStyle(bool usePathStyle) async =>
      await _storage.write(
        key: _s3UsePathStyleKey,
        value: usePathStyle ? 'true' : 'false',
      );

  /// Load S3 connection details.
  Future<String?> getS3Endpoint() async => _storage.read(key: _s3EndpointKey);

  Future<String?> getS3Bucket() async => _storage.read(key: _s3BucketKey);

  Future<String?> getS3Region() async => _storage.read(key: _s3RegionKey);

  /// Null when no explicit addressing style has been saved yet.
  Future<bool?> getS3UsePathStyle() async {
    final raw = await _storage.read(key: _s3UsePathStyleKey);
    if (raw == null) return null;
    return raw == 'true';
  }

  /// Delete stored S3 credentials.
  Future<void> deleteS3Credentials() async {
    await _storage.delete(key: _akKey);
    await _storage.delete(key: _skKey);
    _log.warning('S3 credentials deleted');
  }

  Future<void> resetAll() async {
    endSession();
    await _storage.delete(key: _akKey);
    await _storage.delete(key: _skKey);
    await _storage.delete(key: _kekKey);
    await _storage.delete(key: _kekSaltKey);
    await _storage.delete(key: _kekFingerprintKey);
    await _storage.delete(key: _hasPassphraseKey);
    await _storage.delete(key: _savedPassphraseKey);
    await _storage.delete(key: _autoUnlockKey);
    await _storage.delete(key: _wrappedMasterKeyKey);
    await _storage.delete(key: _argon2MemoryKey);
    await _storage.delete(key: _argon2OpsKey);
    await _storage.delete(key: _pathPrefixKey);
    await _storage.delete(key: _keystoreSyncPendingKey);
    await _storage.delete(key: _keystoreOverwriteBlockedKey);
    await _storage.delete(key: _vaultIdKey);
    await _storage.delete(key: _deviceKekKey);
    await _storage.delete(key: _deviceWrappedMasterKeyKey);
    await _storage.delete(key: _deviceUnlockEnabledKey);
    _log.warning('All credentials and keys deleted');
  }

  /// Whether the last keystore sync to S3 failed or was interrupted.
  Future<bool> isKeystoreSyncPending() async =>
      await _safeRead(_keystoreSyncPendingKey) == 'true';

  /// Mark the remote keystore as possibly stale (called before uploading).
  Future<void> markKeystoreSyncPending() async {
    await _storage.write(key: _keystoreSyncPendingKey, value: 'true');
  }

  /// Clear the pending marker once the keystore upload succeeded.
  Future<void> clearKeystoreSyncPending() async {
    await _storage.delete(key: _keystoreSyncPendingKey);
  }

  /// Whether both parts of a password-wrapped recovery keystore exist.
  Future<bool> hasPasswordKeystore() async {
    final salt = await _safeRead(_kekSaltKey);
    final wrapped = await _safeRead(_wrappedMasterKeyKey);
    return salt != null && wrapped != null;
  }

  /// True when the current storage target already had a remote keystore and
  /// the user chose to switch without overwriting it.
  Future<bool> isKeystoreOverwriteBlocked() async =>
      await _safeRead(_keystoreOverwriteBlockedKey) == 'true';

  Future<void> markKeystoreOverwriteBlocked() async {
    await _storage.write(key: _keystoreOverwriteBlockedKey, value: 'true');
  }

  Future<void> clearKeystoreOverwriteBlocked() async {
    await _storage.delete(key: _keystoreOverwriteBlockedKey);
  }
}
