import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// Measures a drag's release velocity the way the scroll view does and
/// reports it when the drag turns into a fling.
///
/// Feed it the pointer events over the scroll view ([onPointer]) and every
/// [ScrollNotification] ([onNotification]). Pointer moves go through the
/// same velocity tracker the scroll view uses (from [ScrollConfiguration]),
/// so the velocity matches the one that starts the ballistic scroll. The
/// first scroll update without drag details after a release is the start of
/// that fling; [onNotification] then returns the velocity in pixels/second
/// along the scroll offset (positive towards higher offsets) and the scroll
/// offset at release, where the ballistic simulation starts.
class FlingDetector {
  /// Creates a detector; velocities are clamped like a drag gesture's.
  FlingDetector({
    this.minFlingVelocity = kMinFlingVelocity,
    this.maxFlingVelocity = kMaxFlingVelocity,
  });

  /// Releases slower than this are not flings.
  final double minFlingVelocity;

  /// Releases faster than this are clamped, as the scroll view does.
  final double maxFlingVelocity;

  VelocityTracker? _tracker;
  int? _pointer;
  Offset? _release;
  bool _dragging = false;
  double _releasePixels = 0;

  /// Records pointer events over the scroll view.
  void onPointer(PointerEvent event, BuildContext context) {
    switch (event) {
      case PointerDownEvent():
        if (_pointer != null) return;
        _pointer = event.pointer;
        _release = null;
        _tracker = ScrollConfiguration.of(context).velocityTrackerBuilder(
          context,
        )(event)..addPosition(event.timeStamp, event.position);
      case PointerMoveEvent():
        if (event.pointer == _pointer && !event.synthesized) {
          _tracker?.addPosition(event.timeStamp, event.position);
        }
      case PointerUpEvent():
        if (event.pointer != _pointer) return;
        // Like the drag recognizer, the up event itself is not sampled.
        _release = _tracker
            ?.getVelocity()
            .clampMagnitude(minFlingVelocity, maxFlingVelocity)
            .pixelsPerSecond;
        _tracker = null;
        _pointer = null;
      case PointerCancelEvent():
        if (event.pointer != _pointer) return;
        _tracker = null;
        _pointer = null;
        _release = null;
      default:
        break;
    }
  }

  /// Returns the release velocity and offset when [notification] is the
  /// first update of a fling, otherwise `null`.
  ({double velocity, double position})? onNotification(
    ScrollNotification notification,
  ) {
    if (notification is ScrollStartNotification) {
      _dragging = notification.dragDetails != null;
      _releasePixels = notification.metrics.pixels;
      return null;
    }
    if (notification is ScrollEndNotification) {
      _dragging = false;
      return null;
    }
    if (notification is! ScrollUpdateNotification) return null;
    if (notification.dragDetails != null) {
      _dragging = true;
      _releasePixels = notification.metrics.pixels;
      return null;
    }
    if (!_dragging) return null;
    _dragging = false;
    final release = _release;
    _release = null;
    if (release == null) return null;
    // Moving the finger up/left scrolls towards higher offsets.
    final along = switch (notification.metrics.axisDirection) {
      AxisDirection.down => -release.dy,
      AxisDirection.up => release.dy,
      AxisDirection.right => -release.dx,
      AxisDirection.left => release.dx,
    };
    if (along.abs() < minFlingVelocity) return null;
    return (velocity: along, position: _releasePixels);
  }
}
