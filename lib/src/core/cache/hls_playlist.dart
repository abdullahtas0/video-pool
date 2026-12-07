/// Minimal, dependency-free HLS playlist helpers used by the cache proxy,
/// the HLS prefetcher and the rendition selector.
///
/// Pure Dart (no `dart:io`), so it compiles on every platform.
library;

/// Whether [url] points at an HLS playlist (`.m3u8`, query ignored).
bool isHlsPlaylistUrl(String url) {
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
  return path.endsWith('.m3u8') || path.endsWith('.m3u');
}

/// Whether [url] points at a DASH manifest (`.mpd`, query ignored).
bool isDashManifestUrl(String url) {
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
  return path.endsWith('.mpd');
}

/// Whether a playlist may be cached on disk: master playlists and finished
/// (VOD) media playlists never change, live media playlists do.
bool isCacheablePlaylist(String text) =>
    text.contains('#EXT-X-STREAM-INF') || text.contains('#EXT-X-ENDLIST');

final RegExp _uriAttribute = RegExp(r'URI="([^"]*)"');

/// Rewrites every URI in an HLS playlist.
///
/// Each URI is first resolved against [playlistUrl] (so relative, root
/// relative and absolute references all work) and then passed to [mapUri].
/// Encryption key URIs (`#EXT-X-KEY`, `#EXT-X-SESSION-KEY`) are only made
/// absolute — keys are never routed through the disk cache.
String rewriteHlsPlaylist(
  String text, {
  required Uri playlistUrl,
  required Uri Function(Uri absolute) mapUri,
}) {
  final out = StringBuffer();
  final lines = text.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final raw = lines[i];
    final line = raw.trimRight();
    if (line.isEmpty) {
      out.write(raw);
    } else if (line.startsWith('#')) {
      final isKey =
          line.startsWith('#EXT-X-KEY') ||
          line.startsWith('#EXT-X-SESSION-KEY');
      out.write(
        line.replaceAllMapped(_uriAttribute, (m) {
          final absolute = playlistUrl.resolve(m.group(1)!);
          final mapped = isKey ? absolute : mapUri(absolute);
          return 'URI="$mapped"';
        }),
      );
    } else {
      out.write(mapUri(playlistUrl.resolve(line.trim())));
    }
    if (i < lines.length - 1) out.write('\n');
  }
  return out.toString();
}

/// One `#EXT-X-STREAM-INF` entry of a master playlist.
class HlsVariant {
  /// Creates a variant description.
  const HlsVariant({
    required this.uri,
    required this.bandwidth,
    this.width,
    this.height,
  });

  /// Absolute URI of the variant's media playlist.
  final Uri uri;

  /// Peak bandwidth in bits per second (`BANDWIDTH`).
  final int bandwidth;

  /// Horizontal resolution, if declared.
  final int? width;

  /// Vertical resolution, if declared.
  final int? height;

  @override
  String toString() => 'HlsVariant(${height ?? '?'}p, $bandwidth bps, $uri)';
}

/// One media segment of a media playlist.
class HlsSegment {
  /// Creates a segment description.
  const HlsSegment({required this.uri, required this.duration});

  /// Absolute URI of the segment.
  final Uri uri;

  /// Duration in seconds (`#EXTINF`).
  final double duration;
}

/// A parsed HLS playlist (master or media).
class HlsPlaylist {
  HlsPlaylist._({
    required this.variants,
    required this.segments,
    required this.initSegment,
  });

  /// Parses [text], resolving all URIs against [playlistUrl].
  factory HlsPlaylist.parse(String text, Uri playlistUrl) {
    final variants = <HlsVariant>[];
    final segments = <HlsSegment>[];
    Uri? initSegment;
    String? pendingStreamInf;
    double? pendingDuration;

    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-STREAM-INF:')) {
        pendingStreamInf = line.substring('#EXT-X-STREAM-INF:'.length);
      } else if (line.startsWith('#EXTINF:')) {
        final value = line.substring('#EXTINF:'.length).split(',').first;
        pendingDuration = double.tryParse(value.trim()) ?? 0;
      } else if (line.startsWith('#EXT-X-MAP:')) {
        final m = _uriAttribute.firstMatch(line);
        if (m != null) initSegment = playlistUrl.resolve(m.group(1)!);
      } else if (!line.startsWith('#')) {
        final uri = playlistUrl.resolve(line);
        if (pendingStreamInf != null) {
          final attrs = pendingStreamInf;
          final bw = RegExp(r'(?:^|,)BANDWIDTH=(\d+)').firstMatch(attrs);
          final res = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(attrs);
          variants.add(
            HlsVariant(
              uri: uri,
              bandwidth: bw == null ? 0 : int.parse(bw.group(1)!),
              width: res == null ? null : int.parse(res.group(1)!),
              height: res == null ? null : int.parse(res.group(2)!),
            ),
          );
          pendingStreamInf = null;
        } else {
          segments.add(HlsSegment(uri: uri, duration: pendingDuration ?? 0));
          pendingDuration = null;
        }
      }
    }
    return HlsPlaylist._(
      variants: variants,
      segments: segments,
      initSegment: initSegment,
    );
  }

  /// Variants of a master playlist (empty for a media playlist).
  final List<HlsVariant> variants;

  /// Segments of a media playlist (empty for a master playlist).
  final List<HlsSegment> segments;

  /// `#EXT-X-MAP` init segment (fMP4), if any.
  final Uri? initSegment;

  /// Whether this is a master (multivariant) playlist.
  bool get isMaster => variants.isNotEmpty;

  /// The leading segments that cover at least [seconds] of playback.
  /// Always returns at least one segment when the playlist has any.
  List<HlsSegment> segmentsCovering(double seconds) {
    final result = <HlsSegment>[];
    var covered = 0.0;
    for (final s in segments) {
      result.add(s);
      covered += s.duration;
      if (covered >= seconds) break;
    }
    return result;
  }
}
