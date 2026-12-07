import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/video_pool.dart';

import '../../mocks/mock_player_adapter.dart';

/// Real manager (real downloads) that records calls and lets the test feed
/// bandwidth samples into the pool.
class _RecordingManager extends FilePreloadManager {
  _RecordingManager(String dir) : super(cacheDirectory: dir);

  final samples = StreamController<PoolEvent>.broadcast();
  final prefetched = <String, int>{};
  final cancelKeeps = <Set<String>>[];
  final completed = <Future<String?>>[];

  @override
  Stream<PoolEvent> get events => samples.stream;

  @override
  Future<String?> playbackUrlFor(VideoSource source) async => null;

  @override
  Future<String?> prefetch(
    VideoSource source, {
    int bytesToFetch = 2 * 1024 * 1024,
    double hlsSeconds = 3,
    HlsVariant Function(List<HlsVariant> variants)? hlsVariantSelector,
  }) {
    prefetched[source.url] = bytesToFetch;
    final f = super.prefetch(
      source,
      bytesToFetch: bytesToFetch,
      hlsSeconds: hlsSeconds,
    );
    completed.add(f);
    return f;
  }

  @override
  void cancelPrefetchesExcept(Set<String> keep) {
    cancelKeeps.add(keep);
    super.cancelPrefetchesExcept(keep);
  }
}

void main() {
  setUpAll(() {
    registerPlayerAdapterFallbacks();
    HttpOverrides.global = null;
  });

  late HttpServer server;
  late Directory dir;
  final body = List<int>.generate(4 * 1024 * 1024, (i) => i % 251);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vp_pool_prefetch');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      req.response.contentLength = body.length;
      req.response.add(body);
      await req.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  MockPlayerAdapter mk() {
    final a = MockPlayerAdapter();
    when(() => a.estimatedMemoryBytes).thenReturn(1);
    when(() => a.stateNotifier).thenReturn(ValueNotifier(const PlayerState()));
    when(() => a.isReusable).thenReturn(true);
    when(() => a.videoWidget).thenReturn(const SizedBox());
    when(() => a.swapSource(any())).thenAnswer((_) async {});
    when(() => a.prepare()).thenAnswer((_) async {});
    when(() => a.play()).thenAnswer((_) async {});
    when(() => a.pause()).thenAnswer((_) async {});
    when(() => a.dispose()).thenAnswer((_) async {});
    when(() => a.setVolume(any())).thenAnswer((_) async {});
    when(() => a.setLooping(any())).thenAnswer((_) async {});
    when(() => a.setSpeed(any())).thenAnswer((_) async {});
    return a;
  }

  String url(int i) => 'http://127.0.0.1:${server.port}/v$i.mp4';

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 30));

  test('on a slow link the first prefetch stays within 192 KB', () async {
    final manager = _RecordingManager(dir.path);
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => VideoSource(url: url(i)),
      filePreloadManager: manager,
    );
    // 100 KB in 2 s = 50 KB/s: slow.
    manager.samples.add(
      CacheEvent(
        cacheKey: 'probe',
        action: CacheAction.miss,
        sizeBytes: 100 * 1024,
        downloadDurationMs: 2000,
      ),
    );
    await settle();

    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    // Index 1 is preloaded by a player; the disk prefetch goes one further.
    expect(manager.prefetched.keys, [url(2)]);
    expect(manager.prefetched[url(2)], PreloadBudget.slowBytes);

    final path = await manager.completed.single;
    expect(path, isNotNull);
    expect(File(path!).lengthSync(), lessThanOrEqualTo(192 * 1024));
    await pool.dispose();
  });

  test('without measurements the budget uses the medium size', () async {
    final manager = _RecordingManager(dir.path);
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => VideoSource(url: url(i)),
      filePreloadManager: manager,
    );
    pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
    await settle();
    expect(manager.prefetched[url(2)], PreloadBudget.mediumBytes);
    await Future.wait(manager.completed);
    await pool.dispose();
  });

  test('a direction change cancels prefetches of the old direction', () async {
    final manager = _RecordingManager(dir.path);
    final pool = VideoPool(
      config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
      adapterFactory: (_) => mk(),
      sourceResolver: (i) => VideoSource(url: url(i)),
      filePreloadManager: manager,
    );
    pool.onVisibilityChanged(primaryIndex: 5, visibilityRatios: {5: 1.0});
    await settle();
    pool.onVisibilityChanged(primaryIndex: 6, visibilityRatios: {6: 1.0});
    await settle();
    expect(manager.cancelKeeps, isEmpty, reason: 'still moving forward');
    expect(manager.prefetched.keys, containsAll([url(7), url(8)]));

    pool.onVisibilityChanged(primaryIndex: 5, visibilityRatios: {5: 1.0});
    await settle();
    expect(manager.cancelKeeps, [
      {url(3)},
    ]);
    expect(manager.prefetched.keys, contains(url(3)));
    await Future.wait(manager.completed);
    await pool.dispose();
  });
}
