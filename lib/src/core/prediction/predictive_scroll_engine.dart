import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// The result of a scroll destination prediction.
///
/// Contains the predicted target index, a confidence score, and an estimated
/// time of arrival in milliseconds.
class PredictionResult {
  /// Creates a prediction result.
  const PredictionResult({
    required this.targetIndex,
    required this.confidence,
    required this.estimatedArrivalMs,
  });

  /// The predicted feed index the scroll will settle on.
  final int targetIndex;

  /// Confidence in this prediction, from 0.0 (no confidence) to 1.0 (certain).
  ///
  /// Higher velocities produce lower confidence because the user is more
  /// likely to tap to stop or change direction.
  final double confidence;

  /// Estimated time until the scroll reaches [targetIndex], in milliseconds.
  final int estimatedArrivalMs;
}

/// A stateless engine that predicts where a fling will stop.
///
/// It runs Flutter's own ballistic simulation for the platform's scroll
/// physics (`ClampingScrollPhysics` on Android and desktop,
/// `BouncingScrollPhysics` on iOS and macOS), wrapped in
/// [PageScrollPhysics] for paged feeds, so the predicted resting position
/// is the one the scroll view will actually reach for that release
/// velocity.
///
/// This engine is intentionally stateless: it takes a snapshot of scroll
/// metrics and returns a prediction. Stateful tracking (e.g. stabilization,
/// emission) belongs in [VideoPool].
class PredictiveScrollEngine {
  /// Creates a predictive scroll engine.
  const PredictiveScrollEngine();

  /// Predict where the scroll will stop after a fling.
  ///
  /// Returns `null` if prediction is not meaningful (velocity too low or
  /// invalid metrics).
  ///
  /// Parameters:
  /// - [position]: scroll offset in pixels at release.
  /// - [velocity]: release velocity in pixels/second (positive = towards
  ///   higher indices).
  /// - [itemExtent]: height (or width) of each item in pixels.
  /// - [itemCount]: total number of items in the feed.
  /// - [paged]: whether the scroll view snaps to pages (`PageView`). Paged
  ///   targets are limited to the pages next to [position].
  /// - [platform]: overrides [defaultTargetPlatform] for physics selection.
  PredictionResult? predict({
    required double position,
    required double velocity,
    required double itemExtent,
    required int itemCount,
    bool paged = false,
    TargetPlatform? platform,
  }) {
    if (itemExtent <= 0 || itemCount <= 0) return null;

    // Low velocity = user is dragging slowly, adjacent preload is sufficient.
    if (velocity.abs() < itemExtent * 0.5) return null;

    final physics = _physicsFor(platform ?? defaultTargetPlatform, paged);
    final (finalPosition, durationSec) = _settle(
      physics,
      position: position,
      velocity: velocity,
      itemExtent: itemExtent,
      itemCount: itemCount,
    );

    var targetIndex = (finalPosition / itemExtent).round();
    if (paged) {
      // A page view moves at most one page from where the finger left it.
      final page = position / itemExtent;
      final low = velocity > 0 ? page.floor() : page.ceil() - 1;
      targetIndex = targetIndex.clamp(low, low + 1);
    }
    targetIndex = targetIndex.clamp(0, itemCount - 1);

    // Confidence based on velocity magnitude: very fast flings are more
    // likely to be interrupted by a tap.
    final normalizedVelocity =
        velocity.abs() / (itemExtent * 10); // 10 pages/sec = very fast
    final confidence = (1.0 - normalizedVelocity.clamp(0.0, 0.8)).clamp(
      0.2,
      0.95,
    );

    return PredictionResult(
      targetIndex: targetIndex,
      confidence: confidence,
      estimatedArrivalMs: (durationSec * 1000).round(),
    );
  }

  static ScrollPhysics _physicsFor(TargetPlatform platform, bool paged) {
    final ScrollPhysics base = switch (platform) {
      TargetPlatform.iOS ||
      TargetPlatform.macOS => const BouncingScrollPhysics(),
      TargetPlatform.android ||
      TargetPlatform.fuchsia ||
      TargetPlatform.linux ||
      TargetPlatform.windows => const ClampingScrollPhysics(),
    };
    return paged ? const PageScrollPhysics().applyTo(base) : base;
  }

  /// Runs the ballistic simulation to rest; returns (position, seconds).
  static (double, double) _settle(
    ScrollPhysics physics, {
    required double position,
    required double velocity,
    required double itemExtent,
    required int itemCount,
  }) {
    final metrics = FixedScrollMetrics(
      minScrollExtent: 0,
      maxScrollExtent: itemExtent * (itemCount - 1),
      pixels: position,
      viewportDimension: itemExtent,
      axisDirection: AxisDirection.down,
      devicePixelRatio: 1,
    );
    final simulation = physics.createBallisticSimulation(metrics, velocity);
    if (simulation == null) return (position, 0);
    const step = 1 / 60;
    const maxSeconds = 10.0;
    var t = 0.0;
    while (!simulation.isDone(t) && t < maxSeconds) {
      t += step;
    }
    return (simulation.x(t), t);
  }
}
