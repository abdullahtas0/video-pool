import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import '../events/pool_event.dart';
import '../memory/lru_cache.dart';
import '../models/video_source.dart';
import 'cache_proxy_server_io.dart';
import 'file_preload_types.dart';
import 'hls_playlist.dart';

/// Parameters passed to the download isolate.
class _DownloadParams {
  const _DownloadParams({
    required this.url,
    required this.destPath,
    required this.headers,
    required this.bytesToFetch,
    required this.connectionTimeoutSeconds,
    this.resumeFromByte = 0,
    this.etag,
  });

  final String url;
  final String destPath;
  final Map<String, String> headers;
  final int bytesToFetch;
  final int connectionTimeoutSeconds;

  /// Byte offset to resume from. 0 = fresh download.
  final int resumeFromByte;

  /// ETag from a previous partial download, used for If-Range validation.
  final String? etag;
}

/// Result returned from the download isolate.
class _DownloadResult {
  const _DownloadResult({
    required this.path,
    required this.sizeBytes,
    this.error,
    this.etag,
    this.totalBytes,
    this.contentType,
  });

  final String path;
  final int sizeBytes;
  final String? error;

  /// ETag from the server response headers, stored for future resume.
  final String? etag;

  /// Full size of the remote resource, when the server reported it.
  final int? totalBytes;

  /// MIME type reported by the server.
  final String? contentType;
}

/// A prefetch waiting for a download slot.
class _QueuedFetch {
  _QueuedFetch(this.run);
  final Future<void> Function() run;
  bool cancelled = false;
}

/// Disk cache for video data with a loopback "play while caching" proxy.
///
/// Two complementary mechanisms share one on-disk store:
///
/// * **Prefetch** — [prefetch] downloads the first bytes of an upcoming
///   video (or the playlist plus first segments of an HLS stream) in a
///   background isolate, so the next swipe starts from disk.
/// * **Proxy** — [playbackUrlFor] returns a `http://127.0.0.1:<port>/...`
///   URL. The player streams through it: cached bytes come from disk, the
///   rest from the origin, and origin bytes are appended to the cache while
///   they play. A partial prefix is therefore never mistaken for the whole
///   video, and HLS playlists are rewritten so relative segment URIs resolve.
///
/// An [LruCache] index evicts the least recently used entries when either
/// `maxEntries` or [maxCacheSizeBytes] is exceeded; evicted files are deleted
/// from disk. Keys locked with [lockKey] (in use by a player) are never
/// evicted.
///
/// Usage:
/// ```dart
/// final manager = FilePreloadManager(cacheDirectory: '/tmp/video_cache');
/// await manager.loadManifest();
/// await manager.prefetch(nextSource);           // warm the next video
/// final url = await manager.playbackUrlFor(src); // play through the cache
/// ```
class FilePreloadManager implements ProxyCacheStore {
  /// Creates a [FilePreloadManager].
  ///
  /// [cacheDirectory] must be a writable directory path.
  /// [maxCacheSizeBytes] defaults to 500 MB.
  /// [maxEntries] defaults to 100 entries in the LRU index.
  /// [connectionTimeoutSeconds] defaults to 15 seconds.
  /// [maxConcurrentDownloads] caps parallel prefetch downloads (default 2);
  /// queued prefetches can still be cancelled with [cancelPrefetch].
  FilePreloadManager({
    required this.cacheDirectory,
    this.maxCacheSizeBytes = 500 * 1024 * 1024,
    int maxEntries = 100,
    this.connectionTimeoutSeconds = 15,
    this.maxConcurrentDownloads = 2,
  }) {
    _diskCache = LruCache<String, CachedFile>(
      maxSize: maxEntries,
      // Entries in use by a player or being written are never evicted.
      canEvict: (key, _) =>
          !_lockedKeys.contains(key) && !_writers.contains(key),
      // Capacity eviction deletes the file and fixes the size total.
      onEvict: (key, value) => unawaited(_onEvicted(key, value)),
    );
  }

  /// The directory where cached video files are stored.
  final String cacheDirectory;

  /// Maximum total size of all cached files in bytes. Default: 500 MB.
  final int maxCacheSizeBytes;

  /// HTTP connection timeout in seconds.
  final int connectionTimeoutSeconds;

  /// Maximum number of prefetch downloads running at the same time.
  final int maxConcurrentDownloads;

  /// In-memory LRU index of cached files.
  late final LruCache<String, CachedFile> _diskCache;

  /// Ongoing prefetch operations keyed by cache key.
  final Map<String, Completer<String?>> _activeFetches = {};

