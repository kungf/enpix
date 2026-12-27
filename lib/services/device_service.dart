import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:logging/logging.dart';
import 'package:uuid/uuid.dart';

/// Manages this device's opaque S3 path identifiers.
///
/// A random UUID v4 is generated once on first launch and persisted in
/// Keychain. Legacy `{name}-{model}` path IDs are captured into a historical
/// list (for upload dedupe) and removed so the device name no longer leaks
/// into S3 keys.
class DeviceService {
  DeviceService({
    FlutterSecureStorage? storage,
    String Function()? idGenerator,
  })  : _storage = storage ?? const FlutterSecureStorage(),
        _generateId = idGenerator ?? _defaultRandomId;

  final Logger _log = Logger('DeviceService');
  final FlutterSecureStorage _storage;
  final String Function() _generateId;
  static const _legacyPathIdKey = 'device_path_id';
  static const _legacyNameKey = 'device_name';
  static const _pathIdKey = 'device_path_id_v2';
  static const _legacyPathIdsKey = 'legacy_device_path_ids_v1';
  static final _uuidV4Pattern = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );
  static final _legacyPathIdPattern = RegExp(r'^[A-Za-z0-9._-]{1,200}$');

  static String _defaultRandomId() => const Uuid().v4();

  String? _cachedPathId;
  List<String>? _cachedLegacyPathIds;
  Future<String>? _pendingPathId;

  /// Get this device's S3 path identifier: a random opaque UUID v4.
  ///
  /// Concurrent callers share one in-flight generation. Existing objects
  /// under legacy prefixes remain readable because cloud listing scans every
  /// prefix under `enpix/` and upload dedupe checks [getLegacyDevicePathIds].
  Future<String> getDevicePathId() {
    final cached = _cachedPathId;
    if (cached != null) return Future<String>.value(cached);
    final pending = _pendingPathId;
    if (pending != null) return pending;

    late final Future<String> future;
    future = _loadOrCreatePathId().whenComplete(() {
      if (identical(_pendingPathId, future)) _pendingPathId = null;
    });
    _pendingPathId = future;
    return future;
  }

  Future<String> _loadOrCreatePathId() async {
    final stored = await _storage.read(key: _pathIdKey);
    if (stored != null && _isOpaquePathId(stored)) {
      _cachedPathId = stored;
      return stored;
    }

    final pathId = _generateId().toLowerCase();
    if (!_isOpaquePathId(pathId)) {
      throw StateError('Device path ID generator returned an invalid UUID');
    }

    // Preserve the legacy prefix for upload dedupe, then remove the
    // human-readable device-key entries.
    final legacy = await _storage.read(key: _legacyPathIdKey);
    if (legacy != null && _isLegacyPathId(legacy) && legacy != pathId) {
      await _appendLegacyPathId(legacy);
    }
    await _storage.write(key: _pathIdKey, value: pathId);
    await _deleteBestEffort(_legacyPathIdKey);
    await _deleteBestEffort(_legacyNameKey);

    _cachedPathId = pathId;
    _log.info('Random device path ID generated');
    return pathId;
  }

  /// Historical device path prefixes that may still contain old objects.
  Future<List<String>> getLegacyDevicePathIds() async {
    final cached = _cachedLegacyPathIds;
    if (cached != null) return List<String>.unmodifiable(cached);
    try {
      final stored = await _storage.read(key: _legacyPathIdsKey);
      final ids = _parseLegacyPathIds(stored);
      _cachedLegacyPathIds = ids;
      return List<String>.unmodifiable(ids);
    } on Exception catch (e) {
      _log.warning('Failed to read legacy device path IDs: $e');
      return const <String>[];
    }
  }

  Future<void> _appendLegacyPathId(String id) async {
    final stored = await _storage.read(key: _legacyPathIdsKey);
    final ids = _parseLegacyPathIds(stored);
    if (!ids.contains(id)) {
      ids.add(id);
      await _storage.write(key: _legacyPathIdsKey, value: jsonEncode(ids));
    }
    _cachedLegacyPathIds = ids;
  }

  Future<void> _deleteBestEffort(String key) async {
    try {
      await _storage.delete(key: key);
    } on Exception catch (e) {
      _log.warning('Failed to delete legacy storage key $key: $e');
    }
  }

  static List<String> _parseLegacyPathIds(String? stored) {
    if (stored == null || stored.isEmpty) return <String>[];
    try {
      final decoded = jsonDecode(stored);
      if (decoded is! List) return <String>[];
      return <String>[
        for (final item in decoded)
          if (item is String && _isLegacyPathId(item)) item,
      ];
    } on FormatException catch (e) {
      // Corrupted legacy list is ignored rather than breaking backups.
      Logger('DeviceService').warning('Ignoring corrupt legacy path IDs: $e');
      return <String>[];
    }
  }

  static bool _isOpaquePathId(String value) => _uuidV4Pattern.hasMatch(value);

  static bool _isLegacyPathId(String value) =>
      _legacyPathIdPattern.hasMatch(value) &&
      value != '.' &&
      value != '..' &&
      !value.contains('..');
}
