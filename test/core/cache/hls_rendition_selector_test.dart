import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/src/core/cache/hls_playlist.dart';
import 'package:video_pool/video_pool.dart';

import '../../mocks/mock_player_adapter.dart';

const _master = '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080
v1080/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=854x480
v480/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720
v720/index.m3u8
''';

const _media = '''
#EXTM3U
#EXT-X-TARGETDURATION:2
#EXTINF:2.0,
seg0.ts
#EXT-X-ENDLIST
''';

class _BandwidthManager extends FilePreloadManager {
  _BandwidthManager(String dir) : super(cacheDirectory: dir);
  final samples = StreamController<PoolEvent>.broadcast();
  @override
  Stream<PoolEvent> get events => samples.stream;
}

void main() {
  setUpAll(() {
    registerPlayerAdapterFallbacks();
    HttpOverrides.global = null;
  });

  final variants = HlsPlaylist.parse(
    _master,
    Uri.parse('https://cdn.example.com/a/master.m3u8'),
  ).variants;

  group('HlsRenditionSelector', () {
    const selector = HlsRenditionSelector();

    test('1 Mbps picks 480p, 8 Mbps picks 1080p', () {
      expect(
        selector.select(variants, bandwidthBitsPerSec: 1000000).height,
        480,
      );
      expect(
        selector.select(variants, bandwidthBitsPerSec: 8000000).height,
        1080,
      );
      expect(
        selector.select(variants, bandwidthBitsPerSec: 4000000).height,
        720,
      );
    });

    test('no measurement or too little bandwidth picks the lowest', () {
      expect(selector.select(variants).height, 480);
      expect(
        selector.select(variants, bandwidthBitsPerSec: 100000).height,
        480,
      );
    });

    test('maxHeight caps the choice', () {
      const capped = HlsRenditionSelector(maxHeight: 720);
      expect(
        capped.select(variants, bandwidthBitsPerSec: 50000000).height,
        720,
      );
    });

    test('variant URIs resolve against the master', () {
      expect(
        selector.select(variants, bandwidthBitsPerSec: 8000000).uri.toString(),
        'https://cdn.example.com/a/v1080/index.m3u8',
      );
    });
  });

  group('pool and manager', () {
    late HttpServer server;
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('vp_abr');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final p = req.uri.path;
        if (p.endsWith('master.m3u8')) {
          req.response.write(_master);
        } else if (p.endsWith('index.m3u8')) {
          req.response.write(_media);
        } else {
          req.response.add(List<int>.filled(1000, 1));
        }
        await req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
      await dir.delete(recursive: true);
    });

    String master(int i) => 'http://127.0.0.1:${server.port}/s$i/master.m3u8';

    test(
      'hlsRendition resolves a master playlist to the chosen variant',
      () async {
        final manager = FilePreloadManager(cacheDirectory: dir.path);
        final source = VideoSource(url: master(0), headers: {'X-A': '1'});
        final r = await manager.hlsRendition(
          source,
          (v) => const HlsRenditionSelector().select(
            v,
            bandwidthBitsPerSec: 8000000,
          ),
        );
        expect(r!.url, 'http://127.0.0.1:${server.port}/s0/v1080/index.m3u8');
        expect(r.cacheKey, r.url);
        expect(r.headers, {'X-A': '1'});
        // A media playlist is not a master: nothing to choose.
        expect(await manager.hlsRendition(r, (v) => v.first), isNull);
        await manager.dispose();
      },
    );

    test(
      'once bandwidth is known the pool opens the chosen rendition',
      () async {
        final manager = _BandwidthManager(dir.path);
        final opened = <String>[];
        MockPlayerAdapter mk() {
          final a = MockPlayerAdapter();
          when(() => a.estimatedMemoryBytes).thenReturn(1);
          when(() => a.stateNotifier)
              .thenReturn(ValueNotifier(const PlayerState()));
          when(() => a.isReusable).thenReturn(true);
          when(() => a.videoWidget).thenReturn(const SizedBox());
          when(() => a.swapSource(any())).thenAnswer((inv) async {
            final s = inv.positionalArguments.first as VideoSource;
            opened.add(Uri.parse(s.url).queryParameters['u'] ?? s.url);
          });
          when(() => a.prepare()).thenAnswer((_) async {});
          when(() => a.play()).thenAnswer((_) async {});
          when(() => a.pause()).thenAnswer((_) async {});
          when(() => a.dispose()).thenAnswer((_) async {});
          when(() => a.setVolume(any())).thenAnswer((_) async {});
          when(() => a.setLooping(any())).thenAnswer((_) async {});
          when(() => a.setSpeed(any())).thenAnswer((_) async {});
          return a;
        }

        final pool = VideoPool(
          config: const VideoPoolConfig(maxConcurrent: 2, preloadCount: 1),
          adapterFactory: (_) => mk(),
          sourceResolver: (i) => VideoSource(url: master(i)),
          filePreloadManager: manager,
        );

        // No measurement yet: the first item gets the master playlist.
        pool.onVisibilityChanged(primaryIndex: 0, visibilityRatios: {0: 1.0});
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(opened.first, master(0));

        // 1 MB/s = 8 Mbps measured.
        manager.samples.add(
          CacheEvent(
            cacheKey: 'probe',
            action: CacheAction.miss,
            sizeBytes: 1024 * 1024,
            downloadDurationMs: 1000,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        pool.onVisibilityChanged(primaryIndex: 1, visibilityRatios: {1: 1.0});
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(
          opened,
          contains('http://127.0.0.1:${server.port}/s2/v1080/index.m3u8'),
        );
        await pool.dispose();
      },
    );
  });
}