  /// Prefetches waiting for a download slot, keyed by cache key.
  final LinkedHashMap<String, _QueuedFetch> _queue = LinkedHashMap();
  int _runningDownloads = 0;

  /// Keys that are currently in use by a player and must not be evicted.
  final Set<String> _lockedKeys = {};

  /// Keys whose file is currently being written (prefetch or proxy).
  final Set<String> _writers = {};

  /// Track total size of cached data on disk.
  int _currentCacheSizeBytes = 0;

  /// Consecutive resume failure counts per cache key.
  final Map<String, int> _retryCount = {};

  CacheProxyServer? _proxy;
  Timer? _manifestTimer;

  bool _disposed = false;

  final StreamController<PoolEvent> _events =
      StreamController<PoolEvent>.broadcast();

  /// Diagnostic events from the cache: errors, hits and misses of proxied
  /// requests (with transfer sizes and timings), evictions and completed
  /// prefetches. [VideoPool] forwards these into its own event stream.
  Stream<PoolEvent> get events => _events.stream;

  void _emit(PoolEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  void _reportError(String code, String message) {
    debugPrint('[video_pool] $code $message');
    _emit(ErrorEvent(code: code, message: message, fatal: false));
  }

  /// Current total size of cached files on disk.
  int get currentCacheSizeBytes => _currentCacheSizeBytes;

  /// Whether the given [cacheKey] has a cache entry (prefix or whole file).
  bool isCached(String cacheKey) => _diskCache.containsKey(cacheKey);

  /// Returns the local path only when the **entire** resource is on disk.
  ///
  /// A prefetched prefix is not a playable file on its own — play it through
  /// [playbackUrlFor] instead, which continues from the network.
  String? getCachedPath(String cacheKey) {
    final cached = _diskCache.get(cacheKey);
    if (cached == null || !cached.complete || !cached.isWholeFile) return null;
    return cached.path;
  }

  /// The cache entry for [cacheKey] (prefix or whole file), if any.
  CachedFile? cachedEntry(String cacheKey) => _diskCache.get(cacheKey);

  /// Get extracted thumbnail path for a cache key, if available.
  ///
  /// Returns `null` if the video is not cached or the thumbnail file
  /// does not exist on disk.
  String? getThumbnailPath(String cacheKey) {
    final cached = _diskCache.get(cacheKey);
    if (cached == null) return null;
    final thumbPath = _thumbnailPathForKey(cacheKey);
    if (File(thumbPath).existsSync()) return thumbPath;
    return null;
  }

  /// Build a deterministic thumbnail file path from a cache key.
  String _thumbnailPathForKey(String cacheKey) {
    final hash = sha256.convert(utf8.encode(cacheKey)).toString();
    return '$cacheDirectory/thumb_$hash.jpg';
  }

  /// Lock a cache key to prevent eviction while a player is using it.
  void lockKey(String cacheKey) => _lockedKeys.add(cacheKey);

  /// Unlock a cache key, allowing it to be evicted if needed.
  void unlockKey(String cacheKey) => _lockedKeys.remove(cacheKey);

  /// Whether the given [cacheKey] is currently locked.
  bool isLocked(String cacheKey) => _lockedKeys.contains(cacheKey);

  // ───────────────────────────── Proxy ────────────────────────────────────

  /// The URL the player should open to stream [source] through the cache,
  /// or `null` when the source must be played directly (non-network
  /// sources and DASH manifests, whose relative URLs cannot be rewritten).
  ///
  /// Starts the loopback proxy on first use.
  Future<String?> playbackUrlFor(VideoSource source) async {
    if (_disposed) return null;
    if (source.type != VideoSourceType.network) return null;
    if (isDashManifestUrl(source.url)) return null;
    final uri = Uri.tryParse(source.url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return null;
    }
    try {
      final proxy = _proxy ??= CacheProxyServer(
        store: this,
        connectionTimeout: Duration(seconds: connectionTimeoutSeconds),
      );
      await proxy.start();
      if (_disposed) return null;
      return proxy
          .urlFor(
            source.url,
            cacheKey: source.cacheKey,
            headers: source.headers,
          )
          .toString();
    } catch (e) {
      _reportError('PROXY_START_FAILED', '$e');
      return null;
    }
  }

  /// Resolves the HLS master playlist [source] to one of its variants.
  ///
  /// [choose] picks from the variants. Returns a source for the chosen
  /// variant's media playlist (same headers, the variant URL as cache key),
  /// or `null` when [source] is not an HLS master playlist or cannot be
  /// fetched. The master playlist is cached like any prefetched playlist.
  Future<VideoSource?> hlsRendition(
    VideoSource source,
    HlsVariant Function(List<HlsVariant> variants) choose,
  ) async {
    if (_disposed || source.type != VideoSourceType.network) return null;
    if (!isHlsPlaylistUrl(source.url)) return null;
    try {
      final top = await _fetchPlaylist(
        source.cacheKey,
        source.url,
        source.headers,
      );
      if (top == null) return null;
      final playlist = HlsPlaylist.parse(top.text, Uri.parse(source.url));
      if (!playlist.isMaster || playlist.variants.isEmpty) return null;
      final chosen = choose(playlist.variants).uri.toString();
      return source.copyWith(url: chosen, cacheKey: chosen);
    } catch (e) {
      _reportError('HLS_RENDITION_FAILED', '${source.url}: $e');
      return null;
    }
  }

  /// The proxy's port, or `null` while it is not running.
  int? get proxyPort => _proxy?.port;

  @override
  CachedFile? entryFor(String cacheKey) => _diskCache.get(cacheKey);

  @override
  String filePathFor(String cacheKey, String originUrl) =>
      _filePathForKey(cacheKey, originUrl);

  @override
  bool beginWrite(String cacheKey) {
    if (_disposed || _writers.contains(cacheKey)) return false;
    _writers.add(cacheKey);
    return true;
  }

  @override
  void endWrite(String cacheKey) => _writers.remove(cacheKey);

  @override
  void recordBytes({
    required String cacheKey,
    required String path,
    required int sizeBytes,
    int? totalBytes,
    String? contentType,
    String? etag,
  }) {
    if (_disposed) return;
    final old = _diskCache.remove(cacheKey);
    if (old != null) _subtractSize(old.sizeBytes);
    if (sizeBytes <= 0) return;
    _putEntry(
      CachedFile(
        path: path,
        sizeBytes: sizeBytes,
        cachedAt: old?.cachedAt ?? DateTime.now(),
        cacheKey: cacheKey,
        etag: etag ?? old?.etag,
        targetBytes: old?.targetBytes ?? sizeBytes,
        totalBytes: totalBytes ?? old?.totalBytes,
        contentType: contentType ?? old?.contentType,
      ),
    );
    unawaited(_evictIfNeeded(0, protect: cacheKey));
    _scheduleManifestSave();
  }

  @override
  void reportTransfer({
    required String cacheKey,
    required int fromDisk,
    required int fromNetwork,
    required int networkMs,
  }) {
    _emit(
      CacheEvent(
        cacheKey: cacheKey,
        action: fromDisk > 0 ? CacheAction.hit : CacheAction.miss,
        sizeBytes: fromNetwork,
        diskBytes: fromDisk,
        downloadDurationMs: fromNetwork > 0 ? networkMs : null,
      ),
    );
  }

  @override
  void reportError(String code, String message) => _reportError(code, message);

  // ──────────────────────────── Manifest ──────────────────────────────────

  /// Load the cache manifest from disk (cold-start recovery).
  ///
  /// Call this once after construction to recover cache state from a
  /// previous session. Entries whose files no longer exist on disk
  /// are silently skipped.
  ///
  /// After loading, runs [cleanupIncomplete] to remove stale partial files.
  Future<void> loadManifest() async {
    final manifestFile = File('$cacheDirectory/_manifest.json');
    if (!await manifestFile.exists()) return;

    try {
      final content = await manifestFile.readAsString();
      final List<dynamic> entries = json.decode(content) as List<dynamic>;

      for (final entry in entries) {
        final cached = CachedFile.fromJson(entry as Map<String, dynamic>);
        final file = File(cached.path);
        if (!await file.exists()) continue;
        // Trust the file, not the manifest, for the byte count.
        final actual = await file.length();
        final restored = actual == cached.sizeBytes
            ? cached
            : CachedFile(
                path: cached.path,
                sizeBytes: actual,
                cachedAt: cached.cachedAt,
                cacheKey: cached.cacheKey,
                complete: cached.complete,
                etag: cached.etag,
                targetBytes: cached.targetBytes,
                lastCheckedAt: cached.lastCheckedAt,
                totalBytes: cached.totalBytes,
                contentType: cached.contentType,
              );
        final previous = _diskCache.remove(restored.cacheKey);
        if (previous != null) _subtractSize(previous.sizeBytes);
        _putEntry(restored);
      }
    } catch (_) {
      // Manifest is corrupt or unreadable — start fresh.
    }

    await cleanupIncomplete();
  }

  /// Remove incomplete cache entries older than [maxAge].
  ///
  /// Called automatically at the end of [loadManifest], or can be called
  /// periodically to clean up stale partial downloads.
  Future<void> cleanupIncomplete({
    Duration maxAge = const Duration(hours: 24),
  }) async {
    final now = DateTime.now();
    final toRemove = <String>[];

    for (final entry in _diskCache.entries) {
      final cached = entry.value;
      if (!cached.complete) {
        final age = cached.lastCheckedAt ?? cached.cachedAt;
        if (now.difference(age) > maxAge) {
          toRemove.add(entry.key);
        }
      }
    }

    for (final key in toRemove) {
      final cached = _diskCache.remove(key);
      if (cached != null) {
        await _deleteFile(cached.path);
        _subtractSize(cached.sizeBytes);
      }
    }

    if (toRemove.isNotEmpty) await _saveManifest();
  }

  // ──────────────────────────── Prefetch ──────────────────────────────────

  /// Pre-fetch the start of [source] to disk.
  ///
  /// For progressive files the first [bytesToFetch] bytes are stored. For
  /// HLS (`.m3u8`) the playlist, one variant's playlist (chosen by
  /// [hlsVariantSelector], lowest bandwidth by default) and the segments
  /// covering the first [hlsSeconds] seconds are stored. DASH manifests and
  /// non-network sources are skipped.
  ///
  /// Returns the local file path of the stored prefix (or playlist) on
  /// success, or `null` on failure / cancel. The returned file is a prefix,
  /// not a standalone playable copy — play it via [playbackUrlFor].
  ///
  /// If an interrupted download exists, it is resumed with HTTP Range
  /// headers. After 3 consecutive resume failures for the same key, the
  /// partial file is deleted and `null` is returned.
  ///
  /// Multiple calls for the same cache key while a download is in-progress
  /// share the same future (de-duplication).
  Future<String?> prefetch(
    VideoSource source, {
    int bytesToFetch = 2 * 1024 * 1024,
    double hlsSeconds = 3,
    HlsVariant Function(List<HlsVariant> variants)? hlsVariantSelector,
  }) async {
    if (_disposed) return null;
    if (source.type != VideoSourceType.network) return null;
    if (isDashManifestUrl(source.url)) return null;

    final key = source.cacheKey;

    final existing = _diskCache.get(key);
    if (existing != null &&
        existing.complete &&
        !isHlsPlaylistUrl(source.url) &&
        (existing.isWholeFile || existing.sizeBytes >= bytesToFetch)) {
      return existing.path;
    }

    final inFlight = _activeFetches[key];
    if (inFlight != null) return inFlight.future;

    final completer = Completer<String?>();
    _activeFetches[key] = completer;

    _queue[key] = _QueuedFetch(() async {
      String? result;
      try {
        result = isHlsPlaylistUrl(source.url)
            ? await _prefetchHls(source, hlsSeconds, hlsVariantSelector)
            : await _prefetchFile(
                key: key,
                url: source.url,
                headers: source.headers,
                bytesToFetch: bytesToFetch,
              );
      } catch (e) {
        _reportError('PREFETCH_FAILED', '${source.url}: $e');
        result = null;
      }
      if (!completer.isCompleted) completer.complete(result);
    });
    _pumpQueue();

    try {
      return await completer.future;
    } finally {
      if (identical(_activeFetches[key], completer)) {
        _activeFetches.remove(key);
      }
    }
  }

  void _pumpQueue() {
    while (!_disposed &&
        _runningDownloads < maxConcurrentDownloads &&
        _queue.isNotEmpty) {
      final key = _queue.keys.first;
      final job = _queue.remove(key)!;
      if (job.cancelled) continue;
      _runningDownloads++;
      job.run().whenComplete(() {
        _runningDownloads--;
        _pumpQueue();
      });
    }
  }

  /// Download (or resume) a byte prefix of [url] into the cache.
  Future<String?> _prefetchFile({
    required String key,
    required String url,
    required Map<String, String> headers,
    required int bytesToFetch,
  }) async {
    if (_disposed) return null;
    if (!beginWrite(key)) {
      // The proxy is already streaming this key to disk.
      return _diskCache.get(key)?.path;
    }
    try {
      return await _prefetchFileLocked(
        key: key,
        url: url,
        headers: headers,
        bytesToFetch: bytesToFetch,
      );
    } finally {
      endWrite(key);
    }
  }

  Future<String?> _prefetchFileLocked({
    required String key,
    required String url,
    required Map<String, String> headers,
    required int bytesToFetch,
  }) async {
    final existing = _diskCache.get(key);
    var resumeFromByte = 0;
    String? resumeEtag;

    if (existing != null) {
      if (await File(existing.path).exists()) {
        if (existing.isWholeFile ||
            (existing.complete && existing.sizeBytes >= bytesToFetch)) {
          return existing.path;
        }
        resumeFromByte = existing.sizeBytes;
        resumeEtag = existing.etag;
      } else {
        _diskCache.remove(key);
        _subtractSize(existing.sizeBytes);
      }
    }

    await _evictIfNeeded(bytesToFetch - resumeFromByte, protect: key);
    await Directory(cacheDirectory).create(recursive: true);

    final destPath =
        (resumeFromByte > 0 ? existing?.path : null) ??
        _filePathForKey(key, url);
    final sw = Stopwatch()..start();

    // Build the params as a final local so the isolate closure captures
    // nothing but this sendable value object (capturing `this` would drag
    // the un-sendable Completers in [_activeFetches] along).
    final params = _DownloadParams(
      url: url,
      destPath: destPath,
      headers: Map<String, String>.of(headers),
      bytesToFetch: bytesToFetch,
      connectionTimeoutSeconds: connectionTimeoutSeconds,
      resumeFromByte: resumeFromByte,
      etag: resumeEtag,
    );
    final result = await Isolate.run<_DownloadResult>(
      () => _downloadEntry(params),
    );
    sw.stop();

    if (_disposed) return null;

    if (result.error != null) {
      _reportError('PREFETCH_FAILED', '$url: ${result.error}');
      _retryCount[key] = (_retryCount[key] ?? 0) + 1;

      if (_retryCount[key]! >= 3) {
        await _deleteFile(result.path);
        final partial = _diskCache.remove(key);
        if (partial != null) _subtractSize(partial.sizeBytes);
        _retryCount.remove(key);
        await _saveManifest();
        return null;
      }

      // Keep the partial file as an incomplete entry for a later resume.
      final partialFile = File(result.path);
      if (await partialFile.exists()) {
        final partialSize = await partialFile.length();
        if (partialSize > 0) {
          final oldEntry = _diskCache.remove(key);
          if (oldEntry != null) _subtractSize(oldEntry.sizeBytes);
          _putEntry(
            CachedFile(
              path: result.path,
              sizeBytes: partialSize,
              cachedAt: DateTime.now(),
              cacheKey: key,
              complete: false,
              etag: result.etag,
              targetBytes: bytesToFetch,
              lastCheckedAt: DateTime.now(),
              totalBytes: result.totalBytes ?? oldEntry?.totalBytes,
              contentType: result.contentType ?? oldEntry?.contentType,
            ),
          );
          await _saveManifest();
        }
      }
      return null;
    }

    _retryCount.remove(key);
    final oldEntry = _diskCache.remove(key);
    if (oldEntry != null) _subtractSize(oldEntry.sizeBytes);

    _putEntry(
      CachedFile(
        path: result.path,
        sizeBytes: result.sizeBytes,
        cachedAt: DateTime.now(),
        cacheKey: key,
        etag: result.etag,
        targetBytes: bytesToFetch,
        totalBytes: result.totalBytes ?? oldEntry?.totalBytes,
        contentType: result.contentType ?? oldEntry?.contentType,
      ),
    );
    _emit(
      CacheEvent(
        cacheKey: key,
        action: CacheAction.prefetchComplete,
        sizeBytes: result.sizeBytes - resumeFromByte,
        downloadDurationMs: sw.elapsedMilliseconds,
      ),
    );
    await _evictIfNeeded(0, protect: key);
    await _saveManifest();
    return result.path;
  }

  /// Prefetch an HLS stream: playlist(s) plus the first segments.
  Future<String?> _prefetchHls(
    VideoSource source,
    double seconds,
    HlsVariant Function(List<HlsVariant> variants)? selector,
  ) async {
    final top = await _fetchPlaylist(
      source.cacheKey,
      source.url,
      source.headers,
    );
    if (top == null) return null;
    var playlist = HlsPlaylist.parse(top.text, Uri.parse(source.url));
    if (playlist.isMaster) {
      final variants = playlist.variants;
      final chosen = selector != null
          ? selector(variants)
          : (List.of(
              variants,
            )..sort((a, b) => a.bandwidth - b.bandwidth)).first;
      final media = await _fetchPlaylist(
        chosen.uri.toString(),
        chosen.uri.toString(),
        source.headers,
      );
      if (media == null) return top.path;
      playlist = HlsPlaylist.parse(media.text, chosen.uri);
    }
    final targets = <Uri>[
      ?playlist.initSegment,
      for (final s in playlist.segmentsCovering(seconds)) s.uri,
    ];
    for (final uri in targets) {
      if (_disposed) return null;
      final url = uri.toString();
      await _prefetchFile(
        key: url,
        url: url,
        headers: source.headers,
        bytesToFetch: _maxSegmentBytes,
      );
    }
    return top.path;
  }

  /// Segments are cached whole; this caps a single segment download.
  static const int _maxSegmentBytes = 64 * 1024 * 1024;

  /// Download a playlist (or reuse the cached copy). Finished playlists are
  /// stored on disk; live playlists are only returned.
  Future<({String text, String? path})?> _fetchPlaylist(
    String key,
    String url,
    Map<String, String> headers,
  ) async {
    final cached = _diskCache.get(key);
    if (cached != null && cached.isWholeFile) {
      try {
        return (
          text: await File(cached.path).readAsString(),
          path: cached.path,
        );
      } catch (_) {
        // Fall through to the network.
      }
    }
    final client = HttpClient()
      ..connectionTimeout = Duration(seconds: connectionTimeoutSeconds);
    try {
      final request = await client.getUrl(Uri.parse(url));
      for (final h in headers.entries) {
        request.headers.set(h.key, h.value);
      }
      final response = await request.close();
      if (response.statusCode >= 400) {
        await response.drain<void>();
        _reportError('PREFETCH_FAILED', '$url: HTTP ${response.statusCode}');
        return null;
      }
      final bytes = await response.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      final text = utf8.decode(bytes, allowMalformed: true);
      if (!isCacheablePlaylist(text) || !beginWrite(key)) {
        return (text: text, path: null);
      }
      try {
        await Directory(cacheDirectory).create(recursive: true);
        final path = _filePathForKey(key, url);
        await File(path).writeAsBytes(bytes, flush: true);
        recordBytes(
          cacheKey: key,
          path: path,
          sizeBytes: bytes.length,
          totalBytes: bytes.length,
          contentType: 'application/vnd.apple.mpegurl',
        );
        return (text: text, path: path);
      } finally {
        endWrite(key);
      }
    } catch (e) {
      _reportError('PREFETCH_FAILED', '$url: $e');
      return null;
    } finally {
      client.close();
    }
  }

  /// Cancel a prefetch for [cacheKey].
  ///
  /// A prefetch still waiting for a download slot is dropped without
  /// touching the network. A download that already started cannot be
  /// interrupted (it runs in an isolate); its waiting callers receive `null`
  /// but the bytes it stores are kept as a valid prefix.
  void cancelPrefetch(String cacheKey) {
    final queued = _queue.remove(cacheKey);
    queued?.cancelled = true;
    final completer = _activeFetches.remove(cacheKey);
    if (completer != null && !completer.isCompleted) {
      completer.complete(null);
    }
  }

  /// Cancel every pending prefetch whose key is not in [keep].
  void cancelPrefetchesExcept(Set<String> keep) {
    for (final key in _activeFetches.keys.toList()) {
      if (!keep.contains(key)) cancelPrefetch(key);
    }
  }

  /// Cache keys with a prefetch queued or running.
  Set<String> get pendingPrefetchKeys => _activeFetches.keys.toSet();

  /// Clear the entire disk cache and reset size tracking.
  Future<void> clearCache() async {
    for (final key in _activeFetches.keys.toList()) {
      cancelPrefetch(key);
    }

    for (final entry in _diskCache.entries.toList()) {
      await _deleteFile(entry.value.path);
    }

    _diskCache.clear();
    _lockedKeys.clear();
    _retryCount.clear();
    _currentCacheSizeBytes = 0;

    await _deleteFile('$cacheDirectory/_manifest.json');
  }

  /// Insert [entry] into the index and add its size to the total.
  void _putEntry(CachedFile entry) {
    _diskCache.put(entry.cacheKey, entry);
    _currentCacheSizeBytes += entry.sizeBytes;
  }

  /// Evict least-recently-used entries until [additionalBytes] fit within
  /// [maxCacheSizeBytes]. Locked keys, keys being written and [protect] are
  /// skipped; when only those remain, the cache may temporarily exceed the
  /// limit.
  Future<void> _evictIfNeeded(int additionalBytes, {String? protect}) async {
    while (_currentCacheSizeBytes + additionalBytes > maxCacheSizeBytes &&
        _diskCache.length > 0) {
      String? victim;
      for (final key in _diskCache.keys) {
        if (key != protect &&
            !_lockedKeys.contains(key) &&
            !_writers.contains(key)) {
          victim = key;
          break;
        }
      }
      if (victim == null) break;

      final removed = _diskCache.remove(victim);
      if (removed != null) await _onEvicted(victim, removed);
    }
  }

  /// Delete the file of an evicted entry and fix the size accounting.
  Future<void> _onEvicted(String key, CachedFile value) async {
    _subtractSize(value.sizeBytes);
    _emit(
      CacheEvent(
        cacheKey: key,
        action: CacheAction.evict,
        sizeBytes: value.sizeBytes,
      ),
    );
    _scheduleManifestSave();
    await _deleteFile(value.path);
  }

  void _subtractSize(int bytes) {
    _currentCacheSizeBytes -= bytes;
    if (_currentCacheSizeBytes < 0) _currentCacheSizeBytes = 0;
  }

  /// Release all resources, stop the proxy and cancel pending prefetches.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;

    for (final job in _queue.values) {
      job.cancelled = true;
    }
    _queue.clear();
    for (final completer in _activeFetches.values) {
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    }
    _activeFetches.clear();
    _lockedKeys.clear();
    _retryCount.clear();
    _manifestTimer?.cancel();
    if (_diskCache.length > 0) await _saveManifest();
    await _proxy?.close();
    _proxy = null;
    await _events.close();
  }

