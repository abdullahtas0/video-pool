import 'package:material_ui/material_ui.dart';

import '../core/pool/video_pool.dart';
import 'fling_detector.dart';
import 'video_pool_provider.dart';
import 'visibility_tracker.dart';

/// Instagram-style mixed content list with video support.
///
/// Uses a [ListView.builder] with a [NotificationListener] for scroll
/// events. Integrates [VisibilityTracker] to compute intersection ratios
/// and calls [VideoPool.onVisibilityChanged] as the user scrolls.
///
/// Unlike [VideoFeedView], this supports mixed content — use [VideoCard]
/// for video items and any widget for non-video items.
class VideoListView extends StatefulWidget {
  /// Creates a [VideoListView].
  const VideoListView({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    this.physics,
    this.controller,
    this.itemExtent,
    this.padding,
    this.isVideo,
  });

  /// Total number of items in the list.
  final int itemCount;

  /// Builder for each item in the list.
  final Widget Function(BuildContext, int) itemBuilder;

  /// Custom scroll physics.
  final ScrollPhysics? physics;

  /// Optional scroll controller.
  final ScrollController? controller;

  /// Fixed item extent (height) for all items. Required for accurate
  /// visibility tracking.
  ///
  /// If null, defaults to the viewport height (assumes full-screen items).
  final double? itemExtent;

  /// Padding around the list.
  final EdgeInsetsGeometry? padding;

  /// Whether the item at an index is a video. The most visible video plays,
  /// even when a non-video item covers more of the screen.
  ///
  /// When null, an item is a video if the pool's source resolver returns a
  /// source for it.
  final bool Function(int index)? isVideo;

  @override
  State<VideoListView> createState() => _VideoListViewState();
}

class _VideoListViewState extends State<VideoListView> {
  final VisibilityTracker _visibilityTracker = const VisibilityTracker();
  final FlingDetector _fling = FlingDetector();
  ScrollController? _ownController;

  ScrollController get _controller =>
      widget.controller ?? (_ownController ??= ScrollController());

  @override
  void initState() {
    super.initState();
    // Report what is actually on screen once the list has laid out, so the
    // first video plays without waiting for a scroll.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controller.hasClients) return;
      _report(_controller.position);
    });
  }

  @override
  void dispose() {
    _ownController?.dispose();
    super.dispose();
  }

  bool _isVideo(VideoPool pool, int index) {
    final predicate = widget.isVideo;
    if (predicate != null) return predicate(index);
    try {
      return pool.sourceResolver(index) != null;
    } catch (_) {
      return false;
    }
  }

  void _report(ScrollMetrics metrics) {
    final pool = VideoPoolProvider.maybeOf(context);
    if (pool == null) return;
    final extent = widget.itemExtent ?? metrics.viewportDimension;
    var update = _visibilityTracker.computeMetricsVisibility(
      metrics: metrics,
      itemCount: widget.itemCount,
      itemExtent: extent,
      isCandidate: (i) => _isVideo(pool, i),
    );
    if (update.primaryIndex < 0) {
      // No video on screen: make the most visible item primary so the
      // pool stops the video that scrolled away.
      update = _visibilityTracker.computeMetricsVisibility(
        metrics: metrics,
        itemCount: widget.itemCount,
        itemExtent: extent,
      );
      if (update.primaryIndex < 0) return;
    }
    // Every change goes to the pool; its threshold state machine filters
    // updates that change nothing.
    pool.onVisibilityChanged(
      primaryIndex: update.primaryIndex,
      visibilityRatios: {
        for (final e in update.visibilityRatios.entries)
          if (_isVideo(pool, e.key)) e.key: e.value,
      },
      itemCount: widget.itemCount,
    );
  }

  @override
  Widget build(BuildContext context) {
    void track(PointerEvent e) => _fling.onPointer(e, context);
    return Listener(
      onPointerDown: track,
      onPointerMove: track,
      onPointerUp: track,
      onPointerCancel: track,
      child: NotificationListener<ScrollNotification>(
        onNotification: _onScroll,
        child: ListView.builder(
          controller: _controller,
          physics: widget.physics,
          itemCount: widget.itemCount,
          itemExtent: widget.itemExtent,
          padding: widget.padding,
          itemBuilder: widget.itemBuilder,
        ),
      ),
    );
  }

  bool _onScroll(ScrollNotification notification) {
    final pool = VideoPoolProvider.maybeOf(context);
    if (pool == null) return false;
    if (notification.depth != 0) return false;

    final extent = widget.itemExtent ?? notification.metrics.viewportDimension;
    _report(notification.metrics);

    // When the finger lifts, predict where the fling lands.
    final fling = _fling.onNotification(notification);
    if (fling != null) {
      pool.onScrollUpdate(
        position: fling.position,
        velocity: fling.velocity,
        itemExtent: extent,
        itemCount: widget.itemCount,
      );
    }

    return false;
  }
}
