import '../adapter/player_state.dart';
import '../events/pool_event.dart';

/// Turns visibility changes and player phases of the primary item into
/// [QoeEvent]s. Pure bookkeeping; the clock is injected.
class QoeTracker {
  /// Creates a tracker that reads time from [now].
  QoeTracker(this.now);

  /// Current time.
  final DateTime Function() now;

  /// When each currently visible index first became visible.
  final Map<int, DateTime> _visibleSince = {};

  int? _primary;
  DateTime? _primarySince;
  bool _started = false;
  DateTime? _playingSince;
  DateTime? _stalledSince;

  /// Records which indices are visible (ratio > 0). Indices that left the
  /// viewport start over when they come back.
  void updateVisibility(Map<int, double> ratios) {
    final t = now();
    _visibleSince.removeWhere((i, _) => (ratios[i] ?? 0) <= 0 && i != _primary);
    for (final MapEntry(:key, :value) in ratios.entries) {
      if (value > 0) _visibleSince.putIfAbsent(key, () => t);
    }
  }

  /// Marks [index] as the new primary. Closes the previous item's watch
  /// and stall periods.
  List<QoeEvent> onPrimary(int index) {
    if (index == _primary) return const [];
    final events = _closePeriods();
    final t = now();
    _primary = index;
    _primarySince = t;
    _started = false;
    _visibleSince.putIfAbsent(index, () => t);
    return events;
  }

  /// Feeds the player phase of the primary item.
  List<QoeEvent> onPhase(int index, PlaybackPhase phase) {
    if (index != _primary) return const [];
    final t = now();
    final events = <QoeEvent>[];
    switch (phase) {
      case PlaybackPhase.playing:
        if (!_started) {
          _started = true;
          final visible = _visibleSince[index] ?? _primarySince!;
          events.add(
            PlaybackStartEvent(
              index: index,
              timeToFirstFrameMs: _ms(visible, t),
              swipeToPlayMs: _ms(_primarySince!, t),
            ),
          );
        }
        events.addAll(_closeStall(t));
        _playingSince ??= t;
      case PlaybackPhase.buffering:
        if (_started && _stalledSince == null) {
          events.addAll(_closeWatch(t));
          _stalledSince = t;
        }
      case PlaybackPhase.idle:
      case PlaybackPhase.preparing:
      case PlaybackPhase.ready:
      case PlaybackPhase.paused:
      case PlaybackPhase.error:
      case PlaybackPhase.disposed:
        events
          ..addAll(_closeWatch(t))
          ..addAll(_closeStall(t));
    }
    return events;
  }

  /// Closes open periods, e.g. when the pool is suspended or disposed.
  List<QoeEvent> flush() => _closePeriods();

  List<QoeEvent> _closePeriods() {
    final t = now();
    return [..._closeWatch(t), ..._closeStall(t)];
  }

  List<QoeEvent> _closeWatch(DateTime t) {
    final since = _playingSince;
    _playingSince = null;
    final primary = _primary;
    if (since == null || primary == null) return const [];
    final ms = _ms(since, t);
    return ms > 0 ? [WatchTimeEvent(index: primary, durationMs: ms)] : const [];
  }

  List<QoeEvent> _closeStall(DateTime t) {
    final since = _stalledSince;
    _stalledSince = null;
    final primary = _primary;
    if (since == null || primary == null) return const [];
    return [RebufferEvent(index: primary, durationMs: _ms(since, t))];
  }

  static int _ms(DateTime from, DateTime to) =>
      to.difference(from).inMilliseconds.clamp(0, 1 << 31);
}
