import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:photo_manager/photo_manager.dart';

/// Observes photo-library changes (new/updated/deleted assets).
abstract interface class PhotoLibraryObserver {
  /// Starts delivering [onChanged] callbacks for asset changes.
  Future<void> start(VoidCallback onChanged);

  /// Stops delivering callbacks and releases platform resources.
  Future<void> stop();
}

/// Production observer backed by `photo_manager` change notifications.
///
/// Failures are non-fatal: an unsupported platform or missing handler just
/// disables listening, leaving lifecycle-resume triggers in place.
class PhotoManagerLibraryObserver implements PhotoLibraryObserver {
  static final Logger _log = Logger('PhotoManagerLibraryObserver');

  Future<void> _tail = Future<void>.value();
  ValueChanged<MethodCall>? _callback;

  @override
  Future<void> start(VoidCallback onChanged) {
    return _enqueue(() => _startNow(onChanged));
  }

  @override
  Future<void> stop() {
    return _enqueue(_stopNow);
  }

  /// Serializes lifecycle calls so a rapid stop→start or start→stop cannot
  /// interleave native notify enable/disable calls.
  Future<void> _enqueue(Future<void> Function() action) {
    final next = _tail.then((_) => action(), onError: (Object _) => action());
    _tail = next.catchError((Object _) {});
    return next;
  }

  Future<void> _startNow(VoidCallback onChanged) async {
    await _stopNow();
    void callback(MethodCall _) => onChanged();
    _callback = callback;
    PhotoManager.addChangeCallback(callback);
    try {
      await PhotoManager.startChangeNotify();
    } on Exception catch (e) {
      _log.warning('Photo change notifications unavailable: $e');
      PhotoManager.removeChangeCallback(callback);
      _callback = null;
    }
  }

  Future<void> _stopNow() async {
    final callback = _callback;
    if (callback == null) return;
    _callback = null;
    PhotoManager.removeChangeCallback(callback);
    try {
      await PhotoManager.stopChangeNotify();
    } on Exception catch (e) {
      _log.warning('Stopping photo change notifications failed: $e');
    }
  }
}
