import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/video_pool.dart';

import '../../mocks/mock_player_adapter.dart';

void main() {
  setUpAll(registerPlayerAdapterFallbacks);

  late List<MockPlayerAdapter> adapters;

  MockPlayerAdapter mk({Future<void> Function()? onPrepare, int memory = 1}) {
    final a = MockPlayerAdapter();
    when(() => a.estimatedMemoryBytes).thenReturn(memory);
    when(() => a.stateNotifier).thenReturn(ValueNotifier(const PlayerState()));
    when(() => a.isReusable).thenReturn(true);
    when(() => a.videoWidget).thenReturn(const SizedBox());
    when(() => a.swapSource(any())).thenAnswer((_) async {});
    when(() => a.prepare()).thenAnswer((_) async => onPrepare?.call());
    when(() => a.play()).thenAnswer((_) async {});
    when(() => a.pause()).thenAnswer((_) async {});
    when(() => a.dispose()).thenAnswer((_) async {});
    when(() => a.setVolume(any())).thenAnswer((_) async {});
    when(() => a.setLooping(any())).thenAnswer((_) async {});
    when(() => a.setSpeed(any())).thenAnswer((_) async {});
    adapters.add(a);
    return a;
  }

  setUp(() => adapters = []);

  final videos = List.generate(
    10,
    (i) => VideoSource(url: 'https://example.com/v$i.mp4'),
  );

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 30));

  test('PlaybackConfig reaches the adapter', () async {
    final pool = VideoPool(
      config: const VideoPoolConfig(
        maxConcurrent: 1,
        preloadCount: 0,
        defaultPlaybackConfig: PlaybackConfig(
          loop: true,
          volume: 0,
          speed: 1.5,
        ),
      ),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => videos[i],
    );
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    final a = adapters.single;
    verify(() => a.setLooping(true)).called(1);
    verify(() => a.setSpeed(1.5)).called(1);
    verify(() => a.setVolume(0)).called(greaterThan(0));
    verifyNever(() => a.setVolume(1.0));
    await pool.dispose();
  });

  test('a per-index override beats the pool default', () async {
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 1, preloadCount: 0),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => videos[i],
    );
    pool.setPlaybackConfig(0, const PlaybackConfig(loop: false, speed: 2.0));
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    final a = adapters.single;
    verify(() => a.setLooping(false)).called(1);
    verify(() => a.setSpeed(2.0)).called(1);
    verify(() => a.setVolume(1.0)).called(1);

    // Changing it later applies immediately.
    pool.setPlaybackConfig(0, const PlaybackConfig(volume: 0.3));
    await settle();
    verify(() => a.setVolume(0.3)).called(1);
    await pool.dispose();
  });

  test('setMuted silences playing players and restores the volume', () async {
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 1, preloadCount: 0),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => videos[i],
    );
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    final a = adapters.single;
    clearInteractions(a);
    await pool.setMuted(true);
    expect(pool.isMuted, isTrue);
    verify(() => a.setVolume(0)).called(1);
    await pool.setMuted(false);
    verify(() => a.setVolume(1.0)).called(1);
    await pool.dispose();
  });

  test('preloadTimeout turns a hung prepare into an error', () async {
    final pool = VideoPool(
      config: const VideoPoolConfig(
        maxConcurrent: 1,
        preloadCount: 0,
        preloadTimeout: Duration(milliseconds: 20),
      ),
      adapterFactory: (_) => mk(onPrepare: () => Completer<void>().future),
      sourceResolver: (i) => videos[i],
    );
    final errors = <ErrorEvent>[];
    pool.eventStream.listen((e) {
      if (e is ErrorEvent) errors.add(e);
    });
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.error);
    expect(errors.map((e) => e.code), contains('PREPARE_TIMEOUT'));
    await pool.dispose();
  });

  test('visibilityPauseThreshold pauses with hysteresis', () async {
    final pool = VideoPool(
      config: const VideoPoolConfig(
        maxConcurrent: 1,
        preloadCount: 0,
        visibilityPlayThreshold: 0.6,
        visibilityPauseThreshold: 0.4,
      ),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => videos[i],
    );
    LifecycleState state() => pool.getEntryForIndex(0)!.lifecycleState;

    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 0.9});
    await settle();
    expect(state(), LifecycleState.playing);

    // Between the thresholds: keeps playing.
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 0.5});
    await settle();
    expect(state(), LifecycleState.playing);

    // Below the pause threshold: pauses.
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 0.3});
    await settle();
    expect(state(), LifecycleState.paused);

    // Back between the thresholds: stays paused.
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 0.5});
    await settle();
    expect(state(), LifecycleState.paused);

    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 0.7});
    await settle();
    expect(state(), LifecycleState.playing);
    await pool.dispose();
  });

  test('memoryBudgetBytes disposes idle players under pressure', () async {
    const mb = 1024 * 1024;
    final pool = VideoPool(
      config: const VideoPoolConfig(
        maxConcurrent: 4,
        preloadCount: 0,
        memoryBudgetBytes: 100 * mb,
      ),
      adapterFactory: (_) => mk(memory: 25 * mb),
      sourceResolver: (i) => videos[i],
    );
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    expect(pool.statistics.currentActive + pool.statistics.currentIdle, 4);

    // Critical pressure halves the budget to 50 MB: two idle players go.
    pool.onDeviceStatusChanged(
      thermalLevel: ThermalLevel.nominal,
      memoryPressure: MemoryPressureLevel.critical,
    );
    await settle();
    expect(pool.statistics.currentActive + pool.statistics.currentIdle, 2);
    expect(pool.getEntryForIndex(0), isNotNull, reason: 'assigned kept');

    // Relief: recovery refills, but never past the budget.
    pool.onDeviceStatusChanged(
      thermalLevel: ThermalLevel.nominal,
      memoryPressure: MemoryPressureLevel.normal,
    );
    await settle();
    expect(pool.statistics.currentActive + pool.statistics.currentIdle, 4);
    expect(pool.statistics.estimatedMemoryBytes, lessThanOrEqualTo(100 * mb));
    await pool.dispose();
  });

  testWidgets('VideoCard.playbackConfig registers an override', (tester) async {
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 1, preloadCount: 0),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => videos[i],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: VideoPoolProvider(
          pool: pool,
          child: VideoCard(
            index: 0,
            source: videos[0],
            playbackConfig: const PlaybackConfig(speed: 0.5),
          ),
        ),
      ),
    );
    expect(pool.playbackConfigFor(0).speed, 0.5);
    await tester.pumpWidget(const SizedBox());
    expect(pool.playbackConfigFor(0).speed, 1.0);
    await pool.dispose();
  });
}
