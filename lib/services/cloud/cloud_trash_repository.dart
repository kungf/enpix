import 'package:dio/dio.dart';
import 'package:logging/logging.dart';

import 'package:enpix/core/errors/storage_exception.dart';
import 'package:enpix/core/utils/retry.dart';
import 'package:enpix/services/storage/s3_service.dart';

import 'cloud_media.dart';
import 'cloud_trash.dart';

/// Seam for recycle-bin listing, restore, and expiry cleanup.
abstract interface class CloudTrashGateway {
  Future<List<TrashedCloudMedia>> listTrash();
  Future<CloudRestoreReport> restoreAll(Iterable<TrashedCloudMedia> items);
  Future<CloudPurgeReport> purgeExpired({
    DateTime? now,
    Duration retention,
    Future<void> Function(String fileId)? onBeforeDelete,
  });
}

/// Moves cloud objects between active keys and the Enpix trash namespace
/// using verified server-side copy + delete, and purges expired trash items.
class CloudTrashRepository implements CloudTrashGateway {
  CloudTrashRepository({
    required S3Service s3,
    Future<bool> Function()? ensureConfigured,
    int maxAttempts = 3,
    Future<void> Function(Duration delay)? sleep,
  })  : _s3 = s3,
        _ensureConfigured = ensureConfigured,
        _maxAttempts = maxAttempts,
        _sleep = sleep ?? _defaultSleep;

  final Logger _log = Logger('CloudTrashRepository');
  final S3Service _s3;
  final Future<bool> Function()? _ensureConfigured;
  final int _maxAttempts;
  final Future<void> Function(Duration delay) _sleep;

  /// Copies [fromKey] to [toKey], verifies the copy, then deletes the source.
  /// Returns false only when the source genuinely does not exist (404).
  Future<bool> moveObject(String fromKey, String toKey) async {
    final sourceHead = await _headOrNull(fromKey);
    if (sourceHead == null) return false;
    try {
      await _copyVerified(fromKey, toKey, sourceHead: sourceHead);
    } on Exception {
      try {
        if (await _headOrNull(toKey) != null) {
          await _deleteStrict(toKey);
        }
      } on Exception catch (cleanup) {
        _log.warning('Failed to roll back copy $toKey: $cleanup');
      }
      rethrow;
    }
    try {
      await _deleteStrict(fromKey);
    } on Exception {
      try {
        await _deleteStrict(toKey);
      } on Exception catch (cleanup) {
        _log.warning('Failed to roll back copy $toKey: $cleanup');
      }
      rethrow;
    }
    return true;
  }

  /// Atomically-ish moves a whole media item (original + thumbnail, plus the
  /// optional preview) into trash. Copies are verified before any active
  /// source is deleted; failures roll back both trash and active copies.
  Future<void> trashMedia(
    CloudMedia media, {
    required bool includePreview,
  }) async {
    final originalKey = media.originalKey;
    final thumbnailKey = media.thumbnailKey;
    final previewKey = includePreview ? media.previewKey : null;
    final trashOriginalKey = trashKeyFor(originalKey);
    final trashThumbnailKey = trashKeyFor(thumbnailKey);
    final trashPreviewKey = previewKey == null ? null : trashKeyFor(previewKey);

    final originalHead = await _headOrNull(originalKey);
    if (originalHead == null) {
      throw const StorageException(message: '云端原文件不存在');
    }
    final thumbnailHead = await _headOrNull(thumbnailKey);
    if (thumbnailHead == null) {
      throw const StorageException(message: '云端缩略图不存在');
    }
    S3ObjectHead? previewHead;
    if (previewKey != null) {
      try {
        previewHead = await _headOrNull(previewKey);
      } on Exception catch (e) {
        _log.warning(
          'Preview check failed, skipping preview: $previewKey — $e',
        );
      }
    }

    final copies = <({String from, String to})>[];
    try {
      await _copyVerified(
        originalKey,
        trashOriginalKey,
        sourceHead: originalHead,
      );
      copies.add((from: originalKey, to: trashOriginalKey));
      await _copyVerified(
        thumbnailKey,
        trashThumbnailKey,
        sourceHead: thumbnailHead,
      );
      copies.add((from: thumbnailKey, to: trashThumbnailKey));
      if (previewKey != null &&
          trashPreviewKey != null &&
          previewHead != null) {
        try {
          await _copyVerified(
            previewKey,
            trashPreviewKey,
            sourceHead: previewHead,
          );
          copies.add((from: previewKey, to: trashPreviewKey));
        } on Exception catch (e) {
          _log.warning('Preview trash copy failed (left active): $e');
        }
      }
    } on Exception {
      for (final copy in copies) {
        try {
          await _deleteStrict(copy.to);
        } on Exception catch (cleanup) {
          _log.warning('Trash copy rollback failed for ${copy.to}: $cleanup');
        }
      }
      rethrow;
    }

    final previewCopied =
        previewKey != null && copies.any((copy) => copy.from == previewKey);
    final previewActiveKey = previewCopied ? previewKey : null;
    final deletedActive = <String>[];
    try {
      if (previewActiveKey != null) {
        if (await _deleteStrict(previewActiveKey)) {
          deletedActive.add(previewActiveKey);
        }
      }
      if (await _deleteStrict(thumbnailKey)) deletedActive.add(thumbnailKey);
      if (await _deleteStrict(originalKey)) deletedActive.add(originalKey);
    } on Exception {
      var rollbackOk = true;
      for (final activeKey in deletedActive) {
        try {
          await _copyVerified(trashKeyFor(activeKey), activeKey);
        } on Exception catch (rollback) {
          rollbackOk = false;
          _log.warning('Active rollback failed for $activeKey: $rollback');
        }
      }
      if (rollbackOk) {
        for (final copy in copies) {
          try {
            await _deleteStrict(copy.to);
          } on Exception catch (cleanup) {
            _log.warning('Trash copy rollback failed for ${copy.to}: $cleanup');
          }
        }
      }
      rethrow;
    }
  }

