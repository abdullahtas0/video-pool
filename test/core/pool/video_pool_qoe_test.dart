import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/video_pool.dart';

import '../../mocks/mock_player_adapter.dart';

void main() {
  setUpAll(registerPlayerAdapterFallbacks);

  final notifiers = <MockPlayerAdapter, ValueNotifier<PlayerState>>{};

  MockPlayerAdapter mk() {
    final a = MockPlayerAdapter();
    final n = ValueNotifier(const PlayerState());
    notifiers[a] = n;
    when(() => a.estimatedMemoryBytes).thenReturn(1);
    when(() => a.stateNotifier).thenReturn(n);
    when(() => a.isReusable).thenReturn(true);
    when(() => a.videoWidget).thenReturn(const SizedBox());
    when(() => a.swapSource(any())).thenAnswer((_) async {});
    when(() => a.prepare()).thenAnswer((_) async {});
    when(() => a.play()).thenAnswer((_) async {});
    when(() => a.pause()).thenAnswer((_) async {});
    when(() => a.dispose()).thenAnswer((_) async {});
    when(() => a.setVolume(any())).thenAnswer((_) async {});
    when(() => a.setLooping(any())).thenAnswer((_) async {});
    when(() => a.setSpeed(any())).thenAnswer((_) async {});
    return a;
  }

  final videos = List.generate(
    5,
    (i) => VideoSource(url: 'https://example.com/v$i.mp4'),
  );

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 20));

  test('pool turns adapter phases of the primary into QoE metrics', () async {
    var now = DateTime(2026);
    void advance(int ms) => now = now.add(Duration(milliseconds: ms));

    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => videos[i],
      clock: () => now,
    );

    void phase(int index, PlaybackPhase p) {
      final adapter = pool.getEntryForIndex(index)!.adapter;
      notifiers[adapter]!.value = PlayerState(phase: p);
    }

    // Index 0 is shown and starts after 400 ms.
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    advance(400);
    phase(0, PlaybackPhase.playing);

    // It plays 3 s, stalls 600 ms, plays 1 s more.
    advance(3000);
    phase(0, PlaybackPhase.buffering);
    advance(600);
    phase(0, PlaybackPhase.playing);
    advance(1000);

    // Index 1 peeks in 200 ms before the swipe settles on it.
    pool.onVisibilityChanged(
      primaryIndex: 0,
      visibilityRatios: {0: 0.7, 1: 0.3},
    );
    advance(200);
    pool.onVisibilityChanged(primaryIndex: 1, visibilityRatios: {1: 1.0});
    await settle();
    advance(150);
    phase(1, PlaybackPhase.playing);

    final m = pool.metrics;
    expect(m.playbackStarts, 2);
    expect(m.rebufferCount, 1);
    expect(m.rebufferDurationMs, 600);
    expect(m.watchTimeMs, 3000 + 1200);
    expect(m.timeToFirstFrameP95Ms, 400);
    expect(m.swipeToPlayP50Ms, 150);
    expect(m.timeToFirstFrameP50Ms, 350);

    await pool.dispose();
  });

  test('phases of non-primary entries are ignored', () async {
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => videos[i],
    );
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    final preloaded = pool.getEntryForIndex(1)!.adapter;
    notifiers[preloaded]!.value = const PlayerState(
      phase: PlaybackPhase.playing,
    );
    expect(pool.metrics.playbackStarts, 0);
    await pool.dispose();
  });
}
