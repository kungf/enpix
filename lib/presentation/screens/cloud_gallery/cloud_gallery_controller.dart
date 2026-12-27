import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import 'package:enpix/core/utils/date_label.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_media_repository.dart';
import 'package:enpix/services/cloud/photo_saver.dart';
import 'package:enpix/services/storage/s3_config_service.dart';

/// Days rendered before scrolling triggers another slice.
const int kCloudVisibleDaysStep = 30;

/// Result of saving a selection back to the device.
@immutable
class CloudDownloadReport {
  const CloudDownloadReport({required this.saved, required this.failures});

  final int saved;
  final List<String> failures;

  bool get hasFailures => failures.isNotEmpty;
}

enum CloudGalleryStatus { idle, loading, ready, error }

/// Immutable snapshot of the cloud gallery.
///
/// [allDays] holds every listed day; [days] is the visible slice that grows
/// as the user scrolls.
@immutable
class CloudGalleryState {
  const CloudGalleryState({
    this.status = CloudGalleryStatus.idle,
    this.allDays = const <CloudMediaDay>[],
    this.days = const <CloudMediaDay>[],
    this.errorMessage = '',
    this.selectedKeys = const <String>{},
    this.isWorking = false,
    this.workingLabel,
    this.isOffline = false,
  });

  final CloudGalleryStatus status;
  final List<CloudMediaDay> allDays;
  final List<CloudMediaDay> days;
  final String errorMessage;

  /// Thumbnail keys of selected items.
  final Set<String> selectedKeys;
  final bool isWorking;
  final String? workingLabel;

  /// True when the S3 listing failed and [days] comes from the local
  /// thumbnail cache alone.
  final bool isOffline;

  bool get isLoading => status == CloudGalleryStatus.loading;
  bool get hasError => status == CloudGalleryStatus.error;
  bool get isEmpty => status == CloudGalleryStatus.ready && days.isEmpty;
  bool get isSelectionMode => selectedKeys.isNotEmpty;
  int get selectedCount => selectedKeys.length;
  bool get canLoadMore => days.length < allDays.length;

  CloudGalleryState copyWith({
    CloudGalleryStatus? status,
    List<CloudMediaDay>? allDays,
    List<CloudMediaDay>? days,
    String? errorMessage,
    Set<String>? selectedKeys,
    bool? isWorking,
    String? workingLabel,
    bool clearWorkingLabel = false,
    bool? isOffline,
  }) {
    return CloudGalleryState(
      status: status ?? this.status,
      allDays: allDays ?? this.allDays,
      days: days ?? this.days,
      errorMessage: errorMessage ?? this.errorMessage,
      selectedKeys: selectedKeys ?? this.selectedKeys,
      isWorking: isWorking ?? this.isWorking,
      workingLabel:
          clearWorkingLabel ? null : (workingLabel ?? this.workingLabel),
      isOffline: isOffline ?? this.isOffline,
    );
  }
}

/// Ensures S3 is configured before a listing attempt.
typedef CloudConfigCheck = Future<S3ConfigResult> Function();

/// Called with content file ids removed from the active cloud listing
/// (moved to trash).
typedef CloudDeletedCallback = Future<void> Function(Set<String> fileIds);

/// Owns cloud gallery loading, selection, delete, and save-to-album flows.
///
/// Kept out of the widget so the behaviour is testable with a fake
/// repository and photo saver.
class CloudGalleryController extends StateNotifier<CloudGalleryState> {
  CloudGalleryController({
    required CloudMediaGateway repository,
    required PhotoSaver photoSaver,
    required CloudConfigCheck ensureConfigured,
    CloudDeletedCallback? onDeleted,
    DateTime Function() now = DateTime.now,
  })  : _repository = repository,
        _photoSaver = photoSaver,
        _ensureConfigured = ensureConfigured,
        _onDeleted = onDeleted,
        _now = now,
        super(const CloudGalleryState());

  static final Logger _log = Logger('CloudGalleryController');

