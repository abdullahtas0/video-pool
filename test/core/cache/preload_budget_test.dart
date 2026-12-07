import 'package:flutter_test/flutter_test.dart';
import 'package:video_pool/video_pool.dart';

void main() {
  const thresholds = BandwidthThresholds();

  test('bandwidth tiers follow the thresholds', () {
    expect(BandwidthTier.of(null, thresholds), BandwidthTier.unknown);
    expect(BandwidthTier.of(3 * 1024 * 1024, thresholds), BandwidthTier.fast);
    expect(BandwidthTier.of(600 * 1024, thresholds), BandwidthTier.medium);
    expect(BandwidthTier.of(50 * 1024, thresholds), BandwidthTier.slow);
  });

  test('seconds budget without bitrate uses the tier sizes', () {
    const b = PreloadBudget.seconds(3);
    expect(b.progressiveBytes(tier: BandwidthTier.fast), 1536 * 1024);
    expect(b.progressiveBytes(tier: BandwidthTier.medium), 512 * 1024);
    expect(b.progressiveBytes(tier: BandwidthTier.unknown), 512 * 1024);
    expect(b.progressiveBytes(tier: BandwidthTier.slow), 192 * 1024);
    expect(b.hlsSeconds, 3);
  });

  test('seconds budget with bitrate fetches bitrate x seconds', () {
    const b = PreloadBudget.seconds(4);
    expect(
      b.progressiveBytes(bitrateBitsPerSec: 2000000, tier: BandwidthTier.fast),
      1000000,
    );
    // A slow link stays within its tier.
    expect(
      b.progressiveBytes(bitrateBitsPerSec: 2000000, tier: BandwidthTier.slow),
      PreloadBudget.slowBytes,
    );
  });

  test('bytes budget is fixed and keeps default HLS seconds', () {
    const b = PreloadBudget.bytes(300000);
    expect(b.progressiveBytes(tier: BandwidthTier.slow), 300000);
    expect(b.hlsSeconds, PreloadBudget.defaultHlsSeconds);
    expect(b, const PreloadBudget.bytes(300000));
    expect(b, isNot(const PreloadBudget.seconds(3)));
  });

  test('config defaults to three seconds', () {
    expect(
      const VideoPoolConfig().preloadBudget,
      const PreloadBudget.seconds(3),
    );
  });
}
