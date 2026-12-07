import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart' hide PlayerState;
import 'package:media_kit_video/media_kit_video.dart' as media_kit_video;

import '../cache/hls_playlist.dart';
import '../models/video_source.dart';
import 'network_tuning.dart';
import 'player_adapter.dart';
import 'player_state.dart';

/// A [PlayerAdapter] implementation backed by media_kit.
///
/// Wraps [Player] and [media_kit_video.VideoController] to provide the
/// pool-friendly adapter interface. The key capability is [swapSource],
/// which replaces the loaded media while preserving the player wrapper and
/// texture surface — enabling fast instance reuse during feed scrolling.
///
/// To facilitate testing, the [Player] can be injected via the constructor.
class MediaKitAdapter implements PlayerAdapter {
  /// Creates a new [MediaKitAdapter].
  ///
  /// If [player] is provided it will be used directly (useful for testing).
  /// Otherwise a new [Player] is created internally using [configuration].
  ///
  /// When [fastStartHls] is true (the default), the adapter tunes libmpv for
  /// quick starts: a small initial read-ahead window and, for HLS master
  /// playlists only, starting at the lowest variant so the first segment
  /// downloads quickly. libmpv keeps that rendition for the item; it does
  /// not adapt upward during playback. To start the next item at a better
  /// rendition, let the pool pick one (`VideoPoolConfig.abrPolicy`), which
  /// hands the player a media playlist instead of the master. Set this to
  /// false to keep media_kit's default behavior.
  ///
  /// [videoControllerFactory] creates the [media_kit_video.VideoController]
  /// that renders [player]; inject it in tests where no video output
  /// backend exists.
  MediaKitAdapter({
    Player? player,
    PlayerConfiguration configuration = const PlayerConfiguration(),
    bool fastStartHls = true,
    media_kit_video.VideoController Function(Player player)?
    videoControllerFactory,
  }) : _player = player ?? Player(configuration: configuration),
       _fastStartHls = fastStartHls,
       _stateNotifier = ValueNotifier<PlayerState>(const PlayerState()) {
    _controller =
        (videoControllerFactory ?? media_kit_video.VideoController.new)(
          _player,
        );
    _setupListeners();
    if (fastStartHls) {
      // Fire-and-forget — properties are best-effort and may be unsupported
      // on some platforms (and a no-op on web).
      applyNetworkTuning(_player);
    }
  }

  final Player _player;
  final bool _fastStartHls;
  late final media_kit_video.VideoController _controller;
  final ValueNotifier<PlayerState> _stateNotifier;

  final List<StreamSubscription<dynamic>> _subscriptions = [];

  /// Last value of the player's `playing` stream.
  bool _isPlaying = false;

  bool _disposed = false;

  // Cached dimensions for memory estimation.
  int _videoWidth = 0;
  int _videoHeight = 0;

  // Track position/duration locally for the getters.
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;

  /// Default memory estimate when video dimensions are unknown.
  ///
  /// Assumes 1920x1080 @ RGBA (4 bytes/pixel) with 3 frame buffers.
  static const int _defaultMemoryEstimate = 1920 * 1080 * 4 * 3; // ~24 MB

  // ──────────────────────────── PlayerAdapter ────────────────────────────

  @override
  Future<void> swapSource(VideoSource source) async {
    // CRITICAL: Stop current playback completely before loading new media
    // to prevent audio from the previous video bleeding through.
    // media_kit's Player.open() starts a new audio decoder, but the old
    // audio track may not be destroyed if we only pause().
    try {
      await _player.setVolume(0); // Mute first to prevent any audio bleed
      await _player.pause(); // Then pause playback
    } catch (_) {
      // Player may not have media loaded yet — ignore.
    }

    if (_disposed) return;
    // Ghost-frame prevention: immediately reset state before opening the
    // new source so that any UI bound to [stateNotifier] stops rendering
    // the previous video's frames.
    _stateNotifier.value = PlayerState(
      phase: PlaybackPhase.idle,
      currentSource: source,
    );

    final mediaUri = _mediaUriForSource(source);
    if (_fastStartHls) {
      await applyHlsStartTuning(_player, isHls: isHlsPlaylistUrl(mediaUri));
      if (_disposed) return;
    }
    await _player.open(
      Media(
        mediaUri,
        httpHeaders: source.headers.isEmpty ? null : source.headers,
      ),
      play: false,
    );

    // Restore volume after new media is loaded.
    await _player.setVolume(100);
  }

  @override
  Future<void> prepare() async {
    _stateNotifier.value = _stateNotifier.value.copyWith(
      phase: PlaybackPhase.preparing,
    );

    // Seeking to the beginning triggers the decoder to produce the first
    // frame without starting continuous playback.
    await _player.seek(Duration.zero);
    if (_disposed) return;
    final phase = _stateNotifier.value.phase;
    if (phase == PlaybackPhase.preparing) {
      _setPhase(_isPlaying ? PlaybackPhase.playing : PlaybackPhase.ready);
    }
  }

  @override
  Future<void> play() async {
    await _player.play();
  }