  final CloudMediaGateway _repository;
  final PhotoSaver _photoSaver;
  final CloudConfigCheck _ensureConfigured;
  final CloudDeletedCallback? _onDeleted;
  final DateTime Function() _now;

  int _visibleDays = kCloudVisibleDaysStep;
  int _loadId = 0;
  Future<void>? _inflight;
  bool _pendingRefresh = false;

  /// Lists the cloud, replacing any previous state. A listing already in
  /// flight is joined; [preserveSelection] refreshes queue one follow-up
  /// listing so triggers that arrive mid-load are not dropped.
  ///
  /// Cached thumbnails from the local metadata index are shown first so the
  /// gallery works without waiting on S3; if the S3 listing fails, the
  /// cached view stays and [CloudGalleryState.isOffline] is set.
  Future<void> load({bool preserveSelection = false}) {
    if (state.isWorking) return Future<void>.value();
    final inflight = _inflight;
    if (inflight != null) {
      if (preserveSelection) _pendingRefresh = true;
      return inflight;
    }
    late Future<void> future;
    future = _runLoads(preserveSelection).whenComplete(() {
      if (identical(_inflight, future)) _inflight = null;
    });
    _inflight = future;
    return future;
  }

  Future<void> _runLoads(bool preserveSelection) async {
    await _loadOnce(preserveSelection);
    while (_pendingRefresh) {
      _pendingRefresh = false;
      await _loadOnce(true);
    }
  }

  /// Refreshes the cloud without clearing an active selection or resetting
  /// the visible day slice. Skips while a working operation is in flight.
  Future<void> refresh() => load(preserveSelection: true);

  Future<void> _loadOnce(bool preserveSelection) async {
    final loadId = ++_loadId;
    if (!preserveSelection) _visibleDays = kCloudVisibleDaysStep;
    state = state.copyWith(
      status: CloudGalleryStatus.loading,
      allDays: preserveSelection ? state.allDays : const <CloudMediaDay>[],
      days: preserveSelection ? state.days : const <CloudMediaDay>[],
      errorMessage: '',
      selectedKeys: preserveSelection ? state.selectedKeys : const <String>{},
      isOffline: false,
    );

    final S3ConfigResult config;
    try {
      config = await _ensureConfigured();
    } on Exception catch (e) {
      if (loadId != _loadId) return;
      state = state.copyWith(
        status: CloudGalleryStatus.error,
        allDays: const <CloudMediaDay>[],
        days: const <CloudMediaDay>[],
        errorMessage: e.toString(),
        selectedKeys: const <String>{},
      );
      return;
    }
    if (loadId != _loadId) return;
    if (config != S3ConfigResult.configured) {
      state = state.copyWith(
        status: CloudGalleryStatus.error,
        allDays: const <CloudMediaDay>[],
        days: const <CloudMediaDay>[],
        errorMessage: _configMessage(config),
        selectedKeys: const <String>{},
      );
      return;
    }

    final cached = await _cachedItems();
    if (loadId != _loadId) return;
    final cachedDays =
        cached.isEmpty ? const <CloudMediaDay>[] : _groupByDay(cached);
    if (cachedDays.isNotEmpty) {
      state = state.copyWith(
        status: CloudGalleryStatus.ready,
        allDays: cachedDays,
        days: _visibleSlice(cachedDays),
        // During a preserved refresh keep selection intact until the full
        // listing arrives; otherwise drop keys missing from the cached view.
        selectedKeys: preserveSelection
            ? state.selectedKeys
            : _retainedSelection(state.selectedKeys, cachedDays),
      );
    }

    try {
      final items = await _repository.listThumbnails();
      if (loadId != _loadId) return;
      final days = _groupByDay(items);
      state = state.copyWith(
        status: CloudGalleryStatus.ready,
        allDays: days,
        days: _visibleSlice(days),
        // Keep toggles the user made while the listing was in flight.
        selectedKeys: _retainedSelection(state.selectedKeys, days),
        isOffline: false,
      );
    } on Exception catch (e) {
      if (loadId != _loadId) return;
      if (cachedDays.isNotEmpty) {
        _log.warning('Cloud listing failed; showing cached thumbnails: $e');
        state = state.copyWith(
          status: CloudGalleryStatus.ready,
          selectedKeys: _retainedSelection(state.selectedKeys, cachedDays),
          isOffline: true,
        );
        return;
      }
      state = state.copyWith(
        status: CloudGalleryStatus.error,
        allDays: const <CloudMediaDay>[],
        days: const <CloudMediaDay>[],
        errorMessage: e.toString(),
        selectedKeys: const <String>{},
      );
    }
  }

