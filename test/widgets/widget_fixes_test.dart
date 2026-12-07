import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/video_pool.dart';

import '../mocks/mock_device_monitor.dart';
import '../mocks/mock_player_adapter.dart';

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

  VideoSource video(int i) => VideoSource(url: 'https://example.com/v$i.mp4');

  group('VideoPoolScope.didUpdateWidget', () {
    Widget scope({
      required VideoPoolConfig config,
      required VideoSourceResolver resolver,
      required VideoPoolController controller,
    }) => Directionality(
      textDirection: TextDirection.ltr,
      child: VideoPoolScope(
        config: config,
        adapterFactory: (_) => mk(),
        sourceResolver: resolver,
        platform: MockDeviceMonitor(),
        controller: controller,
        child: const SizedBox(),
      ),
    );

    testWidgets('a new config replaces the pool and keeps the item', (
      tester,
    ) async {
      final c = VideoPoolController();
      const first = VideoPoolConfig(maxConcurrent: 2, preloadCount: 1);
      await tester.pumpWidget(
        scope(config: first, resolver: video, controller: c),
      );
      await c.jumpTo(3);
      await tester.pumpAndSettle();
      await c.pauseAll();

      const second = VideoPoolConfig(maxConcurrent: 3, preloadCount: 1);
      await tester.pumpWidget(
        scope(config: second, resolver: video, controller: c),
      );
      await tester.pumpAndSettle();
      expect(c.isAttached, isTrue);
      expect(c.currentIndex.value, 3);
      final pool = tester
          .element(find.byType(SizedBox))
          .dependOnInheritedWidgetOfExactType<VideoPoolProvider>()!
          .pool;
      expect(pool.config, second);
      expect(pool.isSuspended, isTrue, reason: 'pause carries over');

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      c.dispose();
    });

    testWidgets('a new resolver reaches the existing pool', (tester) async {
      final c = VideoPoolController();
      const config = VideoPoolConfig(maxConcurrent: 2, preloadCount: 1);
      await tester.pumpWidget(
        scope(config: config, resolver: video, controller: c),
      );
      final before = tester
          .element(find.byType(SizedBox))
          .dependOnInheritedWidgetOfExactType<VideoPoolProvider>()!
          .pool;
      VideoSource other(int i) => VideoSource(url: 'https://cdn.test/$i.mp4');
      await tester.pumpWidget(
        scope(config: config, resolver: other, controller: c),
      );
      final after = tester
          .element(find.byType(SizedBox))
          .dependOnInheritedWidgetOfExactType<VideoPoolProvider>()!
          .pool;
      expect(identical(before, after), isTrue);
      expect(after.sourceResolver(1)!.url, 'https://cdn.test/1.mp4');
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      c.dispose();
    });
  });

  group('VideoListView', () {
    Future<VideoPoolController> pumpList(
      WidgetTester tester, {
      required bool Function(int) isVideo,
    }) async {
      final c = VideoPoolController();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: const MediaQueryData(size: Size(400, 800)),
            child: VideoPoolScope(
              config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
              adapterFactory: (_) => mk(),
              sourceResolver: (i) => isVideo(i) ? video(i) : null,
              platform: MockDeviceMonitor(),
              controller: c,
              child: VideoListView(
                itemCount: 20,
                itemExtent: 500,
                itemBuilder: (_, i) => Text('item $i'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return c;
    }

    testWidgets('starts with the most visible video, not a fake index 0', (
      tester,
    ) async {
      // Item 0 is a text post covering most of the screen; item 1 is the
      // first video.
      final c = await pumpList(tester, isVideo: (i) => i != 0);
      expect(c.currentIndex.value, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      c.dispose();
    });

    testWidgets('a ratio crossing the pause threshold reaches the pool', (
      tester,
    ) async {
      // Only item 0 is a video.
      final c = await pumpList(tester, isVideo: (i) => i == 0);
      expect(c.currentIndex.value, 0);
      final pool = tester
          .element(find.byType(VideoListView))
          .dependOnInheritedWidgetOfExactType<VideoPoolProvider>()!
          .pool;
      expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.playing);
      // 350 px: item 0 is 30% visible. Primary and the visible count stay
      // the same, but the video must pause below the 40% threshold.
      await tester.drag(find.text('item 0'), const Offset(0, -350));
      await tester.pumpAndSettle();
      expect(c.currentIndex.value, 0);
      expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.paused);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      c.dispose();
    });
  });

  group('VideoThumbnail', () {
    test('decodes at logical width times device pixel ratio', () {
      expect(VideoThumbnail.cacheWidthFor(200, 3), 600);
      expect(VideoThumbnail.cacheWidthFor(double.infinity, 3), isNull);
      expect(VideoThumbnail.cacheWidthFor(0, 2), isNull);
    });

    testWidgets('passes cacheWidth to the image', (tester) async {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(devicePixelRatio: 2.5),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Center(
              child: SizedBox(
                width: 120,
                height: 200,
                child: VideoThumbnail(thumbnailUrl: 'https://x.test/t.jpg'),
              ),
            ),
          ),
        ),
      );
      final image = tester.widget<Image>(find.byType(Image));
      final provider = image.image as ResizeImage;
      expect(provider.width, 300);
    });
  });

  group('Semantics', () {
    testWidgets('overlay announces play, pause and loading', (tester) async {
      final handle = tester.ensureSemantics();
      Future<void> show(LifecycleState state) => tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: VideoOverlay(lifecycleState: state, onTap: () {}),
        ),
      );
      await show(LifecycleState.paused);
      expect(
        tester.getSemantics(find.byType(VideoOverlay)),
        matchesSemantics(
          label: 'Play video',
          isButton: true,
          hasTapAction: true,
        ),
      );
      await show(LifecycleState.playing);
      expect(find.bySemanticsLabel('Pause video'), findsOneWidget);
      await show(LifecycleState.buffering);
      expect(find.bySemanticsLabel('Loading video'), findsOneWidget);
      handle.dispose();
    });

    testWidgets('error widget reads the error and offers retry', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(
        MaterialApp(
          home: VideoErrorWidget(errorMessage: 'Offline', onRetry: () {}),
        ),
      );
      expect(find.bySemanticsLabel('Video error: Offline'), findsOneWidget);
      expect(find.bySemanticsLabel('Tap to retry'), findsOneWidget);
      handle.dispose();
    });
  });
}
