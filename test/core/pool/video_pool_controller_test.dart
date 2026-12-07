import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/video_pool.dart';

import '../../mocks/mock_device_monitor.dart';
import '../../mocks/mock_player_adapter.dart';

void main() {
  setUpAll(registerPlayerAdapterFallbacks);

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
    return a;
  }

  final videos = List.generate(
    10,
    (i) => VideoSource(url: 'https://example.com/v$i.mp4'),
  );

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 30));

  VideoPool newPool() => VideoPool(
    config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
    adapterFactory: (_) => mk(),
    sourceResolver: (i) => videos[i],
  );

  group('VideoPoolController without a pool', () {
    test('methods throw a StateError that explains how to attach', () {
      final c = VideoPoolController();
      expect(c.isAttached, isFalse);
      expect(c.currentIndex.value, -1);
      expect(() => c.metrics, throwsStateError);
      expect(c.pauseAll, throwsStateError);
      expect(() => c.jumpTo(1), throwsStateError);
      c.dispose();
    });
  });

  group('VideoPoolController attached to a pool', () {
    late VideoPool pool;
    late VideoPoolController c;

    setUp(() {
      pool = newPool();
      c = VideoPoolController()..attach(pool);
    });

    tearDown(() async {
      c.dispose();
      await pool.dispose();
    });

    test('jumpTo without a feed view makes the index primary', () async {
      final seen = <int>[];
      c.currentIndex.addListener(() => seen.add(c.currentIndex.value));
      await c.jumpTo(3);
      await settle();
      expect(c.currentIndex.value, 3);
      expect(seen, [3]);
      expect(pool.getEntryForIndex(3)!.lifecycleState, LifecycleState.playing);
      expect(() => c.jumpTo(-1), throwsRangeError);
    });

    test('pauseAll, resume and setMuted reach the pool', () async {
      await c.jumpTo(0);
      await settle();
      await c.pauseAll();
      expect(pool.isSuspended, isTrue);
      expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.paused);
      await c.resume();
      await settle();
      expect(pool.isSuspended, isFalse);
      expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.playing);
      await c.setMuted(true);
      expect(c.isMuted, isTrue);
    });

    test('events and metrics come from the pool', () async {
      final events = <PoolEvent>[];
      final sub = c.events.listen(events.add);
      await c.jumpTo(0);
      await settle();
      expect(events, isNotEmpty);
      expect(c.metrics.totalEvents, greaterThan(0));
      await sub.cancel();
    });

    test('detach resets the index and stops forwarding', () async {
      await c.jumpTo(2);
      await settle();
      c.detach();
      expect(c.isAttached, isFalse);
      expect(c.currentIndex.value, -1);
      final events = <PoolEvent>[];
      final sub = c.events.listen(events.add);
      pool.onVisibilityChanged(primaryIndex: 5, visibilityRatios: {5: 1.0});
      await settle();
      expect(events, isEmpty);
      expect(c.currentIndex.value, -1);
      await sub.cancel();
    });
  });

  group('VideoPoolController with widgets', () {
    testWidgets('scope attaches it and jumpTo scrolls the feed', (
      tester,
    ) async {
      final c = VideoPoolController();
      final pages = <int>[];
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: VideoPoolScope(
            config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
            adapterFactory: (_) => mk(),
            sourceResolver: (i) => videos[i],
            platform: MockDeviceMonitor(),
            controller: c,
            child: VideoFeedView(
              sources: videos,
              controller: c,
              itemBuilder: (_, i, _) => Text('page $i'),
              onPageChanged: pages.add,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(c.isAttached, isTrue);
      expect(c.currentIndex.value, 0);

      await c.jumpTo(4);
      await tester.pumpAndSettle();
      expect(find.text('page 4'), findsOneWidget);
      expect(pages, contains(4));
      expect(c.currentIndex.value, 4);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(c.isAttached, isFalse);
      c.dispose();
    });
  });
}