  Set<String> _retainedSelection(
    Set<String> selection,
    List<CloudMediaDay> days,
  ) {
    if (selection.isEmpty) return const <String>{};
    final keys = <String>{
      for (final day in days)
        for (final item in day.items) item.thumbnailKey,
    };
    return Set<String>.unmodifiable(selection.where(keys.contains));
  }

  Future<List<CloudMedia>> _cachedItems() async {
    try {
      return await _repository.listCachedThumbnails();
    } on Exception catch (e) {
      _log.warning('Cached thumbnail listing failed: $e');
      return const <CloudMedia>[];
    }
  }

  /// Re-lists once the session becomes usable again.
  Future<void> onSessionUnlocked() => refresh();

  /// Drops cloud gallery state and invalidates in-flight loads when the
  /// session locks or the vault is reset/restored. [message] is surfaced as
  /// an error state; empty resets to idle.
  void clearSessionData({String message = ''}) {
    _loadId++;
    _pendingRefresh = false;
    _inflight = null;
    _visibleDays = kCloudVisibleDaysStep;
    state = message.isEmpty
        ? const CloudGalleryState()
        : CloudGalleryState(
            status: CloudGalleryStatus.error,
            errorMessage: message,
          );
  }

  /// Reveals another slice of days (client-side pagination).
  void showMore() {
    if (!state.canLoadMore) return;
    _visibleDays =
        (_visibleDays + kCloudVisibleDaysStep).clamp(0, state.allDays.length);
    state = state.copyWith(days: _visibleSlice(state.allDays));
  }

  void toggleSelection(String thumbnailKey) {
    final next = Set<String>.of(state.selectedKeys);
    if (!next.add(thumbnailKey)) next.remove(thumbnailKey);
    state = state.copyWith(selectedKeys: next);
  }

  void clearSelection() {
    state = state.copyWith(selectedKeys: const <String>{});
  }

  /// Selects every item in the currently visible days.
  void selectAllVisible() {
    final keys = <String>{
      for (final day in state.days)
        for (final item in day.items) item.thumbnailKey,
    };
    state = state.copyWith(selectedKeys: keys);
  }

  /// Moves the selection to the recycle bin (30-day retention). Returns null
  /// when nothing to do.
  Future<CloudDeleteReport?> deleteSelected() async {
    final selected = _selectedItems();
    if (selected.isEmpty || state.isWorking || state.isLoading) return null;

    state = state.copyWith(
      isWorking: true,
      workingLabel: '正在移入回收站 ${selected.length} 张…',
    );
    final report = await _repository.deleteAll(selected);

    final failedKeys = <String>{
      for (final failure in report.failures) failure.media.thumbnailKey,
    };
    final removedKeys = <String>{
      for (final item in selected)
        if (!failedKeys.contains(item.thumbnailKey)) item.thumbnailKey,
    };
    final deletedFileIds = <String>{
      for (final item in selected)
        if (!failedKeys.contains(item.thumbnailKey)) item.fileId,
    };
    final onDeleted = _onDeleted;
    if (onDeleted != null && deletedFileIds.isNotEmpty) {
      try {
        await onDeleted(deletedFileIds);
      } on Exception catch (e) {
        _log.warning('Cloud delete reconciliation failed: $e');
      }
    }
    final remaining = _withoutItems(state.allDays, removedKeys);

    state = state.copyWith(
      allDays: remaining,
      days: _visibleSlice(remaining),
      selectedKeys: const <String>{},
      isWorking: false,
      clearWorkingLabel: true,
    );
    return report;
  }

