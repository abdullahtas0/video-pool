import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core/adapter/player_adapter.dart';
import '../core/audio/audio_focus_manager.dart';
import '../core/cache/file_preload_manager.dart';
import '../core/events/pool_event.dart';
import '../core/lifecycle/lifecycle_state.dart';
import '../core/models/video_source.dart';
import '../core/pool/decoder_budget.dart';
import '../core/pool/pool_config.dart';
import '../core/pool/video_pool.dart';
import '../core/pool/video_pool_controller.dart';
import '../platform/default_platform.dart';
import '../platform/device_status.dart';
import '../platform/platform_interface.dart';
import 'video_pool_provider.dart';

/// A [StatefulWidget] that owns the lifecycle of a [VideoPool].
///
/// Creates the pool on initialization and disposes it when the widget is
/// removed from the tree. Also handles audio focus, app backgrounding and
/// native device monitoring (thermal and memory pressure).
///
/// Usage:
/// ```dart
/// VideoPoolScope(
///   config: const VideoPoolConfig(maxConcurrent: 3, preloadCount: 1),
///   adapterFactory: (id) => MediaKitAdapter(),
///   sourceResolver: (index) => videoSources[index],
///   child: VideoFeedView(sources: videoSources),
/// )
/// ```
class VideoPoolScope extends StatefulWidget {
  /// Creates a [VideoPoolScope].
  ///
  /// [config] controls pool sizing and behavior.
  /// [adapterFactory] is called to create each player adapter instance.
  /// [sourceResolver] maps video indices to their [VideoSource].
  /// [platform] is the platform interface for audio focus and device
  /// monitoring. Defaults to [defaultVideoPoolPlatform] if not provided.
  /// [controller], if given, is attached to the pool for app-side control.
  const VideoPoolScope({
    super.key,
    required this.config,
    required this.adapterFactory,
    required this.sourceResolver,
    this.platform,
    this.filePreloadManager,
    this.decoderBudget,
    this.controller,
    required this.child,
  });

  /// Pool configuration.
  final VideoPoolConfig config;

  /// Factory to create player adapter instances.
  final PlayerAdapter Function(int id) adapterFactory;

  /// Resolves a video index to its [VideoSource].
  final VideoSourceResolver sourceResolver;

  /// Platform interface for audio focus and device monitoring.
  /// If null, [defaultVideoPoolPlatform] picks one for the current platform.
  final VideoPoolPlatform? platform;

  /// Optional disk cache manager for preloading video data.
  final FilePreloadManager? filePreloadManager;

  /// Optional shared decoder budget for cooperative multi-pool.
  final DecoderBudget? decoderBudget;

  /// Optional controller attached to the pool this scope creates.
  final VideoPoolController? controller;

  /// The widget below this scope in the tree.
  final Widget child;

  @override
  State<VideoPoolScope> createState() => _VideoPoolScopeState();
}

class _VideoPoolScopeState extends State<VideoPoolScope> {
  late VideoPool _pool;
  late AudioFocusManager _audioFocusManager;
  late VideoPoolPlatform _platform;
  late final AppLifecycleListener _lifecycleListener;
  StreamSubscription<DeviceStatus>? _statusSubscription;
  StreamSubscription<PoolEvent>? _playSubscription;

  /// Whether the scope paused playback because the app left the foreground.
  bool _pausedForBackground = false;

  @override
  void initState() {
    super.initState();

    _platform = widget.platform ?? defaultVideoPoolPlatform();

    _pool = VideoPool(
      config: widget.config,
      adapterFactory: widget.adapterFactory,
      sourceResolver: widget.sourceResolver,
      filePreloadManager: widget.filePreloadManager,
      decoderBudget: widget.decoderBudget,
    );

    widget.controller?.attach(_pool);

    _audioFocusManager = AudioFocusManager(platform: _platform);
    _audioFocusManager.setCallbacks(
      onPause: _onShouldPause,
      onResume: _onShouldResume,
    );
    // Backgrounding is handled here, independent of audio focus.
    _audioFocusManager.startObserving(observeLifecycle: false);
    _lifecycleListener = AppLifecycleListener(onStateChange: _onAppState);

    // Ask for audio focus the first time something actually plays.
    _playSubscription = _pool.eventStream.listen((event) {
      if (event is LifecycleEvent &&
          event.toState == LifecycleState.playing &&
          !_audioFocusManager.hasFocus) {
        _audioFocusManager.requestFocus(
          iosCategory: widget.config.iosAudioCategory,
        );
      }
    });

    _startDeviceMonitoring();
  }

  Future<void> _startDeviceMonitoring() async {
    try {
      await _platform.startMonitoring();
      _statusSubscription = _platform.statusStream.listen((status) {
        _pool.onDeviceStatusChanged(
          thermalLevel: status.thermalLevel,
          memoryPressure: status.memoryPressureLevel,
        );
      });
    } catch (_) {
      // Platform monitoring may not be available (e.g. in tests).
    }
  }

  void _onAppState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        // Leave an earlier suspension (tab switch, focus loss) alone.
        if (!_pausedForBackground && !_pool.isSuspended) {
          _pausedForBackground = true;
          _pool.pauseAll();
        }
      case AppLifecycleState.resumed:
        if (_pausedForBackground) {
          _pausedForBackground = false;
          _pool.resumePrimary();
        }
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  void _onShouldPause() {
    _pool.pauseAll();
  }

  void _onShouldResume() {
    // Resume the video that was playing before without requiring a scroll.
    _pool.resumePrimary();
  }

  @override
  void didUpdateWidget(VideoPoolScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller?.detach();
      widget.controller?.attach(_pool);
    }
  }

  @override
  void dispose() {
    widget.controller?.detach();
    _statusSubscription?.cancel();
    _playSubscription?.cancel();
    _lifecycleListener.dispose();

    // Flutter's State.dispose() is synchronous, but our managers are async.
    // Synchronously cancel subscriptions and mute entries to prevent
    // audio bleed, then fire-and-forget the async cleanup.
    _audioFocusManager.dispose().catchError((_) {});
    _pool.dispose().catchError((_) {});
    try {
      _platform.stopMonitoring();
    } catch (_) {
      // Ignore if monitoring was never started.
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return VideoPoolProvider(pool: _pool, child: widget.child);
  }
}
