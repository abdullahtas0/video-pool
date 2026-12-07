import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' hide PlayerState;
import 'package:media_kit_video/media_kit_video.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/video_pool.dart';

class _MockPlayer extends Mock implements Player {}

class _MockVideoController extends Mock implements VideoController {}

/// A mock media_kit [Player] whose streams are driven by the test.
class _Harness {
  _Harness() {
    when(() => player.stream).thenReturn(
      PlayerStream(
        const Stream.empty(),
        playing.stream,
        completed.stream,
        position.stream,
        duration.stream,
        const Stream.empty(),
        const Stream.empty(),
        const Stream.empty(),
        buffering.stream,
        const Stream.empty(),
        buffer.stream,
        const Stream.empty(),
        const Stream.empty(),
        const Stream.empty(),
        const Stream.empty(),
        const Stream.empty(),
        const Stream.empty(),
        const Stream.empty(),
        const Stream.empty(),
        const Stream.empty(),
        width.stream,
        height.stream,
        const Stream.empty(),
        const Stream.empty(),
        error.stream,
      ),
    );
    when(() => player.open(any(), play: any(named: 'play')))
        .thenAnswer((inv) async {
          opened.add(inv.positionalArguments.first as Media);
        });
    when(() => player.play()).thenAnswer((_) async {});
    when(() => player.pause()).thenAnswer((_) async {});
    when(() => player.seek(any())).thenAnswer((_) async {});
    when(() => player.setVolume(any())).thenAnswer((_) async {});
    when(() => player.setRate(any())).thenAnswer((_) async {});
    when(() => player.setPlaylistMode(any())).thenAnswer((_) async {});
    when(() => player.dispose()).thenAnswer((_) async {});
  }

  final player = _MockPlayer();
  final opened = <Media>[];
  final playing = StreamController<bool>.broadcast(sync: true);
  final completed = StreamController<bool>.broadcast(sync: true);
  final position = StreamController<Duration>.broadcast(sync: true);
  final duration = StreamController<Duration>.broadcast(sync: true);
  final buffering = StreamController<bool>.broadcast(sync: true);
  final buffer = StreamController<Duration>.broadcast(sync: true);
  final width = StreamController<int?>.broadcast(sync: true);
  final height = StreamController<int?>.broadcast(sync: true);
  final error = StreamController<String>.broadcast(sync: true);

  MediaKitAdapter adapter() => MediaKitAdapter(
    player: player,
    fastStartHls: false,
    videoControllerFactory: (_) => _MockVideoController(),
  );
}