  // ──────────────────────────── Helpers ──────────────────────────────────

  /// Build a deterministic file path from a cache key.
  ///
  /// Uses a SHA-256 hash for collision-resistant, filesystem-safe filenames
  /// and keeps the source's extension so the file type stays recognisable.
  String _filePathForKey(String key, String url) {
    final hash = sha256.convert(utf8.encode(key)).toString();
    return '$cacheDirectory/vp_$hash${_extensionOf(url)}';
  }

  static String _extensionOf(String url) {
    final path = Uri.tryParse(url)?.path ?? url;
    final name = path.split('/').last;
    final dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.length - 1) return '.bin';
    final ext = name.substring(dot).toLowerCase();
    if (ext.length > 6 || !RegExp(r'^\.[a-z0-9]+$').hasMatch(ext)) {
      return '.bin';
    }
    return ext;
  }

  void _scheduleManifestSave() {
    if (_disposed) return;
    _manifestTimer?.cancel();
    _manifestTimer = Timer(const Duration(milliseconds: 500), () {
      unawaited(_saveManifest());
    });
  }

  /// Persist the cache manifest to disk for cold-start recovery.
  Future<void> _saveManifest() async {
    try {
      final entries = _diskCache.entries.map((e) => e.value.toJson()).toList();
      await Directory(cacheDirectory).create(recursive: true);
      final manifestFile = File('$cacheDirectory/_manifest.json');
      await manifestFile.writeAsString(json.encode(entries));
    } catch (_) {
      // Best-effort persistence.
    }
  }

  /// Delete a file at [path] if it exists. Errors are silently ignored.
  Future<void> _deleteFile(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {
      // Best-effort deletion.
    }
  }

  /// Isolate entry point. Static so the closure handed to [Isolate.run]
  /// captures only the sendable [_DownloadParams].
  static Future<_DownloadResult> _downloadEntry(_DownloadParams params) =>
      _downloadInIsolate(params);

  /// Total resource size from a response (Content-Range or Content-Length).
  static int? _totalBytesOf(HttpClientResponse response) {
    if (response.statusCode == 206) {
      final header = response.headers.value('content-range');
      final match = header == null
          ? null
          : RegExp(r'/(\d+)\s*$').firstMatch(header);
      return match == null ? null : int.parse(match.group(1)!);
    }
    return response.contentLength >= 0 ? response.contentLength : null;
  }

  /// Top-level / static function that runs inside an isolate.
  ///
  /// Downloads up to [params.bytesToFetch] bytes from [params.url] and writes
  /// them to [params.destPath]. Validates HTTP status codes and enforces
  /// connection timeout.
  ///
  /// Supports resume: if [params.resumeFromByte] > 0, sends Range and
  /// If-Range headers to continue a previous partial download.
  static Future<_DownloadResult> _downloadInIsolate(
    _DownloadParams params,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = Duration(seconds: params.connectionTimeoutSeconds);
    IOSink? sink;
    try {
      final request = await client.getUrl(Uri.parse(params.url));
      for (final entry in params.headers.entries) {
        request.headers.set(entry.key, entry.value);
      }

      final isResume = params.resumeFromByte > 0 && params.etag != null;

      if (isResume) {
        // Resume: request from resumeFromByte to bytesToFetch.
        request.headers.set(
          'Range',
          'bytes=${params.resumeFromByte}-${params.bytesToFetch - 1}',
        );
        request.headers.set('If-Range', params.etag!);
      } else {
        // Fresh download: request first N bytes.
        request.headers.set('Range', 'bytes=0-${params.bytesToFetch - 1}');
      }

      final response = await request.close();

      // Extract ETag from response headers.
      final responseEtag = response.headers.value('etag');

      if (isResume) {
        if (response.statusCode == 206) {
          // Server supports resume — append to existing file.
          final file = File(params.destPath);
          final fileSink = file.openWrite(mode: FileMode.append);
          sink = fileSink;
          var totalBytes = params.resumeFromByte;

          await for (final raw in response) {
            final remaining = params.bytesToFetch - totalBytes;
            final chunk = raw.length > remaining
                ? raw.sublist(0, remaining)
                : raw;
            try {
              fileSink.add(chunk);
            } catch (e) {
              await fileSink.close().catchError((_) => fileSink);
              sink = null;
              return _DownloadResult(
                path: params.destPath,
                sizeBytes: params.resumeFromByte,
                error: 'Disk write error: $e',
                etag: responseEtag,
              );
            }
            totalBytes += chunk.length;
            if (totalBytes >= params.bytesToFetch) break;
          }

          await fileSink.flush();
          await fileSink.close();
          sink = null;

          return _DownloadResult(
            path: params.destPath,
            sizeBytes: totalBytes,
            etag: responseEtag,
            totalBytes: _totalBytesOf(response),
            contentType: response.headers.value('content-type'),
          );
        } else if (response.statusCode == 200) {
          // Server doesn't support resume or content changed — start fresh.
          // Delete existing partial file and write from scratch.
          try {
            final existing = File(params.destPath);
            if (await existing.exists()) await existing.delete();
          } catch (_) {}

          return await _downloadFresh(
            params: params,
            response: response,
            client: client,
            responseEtag: responseEtag,
          );
        } else {
          // 412 Precondition Failed or 416 Range Not Satisfiable:
          // content changed, delete file and signal error to retry fresh.
          await response.drain<void>();
          try {
            final existing = File(params.destPath);
            if (await existing.exists()) await existing.delete();
          } catch (_) {}
          return _DownloadResult(
            path: params.destPath,
            sizeBytes: 0,
            error: 'HTTP ${response.statusCode} — resume rejected',
            etag: responseEtag,
          );
        }
      }

      // Non-resume path: standard download.
      // Only accept 200 (OK) or 206 (Partial Content).
      if (response.statusCode != 200 && response.statusCode != 206) {
        await response.drain<void>();
        return _DownloadResult(
          path: params.destPath,
          sizeBytes: 0,
          error: 'HTTP ${response.statusCode}',
        );
      }

      return await _downloadFresh(
        params: params,
        response: response,
        client: client,
        responseEtag: responseEtag,
      );
    } catch (e) {
      // Clean up partial file on error — but keep it for resume if it exists.
      try {
        if (sink != null) {
          await sink.close().catchError((_) => sink);
        }
      } catch (_) {}

      // Check if we have any partial data worth keeping for resume.
      int partialSize = 0;
      try {
        final partialFile = File(params.destPath);
        if (await partialFile.exists()) {
          partialSize = await partialFile.length();
        }
      } catch (_) {}

      return _DownloadResult(
        path: params.destPath,
        sizeBytes: partialSize,
        error: '$e',
      );
    } finally {
      client.close();
    }
  }

  /// Writes response data to a fresh file (no append).
  ///
  /// Extracted to avoid code duplication between fresh downloads
  /// and resume-rejected-fallback-to-fresh scenarios.
  static Future<_DownloadResult> _downloadFresh({
    required _DownloadParams params,
    required HttpClientResponse response,
    required HttpClient client,
    required String? responseEtag,
  }) async {
    final file = File(params.destPath);
    final fileSink = file.openWrite();
    var totalBytes = 0;
    var truncated = false;

    await for (final raw in response) {
      final remaining = params.bytesToFetch - totalBytes;
      final chunk = raw.length > remaining ? raw.sublist(0, remaining) : raw;
      try {
        fileSink.add(chunk);
      } catch (e) {
        await fileSink.close().catchError((_) => fileSink);
        try {
          await file.delete();
        } catch (_) {}
        return _DownloadResult(
          path: params.destPath,
          sizeBytes: 0,
          error: 'Disk write error: $e',
          etag: responseEtag,
        );
      }
      totalBytes += chunk.length;
      if (totalBytes >= params.bytesToFetch) {
        truncated = chunk.length < raw.length;
        break;
      }
    }

    await fileSink.flush();
    await fileSink.close();

    // When the origin did not report a length but the body ended before the
    // byte budget, the whole resource is on disk.
    final reported = _totalBytesOf(response);
    final total =
        reported ??
        (!truncated && totalBytes < params.bytesToFetch ? totalBytes : null);

    return _DownloadResult(
      path: params.destPath,
      sizeBytes: totalBytes,
      etag: responseEtag,
      totalBytes: total,
      contentType: response.headers.value('content-type'),
    );
  }
}
