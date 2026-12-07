import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:video_pool/video_pool.dart';

/// A tiny origin: `/big.mp4` (5 MB, honours Range unless `ignoreRange`),
/// HLS playlists under `/hls/`, `/missing.mp4` → 404.
class _Origin {
  _Origin({this.ignoreRange = false});

  final bool ignoreRange;
  late HttpServer server;
  final requests = <HttpRequest>[];
  final body = List<int>.generate(5 * 1024 * 1024, (i) => (i * 31) % 256);

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handle);
  }

  String url(String path) => 'http://127.0.0.1:${server.port}$path';

  Future<void> _handle(HttpRequest req) async {
    requests.add(req);
    final res = req.response;
    final path = req.uri.path;
    if (path == '/missing.mp4') {
      res.statusCode = 404;
    } else if (path == '/hls/master.m3u8') {
      res.write(
        '#EXTM3U\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=854x480\n'
        'low/index.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080\n'
        '/hls/high/index.m3u8\n',
      );
    } else if (path.endsWith('index.m3u8')) {
      res.write(
        '#EXTM3U\n#EXT-X-TARGETDURATION:4\n'
        '#EXT-X-MAP:URI="init.mp4"\n'
        '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
        '#EXTINF:4,\nseg0.ts\n'
        '#EXTINF:4,\n../shared/seg1.ts\n'
        '#EXT-X-ENDLIST\n',
      );
    } else if (path.endsWith('.ts') || path.endsWith('init.mp4')) {
      res.add(utf8.encode('segment:$path'));
    } else {
      final range = req.headers.value('range');
      final m = range == null
          ? null
          : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      if (m != null && !ignoreRange) {
        final start = int.parse(m.group(1)!);
        final end = m.group(2)!.isEmpty
            ? body.length - 1
            : int.parse(m.group(2)!).clamp(0, body.length - 1);
        res.statusCode = 206;
        res.headers.set('content-range', 'bytes $start-$end/${body.length}');
        res.headers.contentType = ContentType('video', 'mp4');
        res.contentLength = end - start + 1;
        res.add(body.sublist(start, end + 1));
      } else {
        res.headers.contentType = ContentType('video', 'mp4');
        res.contentLength = body.length;
        res.add(body);
      }
    }
    await res.close();
  }
}

Future<({int status, List<int> body, HttpHeaders headers})> _get(
  String url, {
  String? range,
}) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(Uri.parse(url));
    if (range != null) req.headers.set('range', range);
    final res = await req.close();
    final bytes = await res.fold<List<int>>([], (a, c) => a..addAll(c));
    return (status: res.statusCode, body: bytes, headers: res.headers);
  } finally {
    client.close();
  }
}