  @override
  Future<List<TrashedCloudMedia>> listTrash() async {
    await _ensureReady();
    final objects = await _withRetry(() => _s3.listObjects(kTrashPrefix));
    return TrashedCloudMedia.listFromObjects(objects);
  }

  @override
  Future<CloudRestoreReport> restoreAll(
    Iterable<TrashedCloudMedia> items,
  ) async {
    await _ensureReady();
    var restored = 0;
    final failures = <CloudRestoreFailure>[];
    final restoredFileIds = <String>[];
    for (final item in items) {
      try {
        await _restoreItem(item);
        restored++;
        restoredFileIds.add(item.fileId);
      } on Exception catch (e) {
        _log.warning('Restore failed for ${item.media.originalKey}: $e');
        failures.add(CloudRestoreFailure(media: item, error: e));
      }
    }
    _log.info('Restored $restored trash items, ${failures.length} failed');
    return CloudRestoreReport(
      restored: restored,
      failures: List<CloudRestoreFailure>.unmodifiable(failures),
      restoredFileIds: List<String>.unmodifiable(restoredFileIds),
    );
  }

  Future<void> _restoreItem(TrashedCloudMedia item) async {
    final required = <({String trash, String active, String label})>[
      (
        trash: item.trashOriginalKey,
        active: item.media.originalKey,
        label: '原文件',
      ),
      (
        trash: item.trashThumbnailKey,
        active: item.media.thumbnailKey,
        label: '缩略图',
      ),
    ];
    final previewKey = item.media.previewKey;
    final trashPreviewKey = item.trashPreviewKey;

    final createdActive = <String>[];
    final trashToDelete = <String>[];
    try {
      for (final op in required) {
        final trashHead = await _headOrNull(op.trash);
        final activeHead = await _headOrNull(op.active);
        if (trashHead != null) {
          if (activeHead == null) {
            await _copyVerified(op.trash, op.active, sourceHead: trashHead);
            createdActive.add(op.active);
          }
          trashToDelete.add(op.trash);
        } else if (activeHead == null) {
          throw StorageException(message: '回收站中的${op.label}不存在');
        }
      }

      if (previewKey != null && trashPreviewKey != null) {
        try {
          final trashHead = await _headOrNull(trashPreviewKey);
          final activeHead = await _headOrNull(previewKey);
          if (trashHead != null) {
            if (activeHead == null) {
              await _copyVerified(
                trashPreviewKey,
                previewKey,
                sourceHead: trashHead,
              );
              createdActive.add(previewKey);
            }
            trashToDelete.add(trashPreviewKey);
          }
        } on Exception catch (e) {
          _log.warning(
            'Preview restore skipped for ${item.media.originalKey}: $e',
          );
        }
      }
    } on Exception {
      for (final key in createdActive.reversed) {
        try {
          await _deleteStrict(key);
        } on Exception catch (cleanup) {
          _log.warning('Restore rollback failed for $key: $cleanup');
        }
      }
      rethrow;
    }

    // Required active copies exist. Cleanup failures are logged and left for a
    // later idempotent restore or purge; the restored item stays usable.
    for (final key in trashToDelete) {
      try {
        await _deleteStrict(key);
      } on Exception catch (e) {
        _log.warning('Trash cleanup after restore failed for $key: $e');
      }
    }
  }

