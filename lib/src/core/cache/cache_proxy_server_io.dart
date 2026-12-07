import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'file_preload_types.dart';
import 'hls_playlist.dart';

/// Storage hooks the [CacheProxyServer] needs from the disk cache.
///
/// Implemented by the native `FilePreloadManager`. Kept as an interface so
/// the proxy can be tested in isolation.
abstract interface class ProxyCacheStore {
  /// The cached prefix (or whole file) for [cacheKey], if any.
  CachedFile? entryFor(String cacheKey);

  /// Absolute path where bytes for [cacheKey] are stored.
  String filePathFor(String cacheKey, String originUrl);

  /// Try to become the single writer for [cacheKey]. Returns `false` when a
  /// prefetch or another proxy request is already appending to the file.
  bool beginWrite(String cacheKey);

  /// Release the writer slot taken with [beginWrite].
  void endWrite(String cacheKey);

  /// Record that the file for [cacheKey] now holds [sizeBytes] bytes.
  void recordBytes({
    required String cacheKey,
    required String path,
    required int sizeBytes,
    int? totalBytes,
    String? contentType,
    String? etag,
  });

  /// Called when bytes were served to the player. [fromDisk] bytes came from
  /// the cache, [fromNetwork] bytes from the origin; [networkMs] is the time
  /// spent receiving the network part.
  void reportTransfer({
    required String cacheKey,
    required int fromDisk,
    required int fromNetwork,
    required int networkMs,
  });

  /// Called when the origin request failed.
  void reportError(String code, String message);
}

/// A loopback HTTP server that lets the player stream through the disk
/// cache ("play while caching").
///
/// The player is handed `http://127.0.0.1:<port>/v/<hash>/<name>?u=<origin>`.
/// For every request the proxy:
///
/// * serves the bytes that are already on disk straight from the file,
/// * fetches the remainder from the origin and streams it to the player,
/// * appends origin bytes that continue the cached prefix to the file, so
///   the next play of the same video is served from disk,
/// * honours `Range` requests (players seek and probe with them),
/// * rewrites HLS playlists so that every segment, variant and init-segment
///   URI points back at the proxy, absolute and correctly resolved,
/// * answers `502 Bad Gateway` when the origin fails.
///
/// Origin request headers (auth tokens, cookies) are kept in memory keyed by
/// the cache key and never written into the URL.
class CacheProxyServer {
  /// Creates a proxy backed by [store]. Call [start] before [urlFor].
  CacheProxyServer({
    required this.store,
    HttpClient? client,
    this.connectionTimeout = const Duration(seconds: 15),
  }) : _client = client ?? HttpClient() {
    _client.connectionTimeout = connectionTimeout;
    _client.autoUncompress = false;
  }

  /// The disk cache backing this proxy.
  final ProxyCacheStore store;

  /// Timeout for connecting to the origin.
  final Duration connectionTimeout;

  final HttpClient _client;
  HttpServer? _server;
  Future<void>? _starting;

  /// Origin headers, keyed by cache key.
  final Map<String, Map<String, String>> _headers = {};

  /// Cache key for each proxied path hash.
  final Map<String, String> _keysByHash = {};

  /// The port the proxy listens on, or `null` before [start].
  int? get port => _server?.port;

  /// Whether the proxy is listening.
  bool get isRunning => _server != null;

