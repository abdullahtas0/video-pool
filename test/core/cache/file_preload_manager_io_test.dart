import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:video_pool/video_pool.dart';

void main() {
  late HttpServer server;
  late Directory dir;
  final body = List<int>.generate(5 * 1024 * 1024, (i) => i % 251);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vp_prefetch');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      if (req.uri.path.endsWith('missing.mp4')) {
        req.response.statusCode = 404;
      } else {
        req.response.contentLength = body.length;
        req.response.add(body);
      }
      await req.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  String url(String p) => 'http://127.0.0.1:${server.port}/$p';

  test('prefetch downloads a prefix to disk in a background isolate', () async {
    final m = FilePreloadManager(cacheDirectory: dir.path);
    final path = await m.prefetch(VideoSource(url: url('big.mp4')));
    expect(path, isNotNull);
    final file = File(path!);
    expect(file.existsSync(), isTrue);
    expect(file.lengthSync(), 2 * 1024 * 1024);
    expect(file.readAsBytesSync().sublist(0, 1000), body.sublist(0, 1000));
    expect(m.isCached(url('big.mp4')), isTrue);
    await m.dispose();
  });

  test('prefetch failure is surfaced as an ErrorEvent', () async {
    final m = FilePreloadManager(cacheDirectory: dir.path);
    final events = <PoolEvent>[];
    final sub = m.events.listen(events.add);
    final path = await m.prefetch(VideoSource(url: url('missing.mp4')));
    expect(path, isNull);
    await Future<void>.delayed(Duration.zero);
    expect(events.whereType<ErrorEvent>(), isNotEmpty);
    await sub.cancel();
    await m.dispose();
  });

  test('count eviction deletes the file and skips locked keys', () async {
    final m = FilePreloadManager(cacheDirectory: dir.path, maxEntries: 2);
    m.lockKey(url('a.mp4'));
    for (final n in ['a.mp4', 'b.mp4', 'c.mp4']) {
      await m.prefetch(VideoSource(url: url(n)));
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(m.isCached(url('a.mp4')), isTrue, reason: 'locked');
    expect(m.isCached(url('b.mp4')), isFalse, reason: 'next LRU candidate');
    expect(m.isCached(url('c.mp4')), isTrue);
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.uri.pathSegments.last.startsWith('vp_'))
        .length;
    expect(files, 2);
    expect(m.currentCacheSizeBytes, 2 * 2 * 1024 * 1024);
    await m.dispose();
  });

  test(
    'size eviction deletes files and keeps the total under the limit',
    () async {
      final m = FilePreloadManager(
        cacheDirectory: dir.path,
        maxCacheSizeBytes: 5 * 1024 * 1024,
      );
      final events = <PoolEvent>[];
      final sub = m.events.listen(events.add);
      for (final n in ['a.mp4', 'b.mp4', 'c.mp4']) {
        await m.prefetch(VideoSource(url: url(n)));
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(m.isCached(url('a.mp4')), isFalse);
      expect(m.currentCacheSizeBytes, lessThanOrEqualTo(5 * 1024 * 1024));
      expect(
        events.whereType<CacheEvent>().where(
          (e) => e.action == CacheAction.evict,
        ),
        isNotEmpty,
      );
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.uri.pathSegments.last.startsWith('vp_'))
          .length;
      expect(files, 2);
      await sub.cancel();
      await m.dispose();
    },
  );

  test(
    'HLS prefetch fetches the segments covering the budget seconds',
    () async {
      final hls = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requested = <String>[];
      hls.listen((req) async {
        requested.add(req.uri.path);
        if (req.uri.path.endsWith('.m3u8')) {
          req.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:2\n'
            '${List.generate(6, (i) => '#EXTINF:2.0,\nseg$i.ts\n').join()}'
            '#EXT-X-ENDLIST\n',
          );
        } else {
          req.response.add(List<int>.filled(1000, 7));
        }
        await req.response.close();
      });
      final manager = FilePreloadManager(cacheDirectory: dir.path);
      const budget = PreloadBudget.seconds(5);
      final path = await manager.prefetch(
        VideoSource(url: 'http://127.0.0.1:${hls.port}/live/index.m3u8'),
        hlsSeconds: budget.hlsSeconds,
      );
      expect(path, isNotNull);
      expect(requested.where((p) => p.endsWith('.ts')).toList()..sort(), [
        '/live/seg0.ts',
        '/live/seg1.ts',
        '/live/seg2.ts',
      ]);
      await manager.dispose();
      await hls.close(force: true);
    },
  );
}
