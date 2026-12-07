import 'dart:async';

import 'package:flutter/foundation.dart';

import '../events/metrics_snapshot.dart';
import '../events/pool_event.dart';
import 'video_pool.dart';

/// Moves a feed to [index]. Registered by the scroll view that shows the
/// pool's items (for example `VideoFeedView`).
typedef VideoPoolPager = Future<void> Function(int index, {bool animate});

/// Drives a [VideoPool] from app code without reaching into its internals.
///
/// Create one, hand it to `VideoPoolScope(controller: ...)` (or call
/// [attach] for a pool you build yourself) and to `VideoFeedView` so that
/// [jumpTo] can move the feed. The controller has no dependency on any
/// state-management library: it exposes a [ValueListenable] and a [Stream].
///
/// ```dart
/// final controller = VideoPoolController();
///
/// VideoPoolScope(
///   controller: controller,
///   // ...
///   child: VideoFeedView(sources: videos, controller: controller),
/// );
///
/// controller.currentIndex.addListener(() => print(controller.currentIndex.value));
/// await controller.jumpTo(5);
/// ```
class VideoPoolController {
  /// Creates a controller that is not attached to any pool yet.
  VideoPoolController();

  final ValueNotifier<int> _currentIndex = ValueNotifier<int>(-1);
  final StreamController<PoolEvent> _events =
      StreamController<PoolEvent>.broadcast();

  VideoPool? _pool;
  StreamSubscription<PoolEvent>? _poolEvents;
  VideoPoolPager? _pager;
  bool _disposed = false;

  /// The index the pool currently plays, or -1 before the first item is
  /// shown or while no pool is attached.
  ValueListenable<int> get currentIndex => _currentIndex;

  /// Events of the attached pool. The stream outlives re-attachment, so a
  /// listener does not have to resubscribe when the scope is rebuilt.
  Stream<PoolEvent> get events => _events.stream;

  /// Current metrics of the attached pool.
  ///
  /// Throws a [StateError] when no pool is attached.
  MetricsSnapshot get metrics => _requirePool().metrics;

  /// Whether a pool is attached.
  bool get isAttached => _pool != null;

  /// Whether the attached pool is muted.
  bool get isMuted => _pool?.isMuted ?? false;

  /// Binds this controller to [pool]. `VideoPoolScope` does this for you.
  ///
  /// Attaching to another pool detaches from the previous one first.
  void attach(VideoPool pool) {
    if (_disposed) {
      throw StateError('VideoPoolController used after dispose');
    }
    if (identical(pool, _pool)) return;
    detach();
    _pool = pool;
    pool.primaryIndex.addListener(_syncIndex);
    _poolEvents = pool.eventStream.listen(_events.add);
    _syncIndex();
  }

  /// Unbinds the controller from its pool, if any.
  void detach() {
    final pool = _pool;
    if (pool == null) return;
    pool.primaryIndex.removeListener(_syncIndex);
    unawaited(_poolEvents?.cancel());
    _poolEvents = null;
    _pool = null;
    if (!_disposed) _currentIndex.value = -1;
  }

  /// Registers the function that scrolls the feed. Called by
  /// `VideoFeedView`; the latest registration wins.
  void registerPager(VideoPoolPager pager) {
    _pager = pager;
  }

  /// Removes [pager] if it is the registered one.
  void unregisterPager(VideoPoolPager pager) {
    if (_pager == pager) _pager = null;
  }

  /// Shows the item at [index].
  ///
  /// When a feed view registered a pager the feed scrolls there (animated
  /// if [animate] is true) and the pool follows through its normal
  /// visibility updates. Without one the pool is told directly that
  /// [index] is fully visible.
  Future<void> jumpTo(int index, {bool animate = false}) async {
    final pool = _requirePool();
    if (index < 0) {
      throw RangeError.value(index, 'index', 'must not be negative');
    }
    final pager = _pager;
    if (pager != null) {
      await pager(index, animate: animate);
      return;
    }
    pool.onVisibilityChanged(primaryIndex: index, visibilityRatios: {index: 1});
  }

  /// Pauses every player until [resume] is called.
  Future<void> pauseAll() => _requirePool().pauseAll();

  /// Resumes the current item after [pauseAll].
  Future<void> resume() => _requirePool().resumePrimary();

  /// Mutes or unmutes every player of the pool.
  Future<void> setMuted(bool muted) => _requirePool().setMuted(muted);

  /// Detaches and releases the controller. The pool itself is not disposed.
  void dispose() {
    if (_disposed) return;
    detach();
    _disposed = true;
    _pager = null;
    _currentIndex.dispose();
    unawaited(_events.close());
  }

  VideoPool _requirePool() {
    final pool = _pool;
    if (pool == null) {
      throw StateError(
        'VideoPoolController is not attached to a pool. Pass it to '
        'VideoPoolScope(controller: ...) or call attach(pool).',
      );
    }
    return pool;
  }

  void _syncIndex() {
    final pool = _pool;
    if (pool == null || _disposed) return;
    _currentIndex.value = pool.primaryIndex.value;
  }
}