  @override
  Future<CloudPurgeReport> purgeExpired({
    DateTime? now,
    Duration retention = kTrashRetention,
    Future<void> Function(String fileId)? onBeforeDelete,
  }) async {
    await _ensureReady();
    final objects = await _withRetry(() => _s3.listObjects(kTrashPrefix));
    final items = TrashedCloudMedia.listFromObjects(objects);
    final effectiveNow = (now ?? _s3.lastServerTime ?? DateTime.now()).toUtc();
    var purged = 0;
    final fileIds = <String>{};
    final remainingFileIds = <String>{};
    final failures = <CloudTrashFailure>[];

    for (final item in items) {
      final bool activeOriginalExists;
      try {
        activeOriginalExists =
            await _headOrNull(item.media.originalKey) != null;
      } on Exception catch (e) {
        failures.add(CloudTrashFailure(key: item.media.originalKey, error: e));
        continue;
      }

      if (item.deletedAt.add(retention).isAfter(effectiveNow)) {
        if (!activeOriginalExists) remainingFileIds.add(item.fileId);
        continue;
      }

      if (onBeforeDelete != null) {
        try {
          await onBeforeDelete(item.fileId);
        } on Exception catch (e) {
          _log.warning('Trash tracker cleanup failed for ${item.fileId}: $e');
          failures.add(
            CloudTrashFailure(key: item.media.originalKey, error: e),
          );
          if (!activeOriginalExists) remainingFileIds.add(item.fileId);
          continue;
        }
      }

      var itemFailed = false;
      for (final key in item.trashedKeys) {
        try {
          if (await _deleteStrict(key)) purged++;
        } on Exception catch (e) {
          _log.warning('Trash purge failed for $key: $e');
          itemFailed = true;
          failures.add(CloudTrashFailure(key: key, error: e));
        }
      }
      if (itemFailed) {
        if (!activeOriginalExists) remainingFileIds.add(item.fileId);
      } else if (!activeOriginalExists) {
        fileIds.add(item.fileId);
      }
    }

    _log.info('Purged $purged expired trash objects');
    return CloudPurgeReport(
      purged: purged,
      fileIds: List<String>.unmodifiable(fileIds.toList()..sort()),
      remainingFileIds: List<String>.unmodifiable(
        remainingFileIds.toList()..sort(),
      ),
      failures: List<CloudTrashFailure>.unmodifiable(failures),
    );
  }

  Future<void> _ensureReady() async {
    final ensure = _ensureConfigured;
    if (ensure == null) return;
    if (!await ensure()) {
      throw const StorageNotConfiguredException(message: '尚未配置 S3 存储');
    }
  }

  Future<void> _copyVerified(
    String sourceKey,
    String destinationKey, {
    S3ObjectHead? sourceHead,
  }) async {
    final source = sourceHead ?? await _headOrNull(sourceKey);
    if (source == null) {
      throw StorageException(message: '源文件不存在: $sourceKey');
    }
    await _withRetry(() => _s3.copyObject(sourceKey, destinationKey));
    final destination = await _headOrNull(destinationKey);
    if (destination == null) {
      throw StorageException(message: '复制后未找到目标对象: $destinationKey');
    }
    final sourceLength = source.contentLength;
    final destinationLength = destination.contentLength;
    if (sourceLength != null &&
        destinationLength != null &&
        sourceLength != destinationLength) {
      throw StorageException(
        message: '复制内容长度不一致: $sourceKey -> $destinationKey',
      );
    }
    for (final entry in source.metadata.entries) {
      if (destination.metadata[entry.key] != entry.value) {
        throw StorageException(
          message: '复制元数据不一致: ${entry.key} ($sourceKey -> $destinationKey)',
        );
      }
    }
  }

  Future<S3ObjectHead?> _headOrNull(String key) async {
    try {
      return await _withRetry(() => _s3.headObjectInfo(key));
    } on StorageException catch (e) {
      if (_httpStatus(e.cause) == 404) return null;
      rethrow;
    }
  }

  /// Deletes [key], treating only 404 as already absent. Returns true when the
  /// delete request succeeded, false when the object was missing.
  Future<bool> _deleteStrict(String key) async {
    try {
      await _withRetry(() => _s3.deleteObject(key));
      return true;
    } on StorageException catch (e) {
      if (_httpStatus(e.cause) == 404) return false;
      rethrow;
    }
  }

  Future<T> _withRetry<T>(Future<T> Function() operation) => withRetry(
        operation,
        isRetryable: S3Service.isRetryable,
        maxAttempts: _maxAttempts,
        sleep: _sleep,
      );

  static int? _httpStatus(Object? error) {
    if (error is DioException) return error.response?.statusCode;
    if (error is StorageException) return _httpStatus(error.cause);
    return null;
  }

  static Future<void> _defaultSleep(Duration delay) =>
      Future<void>.delayed(delay);
}
