import 'package:flutter_test/flutter_test.dart';
import 'package:video_pool/src/core/metrics/qoe_tracker.dart';
import 'package:video_pool/video_pool.dart';

void main() {
  late DateTime t;
  late QoeTracker q;

  void advance(int ms) => t = t.add(Duration(milliseconds: ms));

  setUp(() {
    t = DateTime(2026);
    q = QoeTracker(() => t);
  });

  test('first frame reports time from visible and from primary', () {
    q.updateVisibility({1: 0.2});
    advance(300);
    q.updateVisibility({0: 0.4, 1: 0.6});
    expect(q.onPrimary(1), isEmpty);
    advance(200);
    expect(q.onPhase(1, PlaybackPhase.buffering), isEmpty);
    final events = q.onPhase(1, PlaybackPhase.playing);
    final start = events.single as PlaybackStartEvent;
    expect(start.index, 1);
    expect(start.timeToFirstFrameMs, 500);
    expect(start.swipeToPlayMs, 200);
    // A second playing phase does not report another start.
    expect(q.onPhase(1, PlaybackPhase.playing), isEmpty);
  });

  test('an item that left the viewport restarts its visibility clock', () {
    q.updateVisibility({2: 0.5});
    advance(1000);
    q.updateVisibility({3: 1});
    advance(1000);
    q.updateVisibility({2: 1});
    q.onPrimary(2);
    advance(100);
    final start = q.onPhase(2, PlaybackPhase.playing).single;
    expect((start as PlaybackStartEvent).timeToFirstFrameMs, 100);
  });

  test('stalls after the start are rebuffers and split watch time', () {
    q.onPrimary(0);
    q.onPhase(0, PlaybackPhase.playing);
    advance(4000);
    final stall = q.onPhase(0, PlaybackPhase.buffering);
    expect((stall.single as WatchTimeEvent).durationMs, 4000);
    advance(750);
    final resume = q.onPhase(0, PlaybackPhase.playing);
    expect((resume.single as RebufferEvent).durationMs, 750);
    advance(1000);
    final paused = q.onPhase(0, PlaybackPhase.paused);
    expect((paused.single as WatchTimeEvent).durationMs, 1000);
  });

  test('buffering before the first frame is not a rebuffer', () {
    q.onPrimary(0);
    q.onPhase(0, PlaybackPhase.buffering);
    advance(900);
    final events = q.onPhase(0, PlaybackPhase.playing);
    expect(events.whereType<RebufferEvent>(), isEmpty);
    expect(events.whereType<PlaybackStartEvent>(), hasLength(1));
  });

  test('changing the primary closes the previous watch period', () {
    q.onPrimary(0);
    q.onPhase(0, PlaybackPhase.playing);
    advance(2500);
    final events = q.onPrimary(1);
    final watch = events.single as WatchTimeEvent;
    expect(watch.index, 0);
    expect(watch.durationMs, 2500);
    // Phases of the old primary are ignored now.
    expect(q.onPhase(0, PlaybackPhase.playing), isEmpty);
  });

  test('flush closes open periods', () {
    q.onPrimary(0);
    q.onPhase(0, PlaybackPhase.playing);
    advance(10);
    expect(q.flush().single, isA<WatchTimeEvent>());
    expect(q.flush(), isEmpty);
  });
}
