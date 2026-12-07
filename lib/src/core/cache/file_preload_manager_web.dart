import '../events/pool_event.dart';
import 'file_preload_types.dart';
import 'hls_playlist.dart';
import '../models/video_source.dart';

/// Web stub for [FilePreloadManager].
///
/// The browser has no writable filesystem for a video disk cache, so this
/// implementation is an inert no-op with the exact same public API as the
/// native [FilePreloadManager] in `file_preload_manager_io.dart`. Every query
/// reports "not cached", every prefetch resolves to `null`, and the pool
/// therefore opens network URLs directly. Keeping the API identical means
/// `VideoPool` and `VideoPoolScope` compile and run unchanged on web.
class FilePreloadManager {
  /// Creates a no-op [FilePreloadManager] (web).
  FilePreloadManager({
    required this.cacheDirectory,
    this.maxCacheSizeBytes = 500 * 1024 * 1024,
    int maxEntries = 100,
    this.connectionTimeoutSeconds = 15,
    this.maxConcurrentDownloads = 2,
  });

  /// The directory where cached video files would be stored (unused on web).
  final String cacheDirectory;

  /// Maximum total size of all cached files in bytes. Default: 500 MB.
  final int maxCacheSizeBytes;

  /// HTTP connection timeout in seconds.
  final int connectionTimeoutSeconds;

  /// Maximum number of parallel prefetch downloads (unused on web).
  final int maxConcurrentDownloads;

  /// Keys locked by a player. Tracked so lock/unlock/isLocked stay consistent.
  final Set<String> _lockedKeys = {};

  /// Diagnostic events. Never emits on web.
  Stream<PoolEvent> get events => const Stream<PoolEvent>.empty();

  /// Always `0` — no files are cached on web.
  int get currentCacheSizeBytes => 0;

  /// Always `false` on web.
  bool isCached(String cacheKey) => false;

  /// Always `null` on web.
  String? getCachedPath(String cacheKey) => null;

  /// Always `null` on web.
  String? getThumbnailPath(String cacheKey) => null;

  /// Always `null` on web.
  CachedFile? cachedEntry(String cacheKey) => null;

  /// Always `null` on web: there is no loopback proxy in the browser, so the
  /// pool plays the original network URL.
  Future<String?> playbackUrlFor(VideoSource source) async => null;

  /// Always `null` on web.
  int? get proxyPort => null;

  /// Always empty on web.
  Set<String> get pendingPrefetchKeys => const {};

  /// No-op on web.
  void cancelPrefetchesExcept(Set<String> keep) {}

  /// Lock a cache key. Harmless on web; kept for API parity.
  void lockKey(String cacheKey) => _lockedKeys.add(cacheKey);

  /// Unlock a cache key.
  void unlockKey(String cacheKey) => _lockedKeys.remove(cacheKey);

  /// Whether the given [cacheKey] is currently locked.
  bool isLocked(String cacheKey) => _lockedKeys.contains(cacheKey);

  /// No-op on web (no manifest to load).
  Future<void> loadManifest() async {}

  /// No-op on web (nothing to clean up).
  Future<void> cleanupIncomplete({
    Duration maxAge = const Duration(hours: 24),
  }) async {}

  /// Always resolves to `null` on web — the caller falls back to the network
  /// URL, which the browser streams directly.
  Future<String?> prefetch(
    VideoSource source, {
    int bytesToFetch = 2 * 1024 * 1024,
    double hlsSeconds = 3,
    HlsVariant Function(List<HlsVariant> variants)? hlsVariantSelector,
  }) async => null;

  /// No HLS rendition selection on web; always `null`.
  Future<VideoSource?> hlsRendition(
    VideoSource source,
    HlsVariant Function(List<HlsVariant> variants) choose,
  ) async => null;

  /// No-op on web.
  void cancelPrefetch(String cacheKey) {}

  /// No-op on web.
  Future<void> clearCache() async {}

  /// No-op on web.
  Future<void> dispose() async {
    _lockedKeys.clear();
  }
}