void main() {
  setUpAll(() {
    registerFallbackValue(Media('https://example.com/fallback.mp4'));
    registerFallbackValue(Duration.zero);
    registerFallbackValue(PlaylistMode.none);
  });

  late _Harness h;
  setUp(() => h = _Harness());

  const source = VideoSource(
    url: 'https://example.com/v.mp4',
    headers: {'Authorization': 'Bearer t'},
  );

  test('swapSource opens the source with its HTTP headers', () async {
    final a = h.adapter();
    await a.swapSource(source);
    expect(h.opened.single.uri, source.url);
    expect(h.opened.single.httpHeaders, {'Authorization': 'Bearer t'});
    verify(() => h.player.open(any(), play: false)).called(1);
    verify(() => h.player.setVolume(100)).called(1);
    expect(a.stateNotifier.value.currentSource, source);
    await a.dispose();
  });

  test('file sources open their path', () async {
    final a = h.adapter();
    await a.swapSource(
      const VideoSource(url: '/data/v.mp4', type: VideoSourceType.file),
    );
    expect(h.opened.single.uri, endsWith('/data/v.mp4'));
    expect(h.opened.single.httpHeaders, isNull);
    await a.dispose();
  });

  test('prepare seeks to zero and ends in ready', () async {
    final a = h.adapter();
    await a.swapSource(source);
    await a.prepare();
    verify(() => h.player.seek(Duration.zero)).called(1);
    expect(a.stateNotifier.value.phase, PlaybackPhase.ready);
    expect(a.isReusable, isFalse);
    await a.dispose();
  });

  test('playing/paused streams map to phases', () async {
    final a = h.adapter();
    await a.swapSource(source);
    h.playing.add(true);
    expect(a.stateNotifier.value.phase, PlaybackPhase.playing);
    h.playing.add(false);
    expect(a.stateNotifier.value.phase, PlaybackPhase.paused);
    expect(a.isReusable, isTrue);
    await a.dispose();
  });

  test('buffering end never reports playing for a paused player', () async {
    final a = h.adapter();
    await a.swapSource(source);
    h.playing.add(true);
    h.buffering.add(true);
    expect(a.stateNotifier.value.phase, PlaybackPhase.buffering);
    h.playing.add(false);
    h.buffering.add(false);
    expect(a.stateNotifier.value.phase, PlaybackPhase.paused);

    // Loading while paused is not a stall.
    h.buffering.add(true);
    expect(a.stateNotifier.value.phase, PlaybackPhase.paused);
    await a.dispose();
  });

  test('buffering during playback returns to playing', () async {
    final a = h.adapter();
    await a.swapSource(source);
    h.playing.add(true);
    h.buffering.add(true);
    h.buffering.add(false);
    expect(a.stateNotifier.value.phase, PlaybackPhase.playing);
    await a.dispose();
  });

  test('error stream sets the error phase and message', () async {
    final a = h.adapter();
    await a.swapSource(source);
    h.error.add('HTTP 404');
    expect(a.stateNotifier.value.phase, PlaybackPhase.error);
    expect(a.stateNotifier.value.errorMessage, 'HTTP 404');
    await a.dispose();
  });

  test('position, duration, buffer and size streams are tracked', () async {
    final a = h.adapter();
    h.duration.add(const Duration(seconds: 10));
    h.position.add(const Duration(seconds: 2));
    h.buffer.add(const Duration(seconds: 5));
    h.width.add(1280);
    h.height.add(720);
    expect(a.duration, const Duration(seconds: 10));
    expect(a.position, const Duration(seconds: 2));
    expect(a.stateNotifier.value.bufferedFraction, 0.5);
    expect(a.estimatedMemoryBytes, 1280 * 720 * 4 * 3);
    await a.dispose();
  });

  test('default memory estimate before dimensions are known', () async {
    final a = h.adapter();
    expect(a.estimatedMemoryBytes, 1920 * 1080 * 4 * 3);
    await a.dispose();
  });

  test('completion while playing pauses', () async {
    final a = h.adapter();
    h.playing.add(true);
    h.completed.add(true);
    expect(a.stateNotifier.value.phase, PlaybackPhase.paused);
    await a.dispose();
  });

  test('controls forward to the player', () async {
    final a = h.adapter();
    await a.play();
    await a.pause();
    await a.seekTo(const Duration(seconds: 3));
    await a.setVolume(0.5);
    await a.setSpeed(1.5);
    await a.setLooping(true);
    await a.setLooping(false);
    verify(() => h.player.play()).called(1);
    verify(() => h.player.pause()).called(1);
    verify(() => h.player.seek(const Duration(seconds: 3))).called(1);
    verify(() => h.player.setVolume(50)).called(1);
    verify(() => h.player.setRate(1.5)).called(1);
    verify(() => h.player.setPlaylistMode(PlaylistMode.single)).called(1);
    verify(() => h.player.setPlaylistMode(PlaylistMode.none)).called(1);
    await a.dispose();
  });

  test('dispose releases the player once and disposes the notifier', () async {
    final a = h.adapter();
    final notifier = a.stateNotifier;
    await a.dispose();
    await a.dispose();
    verify(() => h.player.dispose()).called(1);
    expect(() => notifier.addListener(() {}), throwsA(anything));
    // Late stream events after dispose are ignored.
    h.playing.add(true);
    h.error.add('late');
  });

  test('videoWidget is cached', () {
    final a = h.adapter();
    expect(identical(a.videoWidget, a.videoWidget), isTrue);
  });
}
