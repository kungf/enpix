import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'core/constants/app_constants.dart';
import 'core/theme/app_theme.dart';
import 'presentation/screens/settings/settings_screen.dart';
import 'presentation/screens/local_gallery/local_gallery_screen.dart';
import 'presentation/screens/cloud_gallery/cloud_gallery_screen.dart';
import 'presentation/screens/overview/overview_screen.dart';
import 'presentation/screens/onboarding/onboarding_screen.dart';
import 'presentation/shared/widgets/enpix_progress.dart';
import 'services/background/backup_keepalive.dart';
import 'services/cloud/cloud_providers.dart';
import 'services/crypto/keystore_sync.dart';
import 'services/providers.dart';
import 'services/session/session_lock.dart';
import 'services/storage/s3_config_service.dart';
import 'services/upload/auto_backup_providers.dart';
import 'services/upload/auto_backup_scheduler.dart';

/// Root widget of the Enpix app.
///
/// Design decisions:
/// - iOS 18-style light theme
/// - 4-tab navigation: Local / Cloud / Overview / Settings
/// - IndexedStack preserves tab state across switches
class EnpixApp extends StatelessWidget {
  const EnpixApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Enpix',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      darkTheme: AppTheme.darkTheme,
      themeMode: ThemeMode.system,
      initialRoute: '/',
      routes: {
        '/': (_) => const RootGate(),
      },
    );
  }
}

/// Shows the first-run onboarding wizard until it has been completed, then
/// the main tabs.
class RootGate extends ConsumerStatefulWidget {
  const RootGate({super.key, this.mainBuilder});

  /// Overridable in tests; defaults to [MainScreen].
  final WidgetBuilder? mainBuilder;

  @override
  ConsumerState<RootGate> createState() => _RootGateState();
}

class _RootGateState extends ConsumerState<RootGate> {
  final _log = Logger('RootGate');
  late final SessionLock _sessionLock;
  bool? _completed;
  bool _loadFailed = false;

  @override
  void initState() {
    super.initState();
    // The session can be created during onboarding (step 3) before MainScreen
    // mounts, so the background lock observer lives at the app root.
    _sessionLock = SessionLock(
      credentialService: ref.read(credentialServiceProvider),
      onSessionLocked: _handleSessionLocked,
      onResumeAfterLock: _tryAutoUnlock,
      isBusy: () => ref.read(backupManagerProvider).isRunning,
    );
    _sessionLock.attach(WidgetsBinding.instance);
    // Sweep any plaintext temp media left by a crash or force-kill.
    unawaited(ref.read(decryptedMediaTempStoreProvider).purgeAll());
    _load();
  }

  @override
  void dispose() {
    _sessionLock.detach(WidgetsBinding.instance);
    super.dispose();
  }

  void _handleSessionLocked() {
    clearCloudSession(ref, message: kCloudSessionLockedMessage);
    ref.read(sessionTickProvider.notifier).state++;
  }

  /// Re-run the unlock path after a background timeout lock.
  Future<void> _tryAutoUnlock() async {
    final cred = ref.read(credentialServiceProvider);
    final unlocked = await cred.autoUnlock();
    if (!mounted || !unlocked) return;
    await cred.enableDeviceUnlockIfNeverConfigured();
    _log.info('KEK session re-unlocked after background lock');
    if (!mounted) return;
    ref.read(sessionTickProvider.notifier).state++;
  }

  Future<void> _load() async {
    if (AppConstants.isIntegrationTest) {
      if (mounted) setState(() => _completed = true);
      return;
    }
    final onboarding = ref.read(onboardingServiceProvider);
    try {
      var completed = await onboarding.isCompleted();
      if (!completed) {
        // Existing installations from before onboarding shipped must not be
        // sent through first-run setup (it could overwrite vault keys).
        final cred = ref.read(credentialServiceProvider);
        if (await cred.hasVaultMaterial()) {
          await onboarding.complete();
          completed = true;
          _log.info('Existing vault detected — skipping onboarding');
        }
      }
      if (!mounted) return;
      setState(() {
        _completed = completed;
        _loadFailed = false;
      });
    } on Exception catch (e) {
      _log.warning('Onboarding state read failed: $e');
      if (!mounted) return;
      setState(() => _loadFailed = true);
    }
  }

  void _finishOnboarding() {
    if (mounted) setState(() => _completed = true);
  }

