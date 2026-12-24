import 'dart:typed_data';

import 'thumbnail_record.dart';

/// Persistent cache for decrypted cloud thumbnails, keyed by content hash.
///
/// The interface is pure Dart so [CloudMediaRepository] can depend on it
/// without pulling in Flutter or path_provider.
abstract interface class ThumbnailStore {
  /// Returns the cached JPEG for [fileId], or null on a miss.
  Future<Uint8List?> load(String fileId);

  /// Stores [jpeg] and merges [record] into the metadata index.
  Future<void> save(ThumbnailRecord record, Uint8List jpeg);

  /// Removes one entry (idempotent).
  Future<void> delete(String fileId);

  /// Removes every entry (idempotent).
  Future<void> clear();

  /// Every cached record, for listing without contacting S3.
  Future<List<ThumbnailRecord>> records();

  /// Total size of cached thumbnails in bytes.
  Future<int> sizeInBytes();

  /// Persists any pending metadata updates.
  Future<void> flush();
}
