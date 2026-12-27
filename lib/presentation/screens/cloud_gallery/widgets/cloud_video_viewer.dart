import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:video_player/video_player.dart';

import 'package:enpix/core/theme/app_spacing.dart';
import 'package:enpix/presentation/shared/utils/format_duration.dart';
import 'package:enpix/services/providers.dart';
import 'package:enpix/services/session/decrypted_media_temp_store.dart';

/// Full-screen player for a decrypted cloud video.
///
/// [file] is a decrypted temp file from
/// [DecryptedMediaTempStore]; the viewer deletes it after disposing the
/// native player. Closing the encryption session pops the viewer too.
class CloudVideoViewer extends ConsumerStatefulWidget {
  const CloudVideoViewer({
    super.key,
    required this.file,
    this.fileName,
  });

  final File file;
  final String? fileName;

  @override
  ConsumerState<CloudVideoViewer> createState() => _CloudVideoViewerState();
}

class _CloudVideoViewerState extends ConsumerState<CloudVideoViewer> {
  static final Logger _log = Logger('CloudVideoViewer');

  VideoPlayerController? _controller;
  late final Future<void> _initFuture;
  late final DecryptedMediaTempStore _tempStore;
  bool _initialized = false;
  bool _error = false;
  bool _showControls = true;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _tempStore = ref.read(decryptedMediaTempStoreProvider);
    ref.listenManual<int>(sessionTickProvider, (_, __) {
      if (!ref.read(credentialServiceProvider).hasMasterKey && mounted) {
        Navigator.of(context).maybePop();
      }
    });
    _initFuture = _init();
  }

  Future<void> _init() async {
    VideoPlayerController? controller;
    try {
      controller = VideoPlayerController.file(widget.file);
      await controller.initialize();
      if (_disposed || !mounted) {
        await _disposeController(controller);
        return;
      }
      controller.addListener(_onChanged);
      _controller = controller;
      unawaited(_swallowPlayback(controller.setLooping(true)));
      unawaited(_swallowPlayback(controller.play()));
      setState(() {
        _initialized = true;
        _error = false;
      });
    } on Exception catch (e, st) {
      _log.warning('Video initialization failed: $e', e, st);
      // Show the error immediately. Do not await dispose here: when player
      // creation itself failed, video_player's dispose waits on a completer
      // that will never complete. There is no native player to leak in that
      // case; when creation succeeded, dispose completes normally.
      if (mounted) setState(() => _error = true);
      if (controller != null) unawaited(_disposeController(controller));
    }
  }

  Future<void> _swallowPlayback(Future<void> future) async {
    try {
      await future;
    } on Exception catch (e) {
      _log.warning('Video playback command failed: $e');
      if (mounted) setState(() => _error = true);
    }
  }

  Future<void> _disposeController(VideoPlayerController controller) async {
    controller.removeListener(_onChanged);
    try {
      await controller.dispose();
    } on Exception catch (e) {
      _log.warning('Video controller dispose failed: $e');
    }
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_cleanup());
    super.dispose();
  }

  Future<void> _cleanup() async {
    try {
      await _initFuture;
    } on Exception catch (e) {
      _log.warning('Video init cleanup failed: $e');
    }
    final controller = _controller;
    _controller = null;
    if (controller != null) await _disposeController(controller);
    await _tempStore.delete(widget.file);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          children: [
            Center(child: _buildContent()),
            Positioned(
              top: 0,
              left: 0,
              child: IconButton(
                icon: const Icon(Icons.close_rounded, color: Colors.white),
                tooltip: '关闭',
                onPressed: () => Navigator.of(context).pop(),
              ),
            ),
            if (_initialized && !_error && _showControls)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _buildControls(context),
              ),
          ],
        ),
      ),
    );
  }

  Widget _errorView() {
    return const Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.error_outline_rounded, size: 48, color: Colors.white54),
        SizedBox(height: AppSpacing.sm),
        Text('无法播放视频', style: TextStyle(color: Colors.white70)),
      ],
    );
  }

  Widget _buildContent() {
    if (_error) return _errorView();
    if (!_initialized) {
      return const CircularProgressIndicator(color: Colors.white54);
    }
    final controller = _controller;
    if (controller == null) return _errorView();
    if (controller.value.hasError) return _errorView();
    final aspect = controller.value.aspectRatio;
    return GestureDetector(
      onTap: () => setState(() => _showControls = !_showControls),
      child: AspectRatio(
        aspectRatio: aspect == 0 ? 1.0 : aspect,
        child: VideoPlayer(controller),
      ),
    );
  }

  Widget _buildControls(BuildContext context) {
    final controller = _controller;
    if (controller == null) return const SizedBox.shrink();
    final value = controller.value;
    final pos = value.position;
    final dur = value.duration;
    final durSecs = dur.inSeconds < 1 ? 1 : dur.inSeconds;
    final isPlaying = value.isPlaying;

    return Container(
      color: Colors.black54,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm,
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: isPlaying ? '暂停' : '播放',
            icon: Icon(
              isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
              color: Colors.white,
            ),
            onPressed: () => unawaited(
              _swallowPlayback(
                isPlaying ? controller.pause() : controller.play(),
              ),
            ),
          ),
          Expanded(
            child: Slider(
              value: pos.inSeconds.toDouble().clamp(0, durSecs.toDouble()),
              min: 0,
              max: durSecs.toDouble(),
              semanticFormatterCallback: (v) => formatDuration(v.round()),
              onChanged: (v) =>
                  unawaited(controller.seekTo(Duration(seconds: v.toInt()))),
            ),
          ),
          Text(
            '${formatDuration(pos.inSeconds)} / ${formatDuration(dur.inSeconds)}',
            style: const TextStyle(color: Colors.white70, fontSize: 12),
          ),
        ],
      ),
    );
  }
}
