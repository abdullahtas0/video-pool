import 'package:flutter/foundation.dart';

import '../pool/bandwidth_thresholds.dart';

/// Coarse network speed, derived from measured bandwidth.
enum BandwidthTier {
  /// At or above [BandwidthThresholds.highBandwidth].
  fast,

  /// At or above [BandwidthThresholds.mediumBandwidth].
  medium,

  /// Below [BandwidthThresholds.mediumBandwidth].
  slow,

  /// No measurement yet.
  unknown;

  /// Tier for [bytesPerSec] under [thresholds].
  static BandwidthTier of(int? bytesPerSec, BandwidthThresholds thresholds) {
    if (bytesPerSec == null) return BandwidthTier.unknown;
    if (bytesPerSec >= thresholds.highBandwidth) return BandwidthTier.fast;
    if (bytesPerSec >= thresholds.mediumBandwidth) return BandwidthTier.medium;
    return BandwidthTier.slow;
  }
}

/// How much of an upcoming video to fetch to disk ahead of time.
///
/// [PreloadBudget.seconds] (the default, 3 s) aims for a fixed amount of
/// playback: for HLS that is the segments covering those seconds, for a
/// progressive file `bitrate × seconds` when the source declares its
/// bitrate, otherwise a size picked from the measured bandwidth
/// ([fastBytes], [mediumBytes] or [slowBytes]). [PreloadBudget.bytes]
/// fetches a fixed byte prefix of progressive files.
@immutable
class PreloadBudget {
  /// Fetch enough to play [seconds] seconds.
  const PreloadBudget.seconds(double this.seconds)
    : bytes = null,
      assert(seconds > 0, 'seconds must be positive');

  /// Fetch a fixed [bytes] prefix of progressive files. HLS streams still
  /// fetch [defaultHlsSeconds] seconds of segments.
  const PreloadBudget.bytes(int this.bytes)
    : seconds = null,
      assert(bytes > 0, 'bytes must be positive');

  /// Seconds of playback to fetch, for a time-based budget.
  final double? seconds;

  /// Byte prefix to fetch, for a size-based budget.
  final int? bytes;

  /// Prefix size on a fast connection when the bitrate is unknown.
  static const int fastBytes = 1536 * 1024;

  /// Prefix size on a medium (or not yet measured) connection.
  static const int mediumBytes = 512 * 1024;

  /// Prefix size on a slow connection.
  static const int slowBytes = 192 * 1024;

  /// HLS seconds used by a byte-based budget.
  static const double defaultHlsSeconds = 3;

  /// Seconds of HLS segments to fetch.
  double get hlsSeconds => seconds ?? defaultHlsSeconds;

  /// Bytes to fetch of a progressive file.
  int progressiveBytes({int? bitrateBitsPerSec, required BandwidthTier tier}) {
    final fixed = bytes;
    if (fixed != null) return fixed;
    final secs = seconds!;
    if (bitrateBitsPerSec != null && bitrateBitsPerSec > 0) {
      final target = (bitrateBitsPerSec / 8 * secs).round();
      // A slow link cannot afford more than its tier allows.
      return tier == BandwidthTier.slow && target > slowBytes
          ? slowBytes
          : target;
    }
    return switch (tier) {
      BandwidthTier.fast => fastBytes,
      BandwidthTier.medium || BandwidthTier.unknown => mediumBytes,
      BandwidthTier.slow => slowBytes,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is PreloadBudget &&
      other.seconds == seconds &&
      other.bytes == bytes;

  @override
  int get hashCode => Object.hash(seconds, bytes);

  @override
  String toString() => seconds != null
      ? 'PreloadBudget.seconds($seconds)'
      : 'PreloadBudget.bytes($bytes)';
}
