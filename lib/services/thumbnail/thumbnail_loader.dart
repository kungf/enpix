import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Bounded-concurrency, LRU-cached thumbnail loader.
///
/// Generic over the cache key so it can serve both local (asset id) and cloud
/// (S3 key) thumbnails. Callers supply the fetch logic per [load] call:
///
/// - Concurrency capped at [maxConcurrent] (default 6) so scrolling a large
///   gallery does not fan out into hundreds of parallel platform/network calls.
/// - LRU cache capped at [maxCache] entries (default 300); the least recently
///   accessed entry is evicted when the cap is exceeded.
/// - Dispose-safe: results live only in memory; nothing is written to disk.
class ThumbnailLoader<K> {
  final int maxConcurrent;
  final int _maxCache;

  ThumbnailLoader({this.maxConcurrent = 6, int maxCache = 300})
      : _maxCache = maxCache;

  final LinkedHashMap<K, Uint8List> _cache = LinkedHashMap();
  final Map<K, Future<Uint8List?>> _inFlight = {};
  final List<_Job<K>> _queue = [];
  int _running = 0;
  int _generation = 0;

  /// Drops every in-memory entry and invalidates fetches started earlier so
  /// a result from a locked session cannot repopulate the cache. New callers
  /// start fresh fetches instead of joining pre-clear in-flight work.
  void clear() {
    _cache.clear();
    _inFlight.clear();
    _generation++;
  }

  /// Returns the cached thumbnail for [key] if present, otherwise invokes
  /// [fetcher] (subject to the concurrency limit) and caches a non-null
  /// result. Concurrent callers for the same [key] share one in-flight fetch.
  Future<Uint8List?> load(K key, Future<Uint8List?> Function() fetcher) async {
    final cached = _cache.remove(key);
    if (cached != null) {
      // Re-insert at the MRU end (LinkedHashMap preserves insertion order).
      _cache[key] = cached;
      return cached;
    }
    final inFlight = _inFlight[key];
    if (inFlight != null) return inFlight;

    final completer = Completer<Uint8List?>();
    final future = completer.future;
    _inFlight[key] = future;
    _enqueue(_Job(key, fetcher, completer, future, _generation));
    return future;
  }

  void _enqueue(_Job<K> job) {
    _queue.add(job);
    _pump();
  }

  void _pump() {
    while (_running < maxConcurrent && _queue.isNotEmpty) {
      final job = _queue.removeAt(0);
      _running++;
      _execute(job);
    }
  }

  Future<void> _execute(_Job<K> job) async {
    Uint8List? result;
    try {
      result = await job.fetcher();
    } catch (_) {
      result = null;
    }
    _running--;
    // Only detach our own entry; a clear() may have replaced it with a newer
    // in-flight fetch for the same key.
    if (identical(_inFlight[job.key], job.future)) {
      unawaited(_inFlight.remove(job.key));
    }
    if (result != null && job.generation == _generation) {
      _cache[job.key] = result;
      while (_cache.length > _maxCache) {
        _cache.remove(_cache.keys.first);
      }
    }
    if (!job.completer.isCompleted) {
      job.completer.complete(result);
    }
    _pump();
  }
}

class _Job<K> {
  final K key;
  final Future<Uint8List?> Function() fetcher;
  final Completer<Uint8List?> completer;
  final Future<Uint8List?> future;
  final int generation;

  _Job(this.key, this.fetcher, this.completer, this.future, this.generation);
}

/// Throttled LRU cache for local asset thumbnails (key = asset id).
final localThumbnailLoaderProvider =
    Provider<ThumbnailLoader<String>>((ref) => ThumbnailLoader<String>());

/// Throttled LRU cache for cloud thumbnails (key = content hash).
final cloudThumbnailLoaderProvider =
    Provider<ThumbnailLoader<String>>((ref) => ThumbnailLoader<String>());
