import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/video_pool.dart';

import '../mocks/mock_device_monitor.dart';
import '../mocks/mock_player_adapter.dart';

class _FocusCountingMonitor extends MockDeviceMonitor {
  int focusRequests = 0;

  @override
  Future<bool> requestAudioFocus() async {
    focusRequests++;
    return true;
  }
}

void main() {
  setUpAll(registerPlayerAdapterFallbacks);

  late List<MockPlayerAdapter> adapters;

  MockPlayerAdapter mk() {
    final a = MockPlayerAdapter();
    when(() => a.estimatedMemoryBytes).thenReturn(1);
    when(() => a.stateNotifier).thenReturn(ValueNotifier(const PlayerState()));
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
    adapters.add(a);
    return a;
  }

  setUp(() => adapters = []);

  final videos = List.generate(
    5,
    (i) => VideoSource(url: 'https://example.com/v$i.mp4'),
  );

  Future<VideoPool> pumpScope(
    WidgetTester tester,
    VideoPoolPlatform platform, {
    VideoPoolConfig config = const VideoPoolConfig(
      maxConcurrent: 2,
      preloadCount: 1,
    ),
  }) async {
    late VideoPool pool;
    await tester.pumpWidget(
      VideoPoolScope(
        config: config,
        adapterFactory: (_) => mk(),
        sourceResolver: (i) => videos[i],
        platform: platform,
        child: Builder(
          builder: (context) {
            pool = VideoPoolProvider.of(context);
            return const SizedBox();
          },
        ),
      ),
    );
    return pool;
  }

  testWidgets('backgrounding pauses every player; resuming plays the primary', (
    tester,
  ) async {
    final platform = _FocusCountingMonitor();
    final pool = await pumpScope(tester, platform);

    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await tester.pumpAndSettle();
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.playing);
    expect(platform.focusRequests, 1, reason: 'focus requested on first play');

    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    for (final a in adapters) {
      final entry = [0, 1]
          .map(pool.getEntryForIndex)
          .firstWhere((e) => e?.adapter == a, orElse: () => null);
      expect(entry?.lifecycleState, isNot(LifecycleState.playing));
    }
    final primary = pool.getEntryForIndex(0)!.adapter as MockPlayerAdapter;
    verify(() => primary.pause()).called(greaterThan(0));
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.paused);

    clearInteractions(primary);
    for (final state in const [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.playing);
    verify(() => primary.play()).called(1);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('audio focus loss pauses and regain resumes', (tester) async {
    final platform = MockDeviceMonitor();
    final pool = await pumpScope(tester, platform);
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await tester.pumpAndSettle();

    platform.emitAudioFocusChange(false);
    await tester.pumpAndSettle();
    expect(pool.isSuspended, isTrue);
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.paused);

    platform.emitAudioFocusChange(true);
    await tester.pumpAndSettle();
    expect(pool.isSuspended, isFalse);
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.playing);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('device status reaches the pool', (tester) async {
    final platform = MockDeviceMonitor();
    final pool = await pumpScope(tester, platform);
    final events = <PoolEvent>[];
    final sub = pool.eventStream.listen(events.add);
    await tester.pumpAndSettle();
    platform.emitSimpleStatus(thermalLevel: ThermalLevel.serious);
    await tester.pumpAndSettle();
    expect(events.whereType<ThrottleEvent>(), isNotEmpty);
    // ignore: unawaited_futures
    sub.cancel();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('repeated identical device status emits one ThrottleEvent', (
    tester,
  ) async {
    final platform = MockDeviceMonitor();
    final pool = await pumpScope(tester, platform);
    final events = <PoolEvent>[];
    final sub = pool.eventStream.listen(events.add);
    await tester.pumpAndSettle();
    for (var i = 0; i < 5; i++) {
      platform.emitSimpleStatus(thermalLevel: ThermalLevel.serious);
      await tester.pumpAndSettle();
    }
    expect(events.whereType<ThrottleEvent>(), hasLength(1));
    platform.emitSimpleStatus(thermalLevel: ThermalLevel.nominal);
    await tester.pumpAndSettle();
    expect(events.whereType<ThrottleEvent>(), hasLength(2));
    // ignore: unawaited_futures
    sub.cancel();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('iOS audio category from the config reaches the platform', (
    tester,
  ) async {
    final platform = _FocusCountingMonitor();
    final pool = await pumpScope(
      tester,
      platform,
      config: const VideoPoolConfig(
        maxConcurrent: 2,
        preloadCount: 1,
        iosAudioCategory: IosAudioCategory.ambient,
      ),
    );
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await tester.pumpAndSettle();
    expect(platform.focusRequests, 1);
    expect(platform.iosAudioCategory, IosAudioCategory.ambient);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
}