  /// Bind to an ephemeral loopback port. Safe to call more than once.
  Future<void> start() {
    if (_server != null) return Future<void>.value();
    return _starting ??= () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.autoCompress = false;
      server.listen(_handle, onError: (_) {});
      _server = server;
    }();
  }

  /// The proxy URL that plays [originUrl] through the cache.
  ///
  /// [headers] are sent to the origin for this key and for every URI found
  /// in an HLS playlist served under it.
  Uri urlFor(
    String originUrl, {
    String? cacheKey,
    Map<String, String> headers = const {},
  }) {
    final server = _server;
    if (server == null) {
      throw StateError('CacheProxyServer.start() has not completed');
    }
    final key = cacheKey ?? originUrl;
    if (headers.isNotEmpty) _headers[key] = Map.of(headers);
    final hash = sha256.convert(utf8.encode(key)).toString().substring(0, 32);
    _keysByHash[hash] = key;
    final origin = Uri.parse(originUrl);
    final name = origin.pathSegments.isEmpty || origin.pathSegments.last.isEmpty
        ? 'media'
        : origin.pathSegments.last;
    return Uri(
      scheme: 'http',
      host: InternetAddress.loopbackIPv4.address,
      port: server.port,
      pathSegments: ['v', hash, name],
      queryParameters: {'u': originUrl},
    );
  }

  /// Stop listening and close origin connections.
  Future<void> close() async {
    final server = _server;
    _server = null;
    _starting = null;
    await server?.close(force: true);
    _client.close(force: true);
  }

  // ─────────────────────────── Request handling ───────────────────────────

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final segments = request.uri.pathSegments;
      final origin = request.uri.queryParameters['u'];
      if (segments.length < 2 || segments.first != 'v' || origin == null) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final key = _keysByHash[segments[1]] ?? origin;
      final headers = _headers[key] ?? const <String, String>{};

      if (isHlsPlaylistUrl(origin)) {
        await _servePlaylist(request, key, origin, headers);
      } else {
        await _serveMedia(request, key, origin, headers);
      }
    } catch (e) {
      store.reportError('PROXY_FAILED', '$e');
      try {
        response.statusCode = HttpStatus.badGateway;
        await response.close();
      } catch (_) {
        // Headers already sent or client gone — nothing more to do.
      }
    }
  }

  /// Serve an HLS playlist with every URI rewritten to go through the proxy.
  Future<void> _servePlaylist(
    HttpRequest request,
    String key,
    String origin,
    Map<String, String> headers,
  ) async {
    String? text;
    final cached = store.entryFor(key);
    if (cached != null && cached.isWholeFile) {
      try {
        text = await File(cached.path).readAsString();
      } catch (_) {
        text = null;
      }
    }

    if (text == null) {
      final upstream = await _openOrigin(origin, headers, null);
      if (upstream.statusCode >= 400) {
        await upstream.drain<void>();
        throw HttpException('origin ${upstream.statusCode}', uri: request.uri);
      }
      final bytes = await _collect(upstream);
      text = utf8.decode(bytes, allowMalformed: true);
      // Only finished playlists are cached; live playlists change.
      if (isCacheablePlaylist(text) && store.beginWrite(key)) {
        try {
          final path = store.filePathFor(key, origin);
          await File(path).writeAsBytes(bytes, flush: true);
          store.recordBytes(
            cacheKey: key,
            path: path,
            sizeBytes: bytes.length,
            totalBytes: bytes.length,
            contentType: 'application/vnd.apple.mpegurl',
          );
        } finally {
          store.endWrite(key);
        }
      }
    }

    final rewritten = rewriteHlsPlaylist(
      text,
      playlistUrl: Uri.parse(origin),
      mapUri: (absolute) => urlFor(absolute.toString(), headers: headers),
    );
    final body = utf8.encode(rewritten);
    final response = request.response;
    response.statusCode = HttpStatus.ok;
    response.headers.contentType = ContentType(
      'application',
      'vnd.apple.mpegurl',
    );
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    response.contentLength = body.length;
    if (request.method != 'HEAD') response.add(body);
    await response.close();
  }

  /// Serve a media resource (progressive file or segment).
  Future<void> _serveMedia(
    HttpRequest request,
    String key,
    String origin,
    Map<String, String> headers,
  ) async {
    final response = request.response;
    final range = _parseRange(request.headers.value(HttpHeaders.rangeHeader));
    final entry = store.entryFor(key);
    final cachedLen = entry?.sizeBytes ?? 0;
    final total = entry?.totalBytes;
    final start = range?.start ?? 0;
    final isHead = request.method == 'HEAD';

    // Fast path: we know the full length and the request starts inside the
    // cached prefix — answer immediately from disk, then continue from the
    // origin if the requested range runs past the prefix.
    if (entry != null && total != null && start < cachedLen) {
      final end = (range?.end ?? total - 1).clamp(start, total - 1);
      _writeHeaders(
        response,
        partial: range != null,
        start: start,
        end: end,
        total: total,
        contentType: entry.contentType ?? _mimeForPath(Uri.parse(origin).path),
      );
      if (isHead) {
        await response.close();
        return;
      }

      final diskEnd = end + 1 < cachedLen ? end + 1 : cachedLen;
      await response.addStream(File(entry.path).openRead(start, diskEnd));
      var fromNetwork = 0;
      var networkMs = 0;
      if (end + 1 > cachedLen) {
        final sw = Stopwatch()..start();
        final upstream = await _openOrigin(
          origin,
          headers,
          'bytes=$cachedLen-$end',
        );
        if (upstream.statusCode >= 400) {
          await upstream.drain<void>();
          throw HttpException('origin ${upstream.statusCode} for $origin');
        }
        fromNetwork = await _relay(
          response: response,
          upstream: upstream,
          key: key,
          origin: origin,
          clientStart: cachedLen,
          clientEnd: end,
          entry: entry,
          total: total,
        );
        networkMs = sw.elapsedMilliseconds;
      }
      store.reportTransfer(
        cacheKey: key,
        fromDisk: diskEnd - start,
        fromNetwork: fromNetwork,
        networkMs: networkMs,
      );
      await response.close();
      return;
    }

    // Slow path: nothing useful on disk for this range — relay the origin.
    final sw = Stopwatch()..start();
    final upstream = await _openOrigin(
      origin,
      headers,
      request.headers.value(HttpHeaders.rangeHeader),
    );
    if (upstream.statusCode >= 400) {
      await upstream.drain<void>();
      store.reportError(
        'ORIGIN_HTTP_${upstream.statusCode}',
        'Origin returned ${upstream.statusCode} for $origin',
      );
      response.statusCode = HttpStatus.badGateway;
      await response.close();
      return;
    }

    final upstreamTotal = _totalFrom(upstream);
    final upstreamType = upstream.headers.value(HttpHeaders.contentTypeHeader);
    int clientStart;
    int? clientEnd;
    if (upstream.statusCode == HttpStatus.partialContent) {
      clientStart =
          _contentRangeStart(upstream.headers.value('content-range')) ?? 0;
      response.statusCode = HttpStatus.partialContent;
      final contentRange = upstream.headers.value('content-range');
      if (contentRange != null) {
        response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
      }
      if (upstream.contentLength >= 0) {
        response.contentLength = upstream.contentLength;
        clientEnd = clientStart + upstream.contentLength - 1;
      }
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (upstreamType != null) {
        response.headers.set(HttpHeaders.contentTypeHeader, upstreamType);
      }
    } else if (range != null && upstreamTotal != null) {
      // The origin ignored Range and sent the whole body: answer the range
      // ourselves so the player gets what it asked for.
      clientStart = start;
      clientEnd = (range.end ?? upstreamTotal - 1).clamp(
        start,
        upstreamTotal - 1,
      );
      _writeHeaders(
        response,
        partial: true,
        start: clientStart,
        end: clientEnd,
        total: upstreamTotal,
        contentType: upstreamType,
      );
    } else {
      clientStart = 0;
      clientEnd = upstreamTotal == null ? null : upstreamTotal - 1;
      response.statusCode = HttpStatus.ok;
      if (upstreamTotal != null) response.contentLength = upstreamTotal;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (upstreamType != null) {
        response.headers.set(HttpHeaders.contentTypeHeader, upstreamType);
      }
    }
    if (isHead) {
      await upstream.drain<void>();
      await response.close();
      return;
    }

    final forwarded = await _relay(
      response: response,
      upstream: upstream,
      key: key,
      origin: origin,
      clientStart: clientStart,
      clientEnd: clientEnd,
      entry: entry,
      total: upstreamTotal,
    );
    store.reportTransfer(
      cacheKey: key,
      fromDisk: 0,
      fromNetwork: forwarded,
      networkMs: sw.elapsedMilliseconds,
    );
    await response.close();
  }

  void _writeHeaders(
    HttpResponse response, {
    required bool partial,
    required int start,
    required int end,
    required int total,
    required String? contentType,
  }) {
    response.statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok;
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (contentType != null) {
      response.headers.set(HttpHeaders.contentTypeHeader, contentType);
    }
    response.contentLength = end - start + 1;
    if (partial) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$total',
      );
    }
  }

  /// Copy origin bytes to the player and, where they continue the cached
  /// prefix, append them to the cache file.
  ///
  /// [upstream] starts at absolute offset 0 for a `200` and at its
  /// `Content-Range` start for a `206`. Only bytes in
  /// [clientStart]..[clientEnd] (inclusive, `null` = to the end) are sent to
  /// the player. Returns the number of bytes forwarded.
  Future<int> _relay({
    required HttpResponse response,
    required HttpClientResponse upstream,
    required String key,
    required String origin,
    required int clientStart,
    required int? clientEnd,
    required CachedFile? entry,
    required int? total,
  }) async {
    var pos = upstream.statusCode == HttpStatus.partialContent
        ? _contentRangeStart(upstream.headers.value('content-range')) ?? 0
        : 0;
    var written = entry?.sizeBytes ?? 0;
    final path = entry?.path ?? store.filePathFor(key, origin);
    final canWrite = pos <= written && store.beginWrite(key);
    final sink = canWrite
        ? File(path)
              .openWrite(mode: written > 0 ? FileMode.append : FileMode.write)
        : null;
    var forwarded = 0;
    var wroteAny = false;

    final controller = StreamController<List<int>>();
    late final StreamSubscription<List<int>> sub;
    var done = false;
    void finish() {
      if (done) return;
      done = true;
      unawaited(sub.cancel());
      unawaited(controller.close());
    }

    sub = upstream.listen(
      (chunk) {
        final chunkStart = pos;
        final chunkEnd = pos + chunk.length; // exclusive
        pos = chunkEnd;

        if (sink != null && written >= chunkStart && written < chunkEnd) {
          // Never cache past what the player asked for when the origin
          // ignores Range; the next request continues from there.
          final limit = clientEnd == null ? chunkEnd : clientEnd + 1;
          final to = chunkEnd < limit ? chunkEnd : limit;
          if (to > written) {
            sink.add(chunk.sublist(written - chunkStart, to - chunkStart));
            written = to;
            wroteAny = true;
          }
        }

        final from = clientStart > chunkStart ? clientStart : chunkStart;
        final limit = clientEnd == null ? chunkEnd : clientEnd + 1;
        final to = chunkEnd < limit ? chunkEnd : limit;
        if (to > from) {
          controller.add(chunk.sublist(from - chunkStart, to - chunkStart));
          forwarded += to - from;
        }
        if (clientEnd != null && pos > clientEnd) finish();
      },
      onError: (Object e, StackTrace st) {
        if (!controller.isClosed) controller.addError(e, st);
        finish();
      },
      onDone: finish,
      cancelOnError: true,
    );
    controller.onCancel = () {
      if (!done) {
        done = true;
        return sub.cancel();
      }
    };

    try {
      await response.addStream(controller.stream);
    } finally {
      if (sink != null) {
        await sink.flush();
        await sink.close();
        if (wroteAny) {
          store.recordBytes(
            cacheKey: key,
            path: path,
            sizeBytes: written,
            totalBytes: total,
            contentType:
                entry?.contentType ??
                upstream.headers.value(HttpHeaders.contentTypeHeader),
            etag: upstream.headers.value(HttpHeaders.etagHeader) ?? entry?.etag,
          );
        }
        store.endWrite(key);
      }
    }
    return forwarded;
  }

  Future<HttpClientResponse> _openOrigin(
    String origin,
    Map<String, String> headers,
    String? range,
  ) async {
    final request = await _client.getUrl(Uri.parse(origin));
    request.followRedirects = true;
    for (final h in headers.entries) {
      request.headers.set(h.key, h.value);
    }
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    return request.close();
  }

  static Future<List<int>> _collect(Stream<List<int>> stream) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static String? _mimeForPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.ts')) return 'video/mp2t';
    if (lower.endsWith('.m4s')) return 'video/iso.segment';
    if (lower.endsWith('.aac')) return 'audio/aac';
    return null;
  }

  static ({int start, int? end})? _parseRange(String? header) {
    if (header == null) return null;
    final match = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(header);
    if (match == null) return null;
    final a = match.group(1)!;
    final b = match.group(2)!;
    if (a.isEmpty) return null; // suffix ranges: let the origin answer
    return (start: int.parse(a), end: b.isEmpty ? null : int.parse(b));
  }

  static int? _contentRangeStart(String? header) {
    if (header == null) return null;
    final match = RegExp(r'bytes (\d+)-').firstMatch(header);
    return match == null ? null : int.parse(match.group(1)!);
  }

  static int? _totalFrom(HttpClientResponse response) {
    if (response.statusCode == HttpStatus.partialContent) {
      final header = response.headers.value(HttpHeaders.contentRangeHeader);
      final match = header == null
          ? null
          : RegExp(r'/(\d+)$').firstMatch(header.trim());
      return match == null ? null : int.parse(match.group(1)!);
    }
    return response.contentLength >= 0 ? response.contentLength : null;
  }
}
