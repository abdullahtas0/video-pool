import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/video_pool.dart';

import '../../mocks/mock_player_adapter.dart';

void main() {
  setUpAll(registerPlayerAdapterFallbacks);

  late List<MockPlayerAdapter> adapters;
  late int plays;

  MockPlayerAdapter mk({Future<void> Function()? onPrepare}) {
    final a = MockPlayerAdapter();
    when(() => a.estimatedMemoryBytes).thenReturn(1);
    when(() => a.stateNotifier).thenReturn(ValueNotifier(const PlayerState()));
    when(() => a.isReusable).thenReturn(true);
    when(() => a.swapSource(any())).thenAnswer((_) async {});
    when(() => a.prepare()).thenAnswer((_) async => onPrepare?.call());
    when(() => a.play()).thenAnswer((_) async => plays++);
    when(() => a.pause()).thenAnswer((_) async {});
    when(() => a.dispose()).thenAnswer((_) async {});
    when(() => a.setVolume(any())).thenAnswer((_) async {});
    when(() => a.setLooping(any())).thenAnswer((_) async {});
    when(() => a.setSpeed(any())).thenAnswer((_) async {});
    adapters.add(a);
    return a;
  }

  setUp(() {
    adapters = [];
    plays = 0;
  });

  final videos = List.generate(
    10,
    (i) => VideoSource(url: 'https://example.com/v$i.mp4'),
  );

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 30));

  test('a throwing prepare() is reported and the pool keeps working', () async {
    var failNext = true;
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 0),
      adapterFactory: (_) => mk(
        onPrepare: () async {
          if (failNext) {
            failNext = false;
            throw StateError('decoder init failed');
          }
        },
      ),
      sourceResolver: (i) => videos[i],
    );
    final errors = <ErrorEvent>[];
    pool.eventStream.listen((e) {
      if (e is ErrorEvent) errors.add(e);
    });

    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    expect(errors.map((e) => e.code), contains('PREPARE_FAILED'));
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.error);

    pool.onVisibilityChanged(primaryIndex: 1, visibilityRatios: {1: 1.0});
    await settle();
    expect(pool.getEntryForIndex(1)!.lifecycleState, LifecycleState.playing);
    expect(plays, 1);
    await pool.dispose();
  });

  test('a throwing resolver is reported and the pool keeps working', () async {
    var failNext = true;
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 0),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) {
        if (failNext) {
          failNext = false;
          throw RangeError('boom');
        }
        return videos[i];
      },
    );
    final errors = <ErrorEvent>[];
    pool.eventStream.listen((e) {
      if (e is ErrorEvent) errors.add(e);
    });

    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    expect(errors.map((e) => e.code), contains('RESOLVER_FAILED'));

    pool.onVisibilityChanged(primaryIndex: 1, visibilityRatios: {1: 1.0});
    await settle();
    expect(pool.getEntryForIndex(1)!.lifecycleState, LifecycleState.playing);
    await pool.dispose();
  });

  test('dispose waits for the in-flight step, then tears down', () async {
    final gate = Completer<void>();
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 1, preloadCount: 0),
      adapterFactory: (_) => mk(onPrepare: () => gate.future),
      sourceResolver: (i) => videos[i],
    );
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    var disposed = false;
    final f = pool.dispose().then((_) => disposed = true);
    await settle();
    expect(disposed, isFalse, reason: 'prepare() still in flight');
    gate.complete();
    await f;
    expect(plays, 0, reason: 'no play after dispose');
    verify(() => adapters.single.dispose()).called(1);
  });

  test('resolver never sees an index outside 0..itemCount-1', () async {
    final asked = <int>[];
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 3, preloadCount: 2),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) {
        asked.add(i);
        return videos[i];
      },
    );
    pool.onVisibilityChanged(
      primaryIndex: 0,
      visibilityRatios: {-1: 0.2, 0: 1.0},
      itemCount: 2,
    );
    await settle();
    pool.onVisibilityChanged(primaryIndex: 1, visibilityRatios: {1: 1.0});
    await settle();
    pool.onVisibilityChanged(primaryIndex: -1, visibilityRatios: const {});
    await settle();
    expect(asked, isNotEmpty);
    expect(asked.every((i) => i >= 0 && i < 2), isTrue, reason: '$asked');
    await pool.dispose();
  });

  test(
    'pauseAll pauses everything and resumePrimary plays the primary',
    () async {
      final pool = VideoPool(
        config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
        adapterFactory: (_) => mk(),
        sourceResolver: (i) => videos[i],
      );
      pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
      await settle();
      expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.playing);

      await pool.pauseAll();
      expect(pool.isSuspended, isTrue);
      expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.paused);
      final primary = pool.getEntryForIndex(0)!.adapter as MockPlayerAdapter;
      verify(() => primary.pause()).called(greaterThan(0));

      // Scrolling while suspended prepares but does not play.
      plays = 0;
      pool.onVisibilityChanged(primaryIndex: 1, visibilityRatios: {1: 1.0});
      await settle();
      expect(plays, 0);

      await pool.resumePrimary();
      await settle();
      expect(pool.isSuspended, isFalse);
      expect(pool.getEntryForIndex(1)!.lifecycleState, LifecycleState.playing);
      expect(plays, 1);
      await pool.dispose();
    },
  );

  test(
    'rapid scrolls only prepare the neighbours of the last target',
    () async {
      final prepared = <String>[];
      final gates = <Completer<void>>[];
      late VideoPool pool;
      final swappedTo = <MockPlayerAdapter, VideoSource>{};
      pool = VideoPool(
        config: const VideoPoolConfig(maxConcurrent: 6, preloadCount: 2),
        adapterFactory: (_) {
          late MockPlayerAdapter a;
          a = mk(
            onPrepare: () async {
              final url = swappedTo[a]!.url;
              final idx = int.parse(
                RegExp(r'v(\d+)').firstMatch(url)!.group(1)!,
              );
              if (idx != pool.getEntryForIndex(idx)?.assignedIndex) return;
              prepared.add('v$idx');
              // Neighbours are slow; primaries are fast.
              if (![0, 5, 9].contains(idx)) {
                final gate = Completer<void>();
                gates.add(gate);
                await gate.future;
              }
            },
          );
          when(() => a.swapSource(any())).thenAnswer((inv) async {
            swappedTo[a] = inv.positionalArguments.first as VideoSource;
          });
          return a;
        },
        sourceResolver: (i) => videos[i],
      );
      pool.itemCount = 10;

      pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
      await settle();
      pool.onVisibilityChanged(primaryIndex: 5, visibilityRatios: {5: 1.0});
      await settle();
      pool.onVisibilityChanged(primaryIndex: 9, visibilityRatios: {9: 1.0});
      await settle();
      for (final g in gates) {
        if (!g.isCompleted) g.complete();
      }
      await settle();
      for (final g in gates) {
        if (!g.isCompleted) g.complete();
      }
      await settle();

      // Each superseded target got at most its first neighbour started
      // before being cancelled; the last target's neighbours all ran.
      final neighboursOf0 = prepared.where((v) => v == 'v1' || v == 'v2');
      final neighboursOf5 = prepared.where(
        (v) => const ['v3', 'v4', 'v6'].contains(v),
      );
      expect(neighboursOf0.length, lessThanOrEqualTo(1), reason: '$prepared');
      expect(neighboursOf5.length, lessThanOrEqualTo(1), reason: '$prepared');
      expect(prepared, containsAll(['v8', 'v7']), reason: '$prepared');
      expect(pool.getEntryForIndex(9)!.lifecycleState, LifecycleState.playing);
      await pool.dispose();
    },
  );

  test(
    'decoder budget is never exceeded, also through revoke and recovery',
    () async {
      final budget = GlobalDecoderBudget(totalTokens: 2);
      var live = 0;
      var maxLive = 0;
      final pool = VideoPool(
        config: const VideoPoolConfig(maxConcurrent: 3, preloadCount: 1),
        adapterFactory: (_) {
          final a = mk();
          live++;
          if (live > maxLive) maxLive = live;
          when(() => a.dispose()).thenAnswer((_) async => live--);
          return a;
        },
        sourceResolver: (i) => videos[i],
        decoderBudget: budget,
      );
      pool.onVisibilityChanged(primaryIndex: 4, visibilityRatios: {4: 1.0});
      await settle();
      expect(live, 2);

      // Budget shrinks: the pool gives up the entry farthest from the primary.
      budget.reduceBudget();
      await settle();
      expect(live, 1);
      expect(pool.getEntryForIndex(4), isNotNull, reason: 'primary survives');

      // Pressure relief cannot recover beyond the granted tokens.
      pool.onDeviceStatusChanged(
        thermalLevel: ThermalLevel.nominal,
        memoryPressure: MemoryPressureLevel.normal,
      );
      await settle();
      expect(live, 1);

      budget.restoreBudget(2);
      pool.onDeviceStatusChanged(
        thermalLevel: ThermalLevel.nominal,
        memoryPressure: MemoryPressureLevel.normal,
      );
      await settle();
      expect(live, 2);
      expect(maxLive, 2);
      expect(budget.allocations.values.single, 2);
      await pool.dispose();
      expect(live, 0);
    },
  );
}
