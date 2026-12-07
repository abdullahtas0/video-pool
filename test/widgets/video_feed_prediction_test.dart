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

  final videos = List.generate(
    20,
    (i) => VideoSource(url: 'https://example.com/v$i.mp4'),
  );

  testWidgets('a fling on the feed predicts the page it lands on', (
    tester,
  ) async {
    final controller = VideoPoolController();
    final pages = <int>[];
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: VideoPoolScope(
          config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
          adapterFactory: (_) => mk(),
          sourceResolver: (i) => videos[i],
          platform: MockDeviceMonitor(),
          controller: controller,
          child: VideoFeedView(
            sources: videos,
            initialPage: 2,
            itemBuilder: (_, i, _) => Text('page $i'),
            onPageChanged: pages.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final predictions = <PredictionEvent>[];
    final sub = controller.events.listen((e) {
      if (e is PredictionEvent) predictions.add(e);
    });

    await tester.fling(find.text('page 2'), const Offset(0, -150), 3000);
    await tester.pumpAndSettle();

    expect(pages.last, 3);
    expect(predictions.first.predictedIndex, 3);
    // ignore: unawaited_futures
    sub.cancel();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    controller.dispose();
  });
}