/// The proxy records cached bytes right after the last byte is sent, so the
/// client can finish first; poll briefly instead of sleeping a fixed time.
Future<void> _eventually(bool Function() condition) async {
  for (var i = 0; i < 100 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late Directory dir;
  late FilePreloadManager manager;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vp_proxy');
    manager = FilePreloadManager(cacheDirectory: dir.path);
  });

  tearDown(() async {
    await manager.dispose();
    await dir.delete(recursive: true);
  });

  for (final ignoreRange in [false, true]) {
    group('progressive file (origin ignores Range: $ignoreRange)', () {
      late _Origin origin;
      setUp(() async {
        origin = _Origin(ignoreRange: ignoreRange);
        await origin.start();
      });
      tearDown(() => origin.server.close(force: true));

      test(
        '2 MB prefix on disk still plays the full 5 MB, byte for byte',
        () async {
          final source = VideoSource(url: origin.url('/big.mp4'));
          final prefix = await manager.prefetch(source);
          expect(prefix, isNotNull);
          expect(File(prefix!).lengthSync(), 2 * 1024 * 1024);
          expect(manager.getCachedPath(source.cacheKey), isNull);

          final proxied = await manager.playbackUrlFor(source);
          expect(proxied, startsWith('http://127.0.0.1:'));
          final res = await _get(proxied!);
          expect(res.status, 200);
          expect(res.body.length, origin.body.length);
          expect(res.body, origin.body);

          // Written through: the whole file is now cached and served from disk.
          await _eventually(
            () => manager.getCachedPath(source.cacheKey) != null,
          );
          expect(manager.getCachedPath(source.cacheKey), isNotNull);
          final before = origin.requests.length;
          final again = await _get(proxied);
          expect(again.body, origin.body);
          expect(origin.requests.length, before);
        },
      );

      test('Range request returns the exact slice', () async {
        final source = VideoSource(url: origin.url('/big.mp4'));
        await manager.prefetch(source);
        final proxied = (await manager.playbackUrlFor(source))!;

        final inPrefix = await _get(proxied, range: 'bytes=1000-1999');
        expect(inPrefix.status, 206);
        expect(inPrefix.body, origin.body.sublist(1000, 2000));
        expect(
          inPrefix.headers.value('content-range'),
          'bytes 1000-1999/${origin.body.length}',
        );

        // Straddles the end of the cached prefix.
        const a = 2 * 1024 * 1024 - 500;
        final straddle = await _get(proxied, range: 'bytes=$a-${a + 999}');
        expect(straddle.status, 206);
        expect(straddle.body, origin.body.sublist(a, a + 1000));

        // Entirely past the prefix.
        const b = 4 * 1024 * 1024;
        final beyond = await _get(proxied, range: 'bytes=$b-${b + 99}');
        expect(beyond.body, origin.body.sublist(b, b + 100));
      });
    });
  }

  group('HLS', () {
    late _Origin origin;
    setUp(() async {
      origin = _Origin();
      await origin.start();
    });
    tearDown(() => origin.server.close(force: true));

    test('playlist URIs are resolved and routed through the proxy', () async {
      final source = VideoSource(url: origin.url('/hls/master.m3u8'));
      final proxied = (await manager.playbackUrlFor(source))!;
      expect(Uri.parse(proxied).path, endsWith('/master.m3u8'));

      final master = utf8.decode((await _get(proxied)).body);
      final variantUrls = master
          .split('\n')
          .where((l) => l.isNotEmpty && !l.startsWith('#'))
          .toList();
      expect(variantUrls, hasLength(2));
      for (final v in variantUrls) {
        expect(v, startsWith('http://127.0.0.1:${manager.proxyPort}/v/'));
      }
      expect(
        Uri.parse(variantUrls[0]).queryParameters['u'],
        origin.url('/hls/low/index.m3u8'),
      );
      expect(
        Uri.parse(variantUrls[1]).queryParameters['u'],
        origin.url('/hls/high/index.m3u8'),
      );

      final media = utf8.decode((await _get(variantUrls[0])).body);
      final segs = media
          .split('\n')
          .where((l) => l.isNotEmpty && !l.startsWith('#'))
          .toList();
      expect(segs.map((s) => Uri.parse(s).queryParameters['u']), [
        origin.url('/hls/low/seg0.ts'),
        origin.url('/hls/shared/seg1.ts'),
      ]);
      // Init segment proxied, key made absolute but never proxied.
      expect(media, contains('URI="http://127.0.0.1:${manager.proxyPort}/v/'));
      expect(media, contains('URI="${origin.url('/hls/low/key.bin')}"'));

      final seg = await _get(segs.first);
      expect(utf8.decode(seg.body), 'segment:/hls/low/seg0.ts');
      await _eventually(() => manager.isCached(origin.url('/hls/low/seg0.ts')));
      expect(manager.isCached(origin.url('/hls/low/seg0.ts')), isTrue);
    });

    test('prefetch stores playlists and the first segments', () async {
      final source = VideoSource(url: origin.url('/hls/master.m3u8'));
      final path = await manager.prefetch(source, hlsSeconds: 4);
      expect(path, isNotNull);
      expect(manager.isCached(source.cacheKey), isTrue);
      expect(manager.isCached(origin.url('/hls/low/index.m3u8')), isTrue);
      expect(manager.isCached(origin.url('/hls/low/init.mp4')), isTrue);
      expect(manager.isCached(origin.url('/hls/low/seg0.ts')), isTrue);
      expect(manager.isCached(origin.url('/hls/shared/seg1.ts')), isFalse);
    });
  });

  group('errors and headers', () {
    late _Origin origin;
    setUp(() async {
      origin = _Origin();
      await origin.start();
    });
    tearDown(() => origin.server.close(force: true));

    test('origin failure answers 502', () async {
      final source = VideoSource(url: origin.url('/missing.mp4'));
      final proxied = (await manager.playbackUrlFor(source))!;
      final res = await _get(proxied);
      expect(res.status, 502);
    });

    test('origin headers are forwarded but never put in the URL', () async {
      final source = VideoSource(
        url: origin.url('/big.mp4'),
        headers: const {'Authorization': 'Bearer secret'},
      );
      final proxied = (await manager.playbackUrlFor(source))!;
      expect(proxied, isNot(contains('secret')));
      await _get(proxied, range: 'bytes=0-9');
      expect(
        origin.requests.last.headers.value('authorization'),
        'Bearer secret',
      );
    });

    test('DASH and non-network sources are not proxied', () async {
      expect(
        await manager.playbackUrlFor(
          VideoSource(url: origin.url('/a/manifest.mpd')),
        ),
        isNull,
      );
      expect(
        await manager.playbackUrlFor(
          const VideoSource(url: '/tmp/a.mp4', type: VideoSourceType.file),
        ),
        isNull,
      );
    });
  });
}
