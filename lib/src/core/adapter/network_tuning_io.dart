import 'package:media_kit/media_kit.dart';

/// Applies libmpv network tuning to [player] (native platforms).
///
/// Decodes the first frame before filling a large read-ahead buffer and
/// fails fast on stalled requests instead of hanging the feed.
///
/// Best-effort: if the player's platform is not a [NativePlayer] (or a
/// property is unknown on this libmpv build), the call is silently ignored.
Future<void> applyNetworkTuning(Player player) async {
  final platform = player.platform;
  if (platform is! NativePlayer) return;
  try {
    await platform.setProperty('cache', 'yes');
    await platform.setProperty('cache-secs', '10');
    await platform.setProperty('demuxer-readahead-secs', '5');
    await platform.setProperty('network-timeout', '10');
  } catch (_) {
    // Property unsupported on this platform/build — ignore.
  }
}

/// Sets libmpv's initial HLS rendition for the next source.
///
/// For an HLS master playlist ([isHls]) playback starts at the lowest
/// variant so the first segment arrives quickly; libmpv does not switch
/// renditions afterwards. For anything else the property is put back to
/// libmpv's default (`max`), so the setting never leaks to other sources.
Future<void> applyHlsStartTuning(Player player, {required bool isHls}) async {
  final platform = player.platform;
  if (platform is! NativePlayer) return;
  try {
    await platform.setProperty('hls-bitrate', isHls ? 'min' : 'max');
  } catch (_) {
    // Property unsupported on this platform/build — ignore.
  }
}
