import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_pool/src/core/prediction/predictive_scroll_engine.dart';
import 'package:video_pool/src/widgets/fling_detector.dart';

/// The prediction made at release must match where the real scroll view
/// comes to rest.
void main() {
  const engine = PredictiveScrollEngine();
  const extent = 600.0;
  const count = 50;

  Future<(int predicted, int landed)> flingAndCompare(
    WidgetTester tester, {
    required bool paged,
    required double distance,
    required double speed,
    int startPage = 3,
  }) async {
    final detector = FlingDetector();
    final controller = paged
        ? PageController(initialPage: startPage)
        : ScrollController(initialScrollOffset: startPage * extent);
    int? predicted;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox(
            height: extent,
            width: 300,
            child: Builder(
              builder: (context) => Listener(
                onPointerDown: (e) => detector.onPointer(e, context),
                onPointerMove: (e) => detector.onPointer(e, context),
                onPointerUp: (e) => detector.onPointer(e, context),
                child: NotificationListener<ScrollNotification>(
                  onNotification: (n) {
                    final v = detector.onNotification(n);
                    if (v != null) {
                      predicted = engine
                          .predict(
                            position: v.position,
                            velocity: v.velocity,
                            itemExtent: extent,
                            itemCount: count,
                            paged: paged,
                          )
                          ?.targetIndex;
                    }
                    return false;
                  },
                  child: paged
                      ? PageView.builder(
                          controller: controller as PageController,
                          scrollDirection: Axis.vertical,
                          itemCount: count,
                          itemBuilder: (_, i) => Text('item $i'),
                        )
                      : ListView.builder(
                          controller: controller,
                          itemExtent: extent,
                          itemCount: count,
                          itemBuilder: (_, i) => Text('item $i'),
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.fling(
      find.text('item $startPage'),
      Offset(0, -distance),
      speed,
    );
    await tester.pumpAndSettle();
    final landed = (controller.offset / extent).round();
    controller.dispose();
    expect(predicted, isNotNull, reason: 'no prediction was made');
    return (predicted!, landed);
  }

  final platforms = TargetPlatformVariant({
    TargetPlatform.android,
    TargetPlatform.iOS,
  });
  {
    {
      for (final speed in [1500.0, 4000.0, 9000.0]) {
        testWidgets('PageView fling at $speed px/s', (tester) async {
          final (predicted, landed) = await flingAndCompare(
            tester,
            paged: true,
            distance: 150,
            speed: speed,
          );
          expect(landed, 4);
          expect(predicted, landed);
        }, variant: platforms);

        testWidgets('ListView fling at $speed px/s', (tester) async {
          final (predicted, landed) = await flingAndCompare(
            tester,
            paged: false,
            distance: 200,
            speed: speed,
          );
          expect(predicted, landed);
        }, variant: platforms);
      }
    }
  }
}
