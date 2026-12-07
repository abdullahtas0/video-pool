import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_pool/src/core/prediction/predictive_scroll_engine.dart';

void main() {
  const engine = PredictiveScrollEngine();
  const itemExtent = 800.0; // typical phone screen height
  const itemCount = 100;

  group('PredictiveScrollEngine', () {
    test('returns null for low velocity', () {
      final result = engine.predict(
        position: 0.0,
        velocity: 100.0, // well below 0.5 * 800 = 400
        itemExtent: itemExtent,
        itemCount: itemCount,
        platform: TargetPlatform.android,
      );

      expect(result, isNull);
    });

    test('returns null for zero velocity', () {
      final result = engine.predict(
        position: 800.0,
        velocity: 0.0,
        itemExtent: itemExtent,
        itemCount: itemCount,
        platform: TargetPlatform.android,
      );

      expect(result, isNull);
    });

    test('returns null for invalid itemExtent', () {
      final result = engine.predict(
        position: 0.0,
        velocity: 5000.0,
        itemExtent: 0.0,
        itemCount: itemCount,
        platform: TargetPlatform.android,
      );

      expect(result, isNull);
    });

    test('returns null for zero itemCount', () {
      final result = engine.predict(
        position: 0.0,
        velocity: 5000.0,
        itemExtent: itemExtent,
        itemCount: 0,
        platform: TargetPlatform.android,
      );

      expect(result, isNull);
    });

    test('predicts target index for moderate velocity', () {
      final result = engine.predict(
        position: 0.0,
        velocity: 3000.0, // moderate forward scroll
        itemExtent: itemExtent,
        itemCount: itemCount,
        platform: TargetPlatform.android,
      );

      expect(result, isNotNull);
      expect(result!.targetIndex, greaterThan(0));
      expect(result.targetIndex, lessThan(itemCount));
      expect(result.confidence, greaterThan(0.0));
      expect(result.confidence, lessThanOrEqualTo(1.0));
      expect(result.estimatedArrivalMs, greaterThan(0));
    });

    test('clamps to valid range (0 to itemCount-1)', () {
      // Very high velocity that would overshoot.
      final result = engine.predict(
        position: 79000.0, // near end
        velocity: 50000.0,
        itemExtent: itemExtent,
        itemCount: itemCount,
        platform: TargetPlatform.android,
      );

      expect(result, isNotNull);
      expect(result!.targetIndex, lessThanOrEqualTo(itemCount - 1));
      expect(result.targetIndex, greaterThanOrEqualTo(0));
    });

    test('clamps to 0 for large negative velocity at start', () {
      final result = engine.predict(
        position: 800.0, // at index 1
        velocity: -50000.0,
        itemExtent: itemExtent,
        itemCount: itemCount,
        platform: TargetPlatform.android,
      );

      expect(result, isNotNull);
      expect(result!.targetIndex, 0);
    });

    test('negative velocity predicts backward scroll', () {
      final result = engine.predict(
        position: 8000.0, // at index 10
        velocity: -3000.0,
        itemExtent: itemExtent,
        itemCount: itemCount,
        platform: TargetPlatform.android,
      );

      expect(result, isNotNull);
      // Should predict an index lower than current position / itemExtent.
      expect(result!.targetIndex, lessThan(10));
    });

    test('confidence decreases with higher velocity', () {
      final slowResult = engine.predict(
        position: 0.0,
        velocity: 500.0, // just above threshold (400)
        itemExtent: itemExtent,
        itemCount: itemCount,
        platform: TargetPlatform.android,
      );

      final fastResult = engine.predict(
        position: 0.0,
        velocity: 6000.0,
        itemExtent: itemExtent,
        itemCount: itemCount,
        platform: TargetPlatform.android,
      );

      expect(slowResult, isNotNull);
      expect(fastResult, isNotNull);
      expect(slowResult!.confidence, greaterThan(fastResult!.confidence));
    });

    test('paged targets stay within one page of the release point', () {
      for (final velocity in [500.0, 3000.0, 20000.0]) {
        final forward = engine.predict(
          position: 5 * itemExtent + 100,
          velocity: velocity,
          itemExtent: itemExtent,
          itemCount: itemCount,
          paged: true,
          platform: TargetPlatform.android,
        );
        expect(forward!.targetIndex, 6, reason: 'v=$velocity');
        final back = engine.predict(
          position: 5 * itemExtent - 100,
          velocity: -velocity,
          itemExtent: itemExtent,
          itemCount: itemCount,
          paged: true,
          platform: TargetPlatform.iOS,
        );
        expect(back!.targetIndex, 4, reason: 'v=-$velocity');
      }
    });

    test('both platform physics predict a forward landing', () {
      const velocity = 5000.0;
      final ios = engine.predict(
        position: 0,
        velocity: velocity,
        itemExtent: itemExtent,
        itemCount: itemCount,
        platform: TargetPlatform.iOS,
      );
      final android = engine.predict(
        position: 0,
        velocity: velocity,
        itemExtent: itemExtent,
        itemCount: itemCount,
        platform: TargetPlatform.android,
      );
      expect(ios!.targetIndex, greaterThan(0));
      expect(android!.targetIndex, greaterThan(0));
      expect(ios.estimatedArrivalMs, greaterThan(0));
      expect(android.estimatedArrivalMs, greaterThan(0));
    });
  });
}