  /// Downloads and saves the selection to the system photo library.
  Future<CloudDownloadReport?> downloadSelected() async {
    final selected = _selectedItems();
    if (selected.isEmpty || state.isWorking || state.isLoading) return null;

    var saved = 0;
    final failures = <String>[];
    state = state.copyWith(
      isWorking: true,
      workingLabel: _downloadLabel(0, selected.length),
    );

    for (var i = 0; i < selected.length; i++) {
      final media = selected[i];
      state = state.copyWith(
        workingLabel: _downloadLabel(i + 1, selected.length),
      );
      try {
        final content = await _repository.fetchOriginal(media);
        final name = _saveName(media, content);
        if (content.isVideo) {
          await _photoSaver.saveVideo(
            content.bytes,
            fileName: name,
            mimeType: content.mimeType,
          );
        } else {
          await _photoSaver.saveImage(
            content.bytes,
            fileName: name,
            mimeType: content.mimeType,
          );
        }
        saved++;
      } on Exception catch (e) {
        failures.add('${media.fileId}: $e');
      }
    }

    state = state.copyWith(
      isWorking: false,
      selectedKeys: const <String>{},
      clearWorkingLabel: true,
    );
    return CloudDownloadReport(
      saved: saved,
      failures: List<String>.unmodifiable(failures),
    );
  }

  List<CloudMedia> _selectedItems() {
    final keys = state.selectedKeys;
    return <CloudMedia>[
      for (final day in state.allDays)
        for (final item in day.items)
          if (keys.contains(item.thumbnailKey)) item,
    ];
  }

  List<CloudMediaDay> _groupByDay(List<CloudMedia> items) {
    final groups = <String, List<CloudMedia>>{};
    for (final item in items) {
      groups.putIfAbsent(item.dateKey, () => <CloudMedia>[]).add(item);
    }
    final keys = groups.keys.toList()..sort((a, b) => b.compareTo(a));
    return <CloudMediaDay>[
      for (final key in keys)
        CloudMediaDay(
          dateKey: key,
          label: formatDayLabel(DateTime.parse(key), now: _now()),
          items: List<CloudMedia>.unmodifiable(groups[key]!),
        ),
    ];
  }

  List<CloudMediaDay> _visibleSlice(List<CloudMediaDay> days) =>
      List<CloudMediaDay>.unmodifiable(days.take(_visibleDays));

  /// Drops [removeKeys] and any day left empty.
  List<CloudMediaDay> _withoutItems(
    List<CloudMediaDay> days,
    Set<String> removeKeys,
  ) {
    final remaining = <CloudMediaDay>[];
    for (final day in days) {
      final items = day.items
          .where((item) => !removeKeys.contains(item.thumbnailKey))
          .toList(growable: false);
      if (items.isEmpty) continue;
      remaining.add(
        CloudMediaDay(dateKey: day.dateKey, label: day.label, items: items),
      );
    }
    return List<CloudMediaDay>.unmodifiable(remaining);
  }

  static String _downloadLabel(int current, int total) =>
      '正在保存 $current/$total…';

  /// Uses the uploaded file name when it survived truncation, otherwise a
  /// unique per-object fallback.
  static String _saveName(CloudMedia media, CloudMediaContent content) {
    var name = content.fileName?.trim() ?? '';
    if (name.endsWith('...')) {
      name = name.substring(0, name.length - 3);
    }
    return name.isEmpty ? 'enpix_${media.fileId}' : name;
  }

  static String _configMessage(S3ConfigResult result) => switch (result) {
        S3ConfigResult.missingEndpoint => '请先在设置中配置 S3 Endpoint 和 Bucket',
        S3ConfigResult.missingCredentials => '请先在设置中配置 Access Key 和 Secret Key',
        S3ConfigResult.configured => '',
      };
}
