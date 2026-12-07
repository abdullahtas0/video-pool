// Regression tests for the 0.6.1 audit findings B1–B10.
//
// Each test asserts the FIXED behaviour. The original reproductions live in
// docs/plans/assets/2026-12-07-video-pool-repro_test.dart.txt.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/video_pool.dart';

import '../mocks/mock_player_adapter.dart';

class _Platform extends NoOpVideoPoolPlatform {
  const _Platform();
}

void main() {
  setUpAll(registerPlayerAdapterFallbacks);

  late List<MockPlayerAdapter> adapters;
  late List<VideoSource> swapped;

  MockPlayerAdapter mk({
    Future<void> Function(VideoSource s)? onSwap,
    Future<void> Function(MockPlayerAdapter a)? onPrepare,
  }) {
    final a = MockPlayerAdapter();
    when(() => a.estimatedMemoryBytes).thenReturn(1);
    when(() => a.stateNotifier).thenReturn(ValueNotifier(const PlayerState()));
    when(() => a.isReusable).thenReturn(true);
    when(() => a.swapSource(any())).thenAnswer((inv) async {
      final s = inv.positionalArguments.first as VideoSource;
      swapped.add(s);
      if (onSwap != null) await onSwap(s);
    });
    when(() => a.prepare()).thenAnswer((_) async {
      if (onPrepare != null) await onPrepare(a);
    });
    when(() => a.play()).thenAnswer((_) async {});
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
    swapped = [];
  });

  final videos = List.generate(
    10,
    (i) => VideoSource(url: 'https://example.com/v$i.mp4'),
  );

  test('B1 one swapSource failure does not poison later reconciles', () async {
    var failNext = true;
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final pool = VideoPool(
        config: const VideoPoolConfig(maxConcurrent: 3, preloadCount: 1),
        adapterFactory: (_) => mk(
          onSwap: (s) async {
            if (failNext) {
              failNext = false;
              throw Exception('network down');
            }
          },
        ),
        sourceResolver: (i) => i >= 0 && i < videos.length ? videos[i] : null,
      );
      final poolErrors = <ErrorEvent>[];
      pool.eventStream
          .where((e) => e is ErrorEvent)
          .cast<ErrorEvent>()
          .listen(poolErrors.add);
      pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(poolErrors, isNotEmpty, reason: 'failure surfaces as ErrorEvent');
      for (final a in adapters) {
        clearInteractions(a);
      }
      pool.onVisibilityChanged(primaryIndex: 3, visibilityRatios: {3: 1.0});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      pool.onVisibilityChanged(primaryIndex: 5, visibilityRatios: {5: 1.0});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      var plays = 0;
      for (final a in adapters) {
        plays += verify(() => a.play()).callCount;
      }
      expect(plays, greaterThan(0));
      await pool.dispose();
    }, (e, _) => errors.add(e));
    expect(errors, isEmpty, reason: 'no unhandled async error leaks out');
  }, skip: 'G5 ile düzelecek');

  test(
    'B2 README resolver + negative primary index keeps the pool alive',
    () async {
      final errors = <Object>[];
      await runZonedGuarded(() async {
        final pool = VideoPool(
          config: const VideoPoolConfig(maxConcurrent: 3, preloadCount: 1),
          adapterFactory: (_) => mk(),
          sourceResolver: (i) => videos[i], // as in the README hero snippet
        );
        pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
        await Future<void>.delayed(const Duration(milliseconds: 20));
        pool.onVisibilityChanged(primaryIndex: -1, visibilityRatios: const {});
        await Future<void>.delayed(const Duration(milliseconds: 20));
        for (final a in adapters) {
          clearInteractions(a);
        }
        pool.resumeLastState();
        pool.onVisibilityChanged(primaryIndex: 2, visibilityRatios: {2: 1.0});
        await Future<void>.delayed(const Duration(milliseconds: 20));
        var plays = 0;
        for (final a in adapters) {
          plays += verify(() => a.play()).callCount;
        }
        expect(plays, greaterThan(0));
        await pool.dispose();
      }, (e, _) => errors.add(e));
      expect(errors, isEmpty);
    },
    skip: 'G6 ile düzelecek',
  );

  test('B3 primary plays without waiting for a neighbour prepare()', () async {
    final gate = Completer<void>();
    final order = <String>[];
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 3, preloadCount: 1),
      adapterFactory: (_) => mk(
        onPrepare: (a) async {
          final src = swapped.isEmpty ? null : swapped.last;
          if (src != null && src.url.endsWith('v1.mp4')) {
            order.add('preload-prepare-start');
            await gate.future; // slow neighbour
            order.add('preload-prepare-end');
          }
        },
      ),
      sourceResolver: (i) => i >= 0 && i < videos.length ? videos[i] : null,
    );
    for (final a in adapters) {
      when(() => a.play()).thenAnswer((_) async => order.add('primary-play'));
    }
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(order.first, 'primary-play');
    expect(order, isNot(contains('preload-prepare-end')));
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(order, contains('preload-prepare-end'));
    await pool.dispose();
  }, skip: 'G10 ile düzelecek');

  test('B4 dispose during an in-flight reconcile is safe', () async {
    final gate = Completer<void>();
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final pool = VideoPool(
        config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 0),
        adapterFactory: (_) => mk(onSwap: (_) => gate.future),
        sourceResolver: (i) => i >= 0 && i < videos.length ? videos[i] : null,
      );
      pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final disposing = pool.dispose();
      gate.complete();
      await disposing;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }, (e, _) => errors.add(e));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    verify(() => adapters.first.dispose()).called(1);
    verifyNever(() => adapters.first.play());
    expect(errors, isEmpty);
  }, skip: 'G5 ile düzelecek');

  test('B5 pressure recovery respects the DecoderBudget', () async {
    final budget = GlobalDecoderBudget(totalTokens: 2);
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 3, preloadCount: 1),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => videos[i],
      decoderBudget: budget,
    );
    expect(pool.statistics.totalCreated, 2);
    pool.onDeviceStatusChanged(
      thermalLevel: ThermalLevel.nominal,
      memoryPressure: MemoryPressureLevel.normal,
    );
    expect(pool.statistics.totalCreated, 2, reason: 'budget grants 2');
    expect(budget.allocations.values.single, 2);
    await pool.dispose();
  }, skip: 'G11 ile düzelecek');

  test('B6 adapter runtime error reaches the lifecycle', () async {
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 1, preloadCount: 0),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => videos[i],
    );
    final state = ValueNotifier(const PlayerState());
    when(() => adapters.first.stateNotifier).thenReturn(state);
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    state.value = const PlayerState(
      phase: PlaybackPhase.error,
      errorMessage: '404',
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(pool.getEntryForIndex(0)!.lifecycleState, LifecycleState.error);
    await pool.dispose();
  }, skip: 'G9 ile düzelecek');

  test('B7 AudioFocusManager pauses on background without focus', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    var paused = 0;
    final m = AudioFocusManager(platform: const _Platform())
      ..setCallbacks(onPause: () => paused++, onResume: () {})
      ..startObserving();
    m.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(paused, 1);
    m.dispose();
  }, skip: 'G7 ile düzelecek');

  group('cache (real local HTTP server)', () {
    late HttpServer server;
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('vp_audit');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        if (req.uri.path.endsWith('.m3u8')) {
          req.response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          );
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:4\n'
            '#EXTINF:4,\nseg0.ts\n#EXT-X-ENDLIST\n',
          );
        } else {
          // 5 MB "video", ignores Range (status 200) like many CDNs/proxies.
          req.response.add(List.filled(5 * 1024 * 1024, 7));
        }
        await req.response.close();
      });
    });
    tearDown(() async {
      await server.close(force: true);
      await dir.delete(recursive: true);
    });

    String url(String p) => 'http://127.0.0.1:${server.port}/$p';

    test('B8 a 2 MB prefix of a 5 MB video is not a complete file', () async {
      final m = FilePreloadManager(cacheDirectory: dir.path);
      final path = await m.prefetch(VideoSource(url: url('big.mp4')));
      expect(path, isNotNull);
      expect(File(path!).lengthSync(), lessThan(5 * 1024 * 1024));
      expect(m.getCachedPath(url('big.mp4')), isNull);
      expect(path.endsWith('.tmp'), isFalse);
      expect(path, endsWith('.mp4'));
      // Played through the proxy, the full 5 MB arrives intact.
      final proxied = await m.playbackUrlFor(VideoSource(url: url('big.mp4')));
      final client = HttpClient();
      final res = await (await client.getUrl(Uri.parse(proxied!))).close();
      final bytes = await res.fold<int>(0, (n, c) => n + c.length);
      client.close();
      expect(bytes, 5 * 1024 * 1024);
      await m.dispose();
    });

    test('B9 pool never plays a local HLS playlist copy', () async {
      final m = FilePreloadManager(cacheDirectory: dir.path);
      final hls = VideoSource(url: url('master.m3u8'));
      await m.prefetch(hls);
      final pool = VideoPool(
        config: const VideoPoolConfig(maxConcurrent: 1, preloadCount: 0),
        adapterFactory: (_) => mk(),
        sourceResolver: (i) => hls,
        filePreloadManager: m,
      );
      pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(swapped.single.type, VideoSourceType.network);
      expect(
        swapped.single.url,
        startsWith('http://127.0.0.1:${m.proxyPort}/'),
      );
      // The proxied playlist carries absolute, proxied segment URIs.
      final client = HttpClient();
      final res = await (await client.getUrl(Uri.parse(swapped.single.url)))
          .close();
      final text = await res.transform(const Utf8Decoder()).join();
      client.close();
      final segment = text
          .split('\n')
          .firstWhere((l) => l.isNotEmpty && !l.startsWith('#'));
      expect(Uri.parse(segment).queryParameters['u'], url('seg0.ts'));
      await pool.dispose();
    });

    test(
      'B10 LRU entry-count eviction deletes files and fixes accounting',
      () async {
        final m = FilePreloadManager(cacheDirectory: dir.path, maxEntries: 2);
        for (final n in ['a.mp4', 'b.mp4', 'c.mp4']) {
          await m.prefetch(VideoSource(url: url(n)));
        }
        final files = dir
            .listSync()
            .whereType<File>()
            .where((f) => f.uri.pathSegments.last.startsWith('vp_'))
            .length;
        expect(m.isCached(url('a.mp4')), isFalse);
        expect(files, 2);
        expect(m.currentCacheSizeBytes, lessThanOrEqualTo(2 * 2 * 1024 * 1024));
        await m.dispose();
      },
      skip: 'G4 ile düzelecek',
    );
  });
}
