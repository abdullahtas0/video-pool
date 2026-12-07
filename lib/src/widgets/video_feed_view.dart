import 'package:material_ui/material_ui.dart';

import '../core/models/playback_config.dart';
import '../core/models/video_source.dart';
import '../core/pool/video_pool_controller.dart';
import 'video_card.dart';
import 'video_pool_provider.dart';
import 'visibility_tracker.dart';

/// TikTok/Reels style full-screen vertical video feed.
///
/// Uses a [PageView.builder] for snapping full-screen video pages.
/// Integrates with [VisibilityTracker] to compute which page is primary
/// and calls [VideoPool.onVisibilityChanged] on page transitions.
///
/// Each page renders a [VideoCard] by default, or uses a custom
/// [itemBuilder] if provided.
class VideoFeedView extends StatefulWidget {
  /// Creates a [VideoFeedView].
  const VideoFeedView({
    super.key,
    required this.sources,
    this.playbackConfig,
    this.physics,
    this.itemBuilder,
    this.scrollDirection = Axis.vertical,
    this.initialPage = 0,
    this.onPageChanged,
    this.controller,
  });

  /// The list of video sources to display.
  final List<VideoSource> sources;

  /// Optional playback configuration applied to all video cards.
  final PlaybackConfig? playbackConfig;

  /// Custom scroll physics for the page view.
  final ScrollPhysics? physics;

  /// Custom item builder. If null, a default [VideoCard] is used.
  ///
  /// The builder receives the build context, item index, and video source.
  final Widget Function(BuildContext, int, VideoSource)? itemBuilder;

  /// The scroll direction of the feed.
  final Axis scrollDirection;

  /// The initial page to display.
  final int initialPage;

  /// Called when the page changes.
  final ValueChanged<int>? onPageChanged;

  /// Optional controller whose [VideoPoolController.jumpTo] scrolls this
  /// feed.
  final VideoPoolController? controller;

  @override
  State<VideoFeedView> createState() => _VideoFeedViewState();
}

class _VideoFeedViewState extends State<VideoFeedView> {
  late PageController _controller;
  final VisibilityTracker _visibilityTracker = const VisibilityTracker();
  int _currentPage = 0;
  double _lastPosition = 0.0;
  DateTime _lastPositionTime = DateTime.now();
  bool _isDragging = false;

  @override
  void initState() {
    super.initState();
    _currentPage = widget.initialPage;
    _controller = PageController(initialPage: widget.initialPage);
    widget.controller?.registerPager(_goTo);

    // Trigger initial visibility after the first frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _notifyVisibility(_currentPage);
    });
  }

  @override
  void didUpdateWidget(VideoFeedView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller?.unregisterPager(_goTo);
      widget.controller?.registerPager(_goTo);
    }
  }

  @override
  void dispose() {
    widget.controller?.unregisterPager(_goTo);
    _controller.dispose();
    super.dispose();
  }

  Future<void> _goTo(int index, {bool animate = false}) async {
    if (!_controller.hasClients || widget.sources.isEmpty) return;
    final target = index.clamp(0, widget.sources.length - 1);
    if (animate) {
      await _controller.animateToPage(
        target,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
      );
    } else {
      _controller.jumpToPage(target);
    }
  }

  void _notifyVisibility(int pageIndex) {
    final pool = VideoPoolProvider.maybeOf(context);
    if (pool == null) return;

    final update = _visibilityTracker.computePageVisibility(
      page: pageIndex.toDouble(),
      itemCount: widget.sources.length,
    );

    pool.onVisibilityChanged(
      primaryIndex: update.primaryIndex,
      visibilityRatios: update.visibilityRatios,
      itemCount: widget.sources.length,
    );
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (_controller.hasClients && _controller.page != null) {
          final page = _controller.page!;
          final update = _visibilityTracker.computePageVisibility(
            page: page,
            itemCount: widget.sources.length,
          );

          // No widget-level guard needed — pool-level threshold state
          // machine (VideoPool.onVisibilityChanged) filters redundant
          // calls at near-zero cost.
          final pool = VideoPoolProvider.maybeOf(context);
          pool?.onVisibilityChanged(
            primaryIndex: update.primaryIndex,
            visibilityRatios: update.visibilityRatios,
            itemCount: widget.sources.length,
          );
        }

        // Track drag state for velocity estimation.
        if (notification is ScrollStartNotification) {
          _isDragging = notification.dragDetails != null;
          _lastPosition = notification.metrics.pixels;
          _lastPositionTime = DateTime.now();
        } else if (notification is ScrollEndNotification && _isDragging) {
          // Drag ended — compute velocity from position delta.
          final now = DateTime.now();
          final dt = now.difference(_lastPositionTime).inMilliseconds;
          if (dt > 0) {
            final velocity =
                (notification.metrics.pixels - _lastPosition) /
                dt *
                1000; // pixels/sec
            if (velocity.abs() > 0) {
              final pool = VideoPoolProvider.maybeOf(context);
              pool?.onScrollUpdate(
                position: notification.metrics.pixels,
                velocity: velocity,
                itemExtent: notification.metrics.viewportDimension,
                itemCount: widget.sources.length,
              );
            }
          }
          _isDragging = false;
        }

        return false;
      },
      child: PageView.builder(
        controller: _controller,
        scrollDirection: widget.scrollDirection,
        physics: widget.physics,
        itemCount: widget.sources.length,
        onPageChanged: (page) {
          _currentPage = page;
          _notifyVisibility(page);
          widget.onPageChanged?.call(page);
        },
        itemBuilder: (context, index) {
          if (widget.itemBuilder != null) {
            return widget.itemBuilder!(context, index, widget.sources[index]);
          }
          return VideoCard(
            index: index,
            source: widget.sources[index],
            playbackConfig: widget.playbackConfig,
          );
        },
      ),
    );
  }
}