  @override
  Widget build(BuildContext context) {
    if (_loadFailed) {
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('无法读取应用状态'),
              const SizedBox(height: 12),
              FilledButton(
                key: const Key('rootgate_retry'),
                onPressed: () {
                  setState(() {
                    _loadFailed = false;
                    _completed = null;
                  });
                  _load();
                },
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    final completed = _completed;
    if (completed == null) {
      return const Scaffold(
        body: Center(child: EnpixCircularProgress()),
      );
    }
    if (!completed) {
      return OnboardingScreen(onFinished: _finishOnboarding);
    }
    return widget.mainBuilder?.call(context) ?? const MainScreen();
  }
}

/// Main 3-tab screen with iOS-style navigation.
///
/// Design decisions:
/// - IndexedStack preserves tab state (no rebuild on switch)
/// - Bottom navigation in thumb zone
/// - Consistent SafeArea handling
class MainScreen extends ConsumerStatefulWidget {
  const MainScreen({super.key});

  @override
  ConsumerState<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends ConsumerState<MainScreen> {
  final _log = Logger('MainScreen');
  late final BackupKeepalive _backupKeepalive;
  late final AutoBackupScheduler _autoBackupScheduler;
  int _currentIndex = 0;

  @override
  void initState() {
    super.initState();
    // Keep the process alive while a backup runs so it survives
    // backgrounding (Android foreground service; iOS background task).
    _backupKeepalive = BackupKeepalive(
      platform: MethodChannelKeepalive(),
      onStopBackup: () => ref.read(backupManagerProvider.notifier).stop(),
      graceTimeout: !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
          ? kIOSBackgroundGrace
          : null,
    );
    _backupKeepalive.attach(WidgetsBinding.instance);
    // A backup may already be running when MainScreen mounts (started by
    // onboarding) — seed the keepalive before subscribing to changes.
    _backupKeepalive.onTaskChanged(ref.read(backupManagerProvider));
    ref.listenManual(
      backupManagerProvider,
      (_, next) => _backupKeepalive.onTaskChanged(next),
    );
    // Automatic incremental backups — evaluates on resume, new photos,
    // settings/session changes and backup completion.
    _autoBackupScheduler = ref.read(autoBackupSchedulerProvider.notifier);
    _autoBackupScheduler.attach(WidgetsBinding.instance);
    WidgetsBinding.instance.addPostFrameCallback((_) => _init());
  }

  @override
  void dispose() {
    _autoBackupScheduler.detach(WidgetsBinding.instance);
    _backupKeepalive.detach(WidgetsBinding.instance);
    super.dispose();
  }

  Future<void> _init() async {
    // Auto-unlock KEK session from saved passphrase.
    final credService = ref.read(credentialServiceProvider);
    final unlocked = await credService.autoUnlock();
    if (unlocked) {
      await credService.enableDeviceUnlockIfNeverConfigured();
      _log.info('KEK session auto-unlocked');
      if (mounted) ref.read(sessionTickProvider.notifier).state++;
    }

    await _retryPendingKeystoreSync();

    // Permanently purge cloud recycle-bin items older than 30 days. Skip TTL
    // cleanup if trash reconciliation did not complete so a verified tracker
    // record can never authorize deleting a local copy whose cloud object was
    // already purged.
    var trashCleanupOk = false;
    if (credService.isSessionActive) {
      try {
        final purged =
            await ref.read(cloudTrashMaintenanceProvider).purgeExpired();
        trashCleanupOk = true;
        if (purged > 0) {
          _log.info('Trash cleanup purged $purged objects');
        }
      } catch (e) {
        _log.warning('Trash cleanup error: $e');
      }
    }

    if (!trashCleanupOk) {
      _log.info('Skipping TTL cleanup: trash reconciliation unavailable');
      return;
    }

    // Run TTL cleanup after unlock.
    try {
      final deleted = await ref.read(ttlEngineProvider).run();
      if (deleted > 0) {
        _log.info('TTL cleaned up $deleted photos');
      }
    } catch (e) {
      _log.warning('TTL engine error: $e');
    }
  }

  /// Retry a keystore upload that failed or was interrupted earlier.
  Future<void> _retryPendingKeystoreSync() async {
    final cred = ref.read(credentialServiceProvider);
    if (!cred.isSessionActive) return;
    if (!await cred.isKeystoreSyncPending()) return;
    if (!mounted) return;
    try {
      final result =
          await ref.read(s3ConfigServiceProvider).ensureConfigured(force: true);
      if (result != S3ConfigResult.configured || !mounted) return;
      await syncKeystoreToS3(
        cred: cred,
        s3: ref.read(s3ServiceProvider),
        verifyRemoteIdentity: true,
      );
      _log.info('Pending keystore sync completed');
    } on StateError catch (e) {
      _log.warning('Pending keystore sync skipped: ${e.message}');
    } on Exception catch (e) {
      _log.warning('Pending keystore sync failed: $e');
    }
  }

  bool get _supportsPhotos =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  /// Index of the Settings tab (shifts when the Photos tab is hidden on
  /// desktop/web).
  int get _settingsTabIndex => _supportsPhotos ? 3 : 2;

  /// Index of the Cloud tab (shifts when the Photos tab is hidden).
  int get _cloudTabIndex => _supportsPhotos ? 1 : 0;

  void _openSettings() {
    ref.read(settingsVisibleTickProvider.notifier).state++;
    setState(() => _currentIndex = _settingsTabIndex);
  }

  List<Widget> get _screens {
    return <Widget>[
      if (_supportsPhotos)
        LocalGalleryScreen(
          onNavigateToSettings: _openSettings,
          isActive: _currentIndex == 0,
        ),
      CloudGalleryScreen(
        onNavigateToSettings: _openSettings,
        isActive: _currentIndex == _cloudTabIndex,
      ),
      OverviewScreen(onNavigateToSettings: _openSettings),
      const SettingsScreen(),
    ];
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(index: _currentIndex, children: _screens),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _currentIndex,
        onDestinationSelected: (i) {
          if (i == _settingsTabIndex) {
            ref.read(settingsVisibleTickProvider.notifier).state++;
          }
          setState(() => _currentIndex = i);
        },
        destinations: [
          if (_supportsPhotos)
            const NavigationDestination(
              icon: Icon(Icons.photo_library_outlined),
              selectedIcon: Icon(Icons.photo_library_rounded),
              label: '照片',
            ),
          const NavigationDestination(
            icon: Icon(Icons.cloud_outlined),
            selectedIcon: Icon(Icons.cloud_rounded),
            label: '云端',
          ),
          const NavigationDestination(
            icon: Icon(Icons.bar_chart_outlined),
            selectedIcon: Icon(Icons.bar_chart_rounded),
            label: '概览',
          ),
          const NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings_rounded),
            label: '设置',
          ),
        ],
      ),
    );
  }
}
