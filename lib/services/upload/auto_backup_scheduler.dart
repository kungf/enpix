import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import '../settings/upload_settings.dart';
import '../storage/s3_config_service.dart';
import 'photo_library_observer.dart';

enum AutoBackupStatus { disabled, idle, running, waiting }

@immutable
class AutoBackupState {
  const AutoBackupState({
    this.status = AutoBackupStatus.disabled,
    this.waitingForWifi = false,
    this.waitingForCharging = false,
  });

  final AutoBackupStatus status;
  final bool waitingForWifi;
  final bool waitingForCharging;

  bool get isWaiting => status == AutoBackupStatus.waiting;
  bool get isRunning => status == AutoBackupStatus.running;
  bool get isEnabled => status != AutoBackupStatus.disabled;

  /// User-facing reason when auto backup is paused by conditions.
  String? get waitingReason {
    if (!isWaiting) return null;
    if (waitingForWifi && waitingForCharging) return '等待 Wi-Fi 和充电';
    if (waitingForWifi) return '等待 Wi-Fi';
    if (waitingForCharging) return '等待充电';
    return null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AutoBackupState &&
          status == other.status &&
          waitingForWifi == other.waitingForWifi &&
          waitingForCharging == other.waitingForCharging;

  @override
  int get hashCode => Object.hash(status, waitingForWifi, waitingForCharging);
}

/// Decides when to run an incremental backup automatically.
///
/// Evaluates on app resume, photo-library changes (debounced), and explicit
/// [evaluate] calls (settings/session/provider listeners). Only runs while
/// the app is foregrounded with an active encryption session, configured S3,
/// and the user's auto-backup + Wi-Fi/charging conditions satisfied.
class AutoBackupScheduler extends StateNotifier<AutoBackupState>
    with WidgetsBindingObserver {
  AutoBackupScheduler({
    required UploadSettings Function() readSettings,
    required Future<S3ConfigResult> Function() ensureConfigured,
    required bool Function() isSessionActive,
    required Future<bool> Function() isNetworkAllowed,
    required Future<bool> Function() isCharging,
    required bool Function() isBackupRunning,
    required Future<void> Function() startBackup,
    required PhotoLibraryObserver photoObserver,
    Future<void> Function()? awaitSettingsReady,
    VoidCallback? stopBackup,
    this.photoDebounce = const Duration(seconds: 2),
    this.waitingRecheckInterval = const Duration(seconds: 30),
  })  : _readSettings = readSettings,
        _ensureConfigured = ensureConfigured,
        _isSessionActive = isSessionActive,
        _isNetworkAllowed = isNetworkAllowed,
        _isCharging = isCharging,
        _isBackupRunning = isBackupRunning,
        _startBackup = startBackup,
        _photoObserver = photoObserver,
        _awaitSettingsReady = awaitSettingsReady,
        _stopBackup = stopBackup,
        super(const AutoBackupState());

  static final Logger _log = Logger('AutoBackupScheduler');

  final UploadSettings Function() _readSettings;
  final Future<S3ConfigResult> Function() _ensureConfigured;
  final bool Function() _isSessionActive;
  final Future<bool> Function() _isNetworkAllowed;
  final Future<bool> Function() _isCharging;
  final bool Function() _isBackupRunning;
  final Future<void> Function() _startBackup;
  final PhotoLibraryObserver _photoObserver;
  final Future<void> Function()? _awaitSettingsReady;
  final VoidCallback? _stopBackup;
  final Duration photoDebounce;
  final Duration? waitingRecheckInterval;

  WidgetsBinding? _binding;
  bool _attached = false;
  bool _foreground = true;
  bool _disposed = false;
  bool _evaluating = false;
  bool _pendingEvaluation = false;
  bool _autoBackupRunning = false;
  Timer? _recheckTimer;
  Timer? _photoDebounceTimer;

  bool get _isActive => _attached && _foreground && !_disposed;

  /// Registers lifecycle + photo-library listeners. Call from MainScreen.
  void attach(WidgetsBinding binding) {
    if (_attached || _disposed) return;
    _binding = binding;
    _attached = true;
    _foreground = true;
    binding.addObserver(this);
    unawaited(_startObserver());
    unawaited(evaluate());
  }

  /// Stops listeners and pending timers.
  void detach(WidgetsBinding binding) {
    if (!_attached) return;
    _attached = false;
    _foreground = false;
    binding.removeObserver(this);
    _cancelTimers();
    unawaited(_stopObserver());
  }

  Future<void> _startObserver() async {
    try {
      await _photoObserver.start(_onPhotosChanged);
    } on Exception catch (e) {
      _log.warning('Photo library observer start failed: $e');
    }
  }

  Future<void> _stopObserver() async {
    try {
      await _photoObserver.stop();
    } on Exception catch (e) {
      _log.warning('Photo library observer stop failed: $e');
    }
  }

  void _onPhotosChanged() {
    if (!_attached || !_foreground || _disposed) return;
    _photoDebounceTimer?.cancel();
    if (photoDebounce <= Duration.zero) {
      unawaited(evaluate());
      return;
    }
    _photoDebounceTimer = Timer(photoDebounce, () {
      _photoDebounceTimer = null;
      if (_attached && _foreground && !_disposed) {
        unawaited(evaluate());
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    switch (state) {
      case AppLifecycleState.resumed:
        if (!_attached) return;
        _foreground = true;
        unawaited(evaluate());
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _foreground = false;
        _cancelRecheckTimer();
    }
  }

  /// Called when the shared backup task finishes.
  ///
  /// A completed external backup (e.g. the first-run backup) refreshes our
  /// state; a manual stop only clears the running flag so we never restart
  /// the backup the user just stopped.
  void onBackupFinished({required bool completed}) {
    if (_disposed) return;
    if (!completed) {
      // A manual stop must win over any evaluation queued while the
      // backup was running — otherwise the backup restarts immediately.
      _pendingEvaluation = false;
      if (state.status == AutoBackupStatus.running) {
        _emit(const AutoBackupState(status: AutoBackupStatus.idle));
      }
      return;
    }
    if (_evaluating || !_isActive) return;
    unawaited(evaluate());
  }

  /// Runs one eligibility check and starts an incremental backup when ready.
  Future<void> evaluate() async {
    if (!_isActive) return;
    if (_autoBackupRunning && !_readSettings().autoBackupEnabled) {
      _log.info('Auto backup disabled — stopping the running backup');
      _stopBackup?.call();
    }
    if (_evaluating) {
      _pendingEvaluation = true;
      return;
    }
    _evaluating = true;
    try {
      await _evaluateOnce();
    } catch (e, st) {
      _log.warning('Auto backup evaluation failed: $e', e, st);
      if (_isActive) {
        if (state.status == AutoBackupStatus.waiting) {
          _armRecheckTimer();
        } else {
          _emit(const AutoBackupState(status: AutoBackupStatus.idle));
        }
      }
    } finally {
      _evaluating = false;
      if (_pendingEvaluation && !_disposed) {
        _pendingEvaluation = false;
        unawaited(evaluate());
      }
    }
  }

  Future<void> _evaluateOnce() async {
    final awaitSettingsReady = _awaitSettingsReady;
    if (awaitSettingsReady != null) {
      await awaitSettingsReady();
      if (!_isActive) return;
    }
    final settings = _readSettings();
    if (!settings.autoBackupEnabled) {
      _emit(const AutoBackupState(status: AutoBackupStatus.disabled));
      return;
    }
    if (_isBackupRunning()) {
      _emit(const AutoBackupState(status: AutoBackupStatus.running));
      return;
    }
    if (!_isSessionActive()) {
      _emit(const AutoBackupState(status: AutoBackupStatus.idle));
      return;
    }
    final config = await _ensureConfigured();
    if (!_isActive) return;
    if (config != S3ConfigResult.configured) {
      _emit(const AutoBackupState(status: AutoBackupStatus.idle));
      return;
    }
    final chargingOk = !settings.chargeOnly || await _isCharging();
    if (!_isActive) return;
    final wifiOk = await _isNetworkAllowed();
    if (!_isActive) return;
    if (!chargingOk || !wifiOk) {
      _log.info('Auto backup waiting: wifiOk=$wifiOk chargingOk=$chargingOk');
      _emit(
        AutoBackupState(
          status: AutoBackupStatus.waiting,
          waitingForWifi: !wifiOk,
          waitingForCharging: !chargingOk,
        ),
      );
      return;
    }
    // Re-check synchronous gates right before starting: settings may have
    // changed or the session may have locked during the awaits above.
    final latest = _readSettings();
    if (!_isActive ||
        !_isSessionActive() ||
        _isBackupRunning() ||
        !latest.autoBackupEnabled ||
        latest.chargeOnly != settings.chargeOnly ||
        latest.wifiOnly != settings.wifiOnly) {
      if (_isActive) _pendingEvaluation = true;
      return;
    }
    _log.info('Auto backup conditions met — starting incremental backup');
    _emit(const AutoBackupState(status: AutoBackupStatus.running));
    _autoBackupRunning = true;
    try {
      await _startBackup();
    } catch (e, st) {
      _log.warning('Auto backup failed: $e', e, st);
    } finally {
      _autoBackupRunning = false;
    }
    if (_disposed) return;
    _emit(
      AutoBackupState(
        status: _readSettings().autoBackupEnabled
            ? AutoBackupStatus.idle
            : AutoBackupStatus.disabled,
      ),
    );
  }

  void _emit(AutoBackupState next) {
    if (_disposed) return;
    if (next.status == AutoBackupStatus.waiting) {
      _armRecheckTimer();
    } else {
      _cancelRecheckTimer();
    }
    if (state != next) state = next;
  }

  void _armRecheckTimer() {
    final interval = waitingRecheckInterval;
    if (interval == null || _recheckTimer != null) return;
    _recheckTimer = Timer(interval, () {
      _recheckTimer = null;
      if (_attached && _foreground && !_disposed) {
        unawaited(evaluate());
      }
    });
  }

  void _cancelRecheckTimer() {
    _recheckTimer?.cancel();
    _recheckTimer = null;
  }

  void _cancelTimers() {
    _cancelRecheckTimer();
    _photoDebounceTimer?.cancel();
    _photoDebounceTimer = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _attached = false;
    _foreground = false;
    _cancelTimers();
    _binding?.removeObserver(this);
    _binding = null;
    unawaited(_stopObserver());
    super.dispose();
  }
}
