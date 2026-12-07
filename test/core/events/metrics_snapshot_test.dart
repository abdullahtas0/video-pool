import 'package:flutter_test/flutter_test.dart';
import 'package:video_pool/src/core/events/event_ring_buffer.dart';
import 'package:video_pool/src/core/events/metrics_snapshot.dart';
import 'package:video_pool/src/core/events/pool_event.dart';
import 'package:video_pool/src/core/memory/memory_pressure_level.dart';
import 'package:video_pool/src/core/models/thermal_status.dart';

void main() {
  group('MetricsSnapshot', () {
    test('fromBuffer with empty buffer returns zeros', () {
      final buffer = EventRingBuffer(capacity: 10);
      final snapshot = MetricsSnapshot.fromBuffer(buffer);

      expect(snapshot.cacheHitRate, 0.0);
      expect(snapshot.avgSwapLatencyMs, 0.0);
      expect(snapshot.throttleCount, 0);
      expect(snapshot.totalEvents, 0);
      expect(snapshot.computedAt, greaterThan(0));
    });

    test('cacheHitRate computed from CacheEvents', () {
      final buffer = EventRingBuffer(capacity: 10);

      // 3 hits + 1 miss = 0.75
      buffer.add(
        CacheEvent(cacheKey: 'a', action: CacheAction.hit, sizeBytes: 100),
      );
      buffer.add(
        CacheEvent(cacheKey: 'b', action: CacheAction.hit, sizeBytes: 200),
      );
      buffer.add(
        CacheEvent(cacheKey: 'c', action: CacheAction.hit, sizeBytes: 300),
      );
      buffer.add(
        CacheEvent(cacheKey: 'd', action: CacheAction.miss, sizeBytes: 400),
      );

      final snapshot = MetricsSnapshot.fromBuffer(buffer);

      expect(snapshot.cacheHitRate, 0.75);
      expect(snapshot.totalEvents, 4);
    });

    test('avgSwapLatencyMs computed from SwapEvents', () {
      final buffer = EventRingBuffer(capacity: 10);

      buffer.add(
        SwapEvent(
          entryId: 0,
          fromIndex: 0,
          toIndex: 1,
          durationMs: 2,
          isWarmStart: false,
        ),
      );
      buffer.add(
        SwapEvent(
          entryId: 0,
          fromIndex: 0,
          toIndex: 1,
          durationMs: 4,
          isWarmStart: false,
        ),
      );

      final snapshot = MetricsSnapshot.fromBuffer(buffer);

      expect(snapshot.avgSwapLatencyMs, 3.0);
    });

    test('throttleCount counts ThrottleEvents', () {
      final buffer = EventRingBuffer(capacity: 10);

      buffer.add(
        ThrottleEvent(
          thermalLevel: ThermalLevel.serious,
          memoryPressure: MemoryPressureLevel.normal,
          effectiveMaxConcurrent: 2,
        ),
      );
      buffer.add(
        ThrottleEvent(
          thermalLevel: ThermalLevel.serious,
          memoryPressure: MemoryPressureLevel.normal,
          effectiveMaxConcurrent: 1,
        ),
      );

      final snapshot = MetricsSnapshot.fromBuffer(buffer);

      expect(snapshot.throttleCount, 2);
    });

    test('totalEvents counts all events', () {
      final buffer = EventRingBuffer(capacity: 10);

      buffer.add(
        ErrorEvent(code: 'ERR_1', message: 'Something failed', fatal: false),
      );
      buffer.add(
        ErrorEvent(
          code: 'ERR_2',
          message: 'Something else failed',
          fatal: true,
        ),
      );

      final snapshot = MetricsSnapshot.fromBuffer(buffer);

      expect(snapshot.totalEvents, 2);
    });

    test('evict CacheAction excluded from hit rate', () {
      final buffer = EventRingBuffer(capacity: 10);

      buffer.add(
        CacheEvent(cacheKey: 'a', action: CacheAction.hit, sizeBytes: 100),
      );
      buffer.add(
        CacheEvent(cacheKey: 'b', action: CacheAction.evict, sizeBytes: 200),
      );

      final snapshot = MetricsSnapshot.fromBuffer(buffer);

      // evict should not count toward hit rate, so 1 hit / (1 hit + 0 miss) = 1.0
      expect(snapshot.cacheHitRate, 1.0);
    });

    test('QoE events give percentiles, rebuffers and watch time', () {
      final buffer = EventRingBuffer(capacity: 100);
      for (var i = 1; i <= 20; i++) {
        buffer.add(
          PlaybackStartEvent(
            index: i,
            timeToFirstFrameMs: i * 100,
            swipeToPlayMs: i * 10,
          ),
        );
      }
      buffer
        ..add(RebufferEvent(index: 1, durationMs: 500))
        ..add(RebufferEvent(index: 2, durationMs: 1500))
        ..add(WatchTimeEvent(index: 1, durationMs: 6000))
        ..add(WatchTimeEvent(index: 2, durationMs: 2000));

      final m = MetricsSnapshot.fromBuffer(buffer);
      expect(m.playbackStarts, 20);
      expect(m.timeToFirstFrameP50Ms, 1000);
      expect(m.timeToFirstFrameP95Ms, 1900);
      expect(m.swipeToPlayP50Ms, 100);
      expect(m.swipeToPlayP95Ms, 190);
      expect(m.rebufferCount, 2);
      expect(m.rebufferDurationMs, 2000);
      expect(m.watchTimeMs, 8000);
      expect(m.rebufferRatio, 0.2);
    });

    test('percentile uses nearest rank and handles edge cases', () {
      expect(MetricsSnapshot.percentile([], 50), 0);
      expect(MetricsSnapshot.percentile([7], 95), 7);
      expect(MetricsSnapshot.percentile([5, 1, 3], 50), 3);
      expect(MetricsSnapshot.percentile([5, 1, 3], 100), 5);
    });
  });
}
