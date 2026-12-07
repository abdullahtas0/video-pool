import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/video_pool.dart';

import '../mocks/mock_player_adapter.dart';

void main() {
  setUpAll(registerPlayerAdapterFallbacks);

  testWidgets('adapter error shows VideoErrorWidget and retry re-plays', (
    tester,
  ) async {
    final state = ValueNotifier(const PlayerState());
    final adapter = MockPlayerAdapter();
    var swaps = 0;
    when(() => adapter.estimatedMemoryBytes).thenReturn(1);
    when(() => adapter.stateNotifier).thenReturn(state);
    when(() => adapter.isReusable).thenReturn(true);
    when(() => adapter.videoWidget).thenReturn(const SizedBox());
    when(() => adapter.swapSource(any())).thenAnswer((_) async => swaps++);
    when(() => adapter.prepare()).thenAnswer((_) async {});
    when(() => adapter.play()).thenAnswer((_) async {});
    when(() => adapter.pause()).thenAnswer((_) async {});
    when(() => adapter.dispose()).thenAnswer((_) async {});
    when(() => adapter.setVolume(any())).thenAnswer((_) async {});
    when(() => adapter.setLooping(any())).thenAnswer((_) async {});
    when(() => adapter.setSpeed(any())).thenAnswer((_) async {});

    const source = VideoSource(url: 'https://example.com/v.mp4');
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 1, preloadCount: 0),
      adapterFactory: (_) => adapter,
      sourceResolver: (_) => source,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: VideoPoolProvider(
          pool: pool,
          child: const VideoCard(index: 0, source: source),
        ),
      ),
    );
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await tester.pumpAndSettle();
    expect(find.byType(VideoErrorWidget), findsNothing);

    state.value = const PlayerState(
      phase: PlaybackPhase.error,
      errorMessage: 'HTTP 404',
    );
    await tester.pumpAndSettle();
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.error);
    expect(find.byType(VideoErrorWidget), findsOneWidget);

    state.value = const PlayerState();
    final swapsBefore = swaps;
    await tester.tap(find.text('Tap to retry'));
    await tester.pumpAndSettle();
    expect(swaps, greaterThan(swapsBefore), reason: 'retry reloads the source');
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.playing);

    await tester.pumpWidget(const SizedBox());
    await pool.dispose();
  });

  testWidgets('buffering shows the buffering overlay', (tester) async {
    final state = ValueNotifier(const PlayerState());
    final adapter = MockPlayerAdapter();
    when(() => adapter.estimatedMemoryBytes).thenReturn(1);
    when(() => adapter.stateNotifier).thenReturn(state);
    when(() => adapter.isReusable).thenReturn(true);
    when(() => adapter.videoWidget).thenReturn(const SizedBox());
    when(() => adapter.swapSource(any())).thenAnswer((_) async {});
    when(() => adapter.prepare()).thenAnswer((_) async {});
    when(() => adapter.play()).thenAnswer((_) async {});
    when(() => adapter.pause()).thenAnswer((_) async {});
    when(() => adapter.dispose()).thenAnswer((_) async {});
    when(() => adapter.setVolume(any())).thenAnswer((_) async {});
    when(() => adapter.setLooping(any())).thenAnswer((_) async {});
    when(() => adapter.setSpeed(any())).thenAnswer((_) async {});
    const source = VideoSource(url: 'https://example.com/v.mp4');
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 1, preloadCount: 0),
      adapterFactory: (_) => adapter,
      sourceResolver: (_) => source,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: VideoPoolProvider(
          pool: pool,
          child: const VideoCard(index: 0, source: source),
        ),
      ),
    );
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await tester.pumpAndSettle();
    state.value = const PlayerState(phase: PlaybackPhase.buffering);
    await tester.pump();
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.buffering);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    state.value = const PlayerState(phase: PlaybackPhase.playing);
    await tester.pump();
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.playing);
    await tester.pumpWidget(const SizedBox());
    await pool.dispose();
  });
}