  @override
  Future<void> pause() async {
    await _player.pause();
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();

    await _player.dispose();

    _stateNotifier.value = _stateNotifier.value.copyWith(
      phase: PlaybackPhase.disposed,
    );
    _stateNotifier.dispose();
  }

  void _setPhase(PlaybackPhase phase) {
    if (_disposed) return;
    _stateNotifier.value = _stateNotifier.value.copyWith(phase: phase);
  }

  @override
  bool get isReusable {
    final phase = _stateNotifier.value.phase;
    return phase == PlaybackPhase.idle || phase == PlaybackPhase.paused;
  }

  @override
  ValueNotifier<PlayerState> get stateNotifier => _stateNotifier;

  @override
  int get estimatedMemoryBytes {
    if (_videoWidth > 0 && _videoHeight > 0) {
      // RGBA (4 bytes/pixel) * 3 frame buffers
      return _videoWidth * _videoHeight * 4 * 3;
    }
    return _defaultMemoryEstimate;
  }

  /// Cached video widget — must not be recreated on every build.
  late final Widget _videoWidget = media_kit_video.Video(
    controller: _controller,
  );

  @override
  Widget get videoWidget => _videoWidget;

  @override
  Duration get position => _position;

  @override
  Duration get duration => _duration;

  @override
  Future<void> seekTo(Duration position) async {
    await _player.seek(position);
  }

  @override
  Future<void> setVolume(double volume) async {
    // media_kit uses 0–100 scale.
    await _player.setVolume(volume * 100.0);
  }

  @override
  Future<void> setSpeed(double speed) async {
    await _player.setRate(speed);
  }

  @override
  Future<void> setLooping(bool loop) async {
    await _player.setPlaylistMode(
      loop ? PlaylistMode.single : PlaylistMode.none,
    );
  }

  // ──────────────────────────── Internals ────────────────────────────────

  /// Resolve the URI string that media_kit should open for [source].
  String _mediaUriForSource(VideoSource source) {
    switch (source.type) {
      case VideoSourceType.file:
        return source.url;
      case VideoSourceType.asset:
        return 'asset://${source.url}';
      case VideoSourceType.network:
        return source.url;
    }
  }

  /// Subscribe to media_kit player streams and map them to [PlayerState].
  void _setupListeners() {
    _subscriptions.add(
      _player.stream.playing.listen((playing) {
        _isPlaying = playing;
        final current = _stateNotifier.value.phase;
        if (current == PlaybackPhase.error) return;
        if (playing) {
          if (current != PlaybackPhase.buffering) {
            _setPhase(PlaybackPhase.playing);
          }
        } else if (current == PlaybackPhase.playing ||
            current == PlaybackPhase.buffering) {
          _setPhase(PlaybackPhase.paused);
        }
      }),
    );

    _subscriptions.add(
      _player.stream.buffering.listen((isBuffering) {
        final current = _stateNotifier.value.phase;
        if (current == PlaybackPhase.error) return;
        if (isBuffering) {
          // Only a stall during playback is "buffering"; loading a paused
          // or preparing player is not.
          if (_isPlaying) _setPhase(PlaybackPhase.buffering);
        } else if (current == PlaybackPhase.buffering) {
          // Back to whatever the player is really doing — never report
          // "playing" for a paused player.
          _setPhase(_isPlaying ? PlaybackPhase.playing : PlaybackPhase.paused);
        }
      }),
    );

    _subscriptions.add(
      _player.stream.error.listen((error) {
        if (_disposed) return;
        _stateNotifier.value = _stateNotifier.value.copyWith(
          phase: PlaybackPhase.error,
          errorMessage: error,
        );
      }),
    );

    _subscriptions.add(
      _player.stream.position.listen((pos) {
        _position = pos;
        if (_disposed) return;
        _stateNotifier.value = _stateNotifier.value.copyWith(position: pos);
      }),
    );

    _subscriptions.add(
      _player.stream.duration.listen((dur) {
        _duration = dur;
        if (_disposed) return;
        _stateNotifier.value = _stateNotifier.value.copyWith(duration: dur);
      }),
    );

    _subscriptions.add(
      _player.stream.width.listen((width) {
        if (width != null) _videoWidth = width;
      }),
    );

    _subscriptions.add(
      _player.stream.height.listen((height) {
        if (height != null) _videoHeight = height;
      }),
    );

    _subscriptions.add(
      _player.stream.buffer.listen((buffer) {
        final dur = _duration;
        if (dur.inMilliseconds > 0 && !_disposed) {
          final fraction = (buffer.inMilliseconds / dur.inMilliseconds).clamp(
            0.0,
            1.0,
          );
          _stateNotifier.value = _stateNotifier.value.copyWith(
            bufferedFraction: fraction,
          );
        }
      }),
    );

    // When the player completes loading and is ready (first frame decoded),
    // transition from preparing → ready.
    _subscriptions.add(
      _player.stream.completed.listen((completed) {
        if (completed && _stateNotifier.value.phase == PlaybackPhase.playing) {
          _setPhase(PlaybackPhase.paused);
        }
      }),
    );
  }
}
