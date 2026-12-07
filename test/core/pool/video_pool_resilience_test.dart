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
}
