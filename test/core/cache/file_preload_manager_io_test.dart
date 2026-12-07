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
}
