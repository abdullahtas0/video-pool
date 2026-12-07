import 'package:flutter/foundation.dart';

import 'hls_playlist.dart';

/// Picks the HLS rendition a pooled player opens, from measured bandwidth.
///
/// The pool uses it for items it opens once it has a bandwidth estimate:
/// instead of the master playlist the player gets the chosen variant's
/// media playlist, so the next video starts at a quality the connection can
/// carry instead of starting low and climbing. The choice is fixed for that
/// item; the player does not switch renditions while it plays.
///
/// Rule: the highest variant whose `BANDWIDTH` is at most [safetyFactor] ×
/// the measured bandwidth (and at most [maxHeight] pixels tall, if set);
/// the lowest variant when none fits.
@immutable
class HlsRenditionSelector {
  /// Creates a selector.
  const HlsRenditionSelector({this.safetyFactor = 0.8, this.maxHeight})
    : assert(
        safetyFactor > 0 && safetyFactor <= 1,
        'safetyFactor must be in (0, 1]',
      );

  /// Share of the measured bandwidth a rendition may use.
  final double safetyFactor;

  /// Tallest rendition to pick, e.g. 720 on small screens. Null means any.
  final int? maxHeight;

  /// Chooses from [variants] for [bandwidthBitsPerSec].
  ///
  /// Without a measurement the lowest variant is returned.
  HlsVariant select(List<HlsVariant> variants, {int? bandwidthBitsPerSec}) {
    if (variants.isEmpty) {
      throw ArgumentError.value(variants, 'variants', 'must not be empty');
    }
    final sorted = List.of(variants)
      ..sort((a, b) => a.bandwidth.compareTo(b.bandwidth));
    if (bandwidthBitsPerSec == null || bandwidthBitsPerSec <= 0) {
      return sorted.first;
    }
    final limit = bandwidthBitsPerSec * safetyFactor;
    HlsVariant? best;
    for (final v in sorted) {
      final fitsHeight =
          maxHeight == null || v.height == null || v.height! <= maxHeight!;
      if (v.bandwidth <= limit && fitsHeight) best = v;
    }
    return best ?? sorted.first;
  }

  @override
  bool operator ==(Object other) =>
      other is HlsRenditionSelector &&
      other.safetyFactor == safetyFactor &&
      other.maxHeight == maxHeight;

  @override
  int get hashCode => Object.hash(safetyFactor, maxHeight);
}
