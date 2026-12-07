import 'package:flutter_test/flutter_test.dart';
import 'package:video_pool/video_pool.dart';

void main() {
  group('DeviceStatus', () {
    const status = DeviceStatus(
      thermalLevel: ThermalLevel.serious,
      availableMemoryBytes: 1024,
      memoryPressureLevel: MemoryPressureLevel.critical,
      batteryLevel: 0.4,
      isLowPowerMode: true,
    );

    test('round-trips through a channel map', () {
      expect(DeviceStatus.fromMap(status.toMap()), status);
      expect(DeviceStatus.fromMap(status.toMap()).hashCode, status.hashCode);
    });

    test('fills defaults for missing keys', () {
      final s = DeviceStatus.fromMap(const {});
      expect(s.thermalLevel, ThermalLevel.nominal);
      expect(s.memoryPressureLevel, MemoryPressureLevel.normal);
      expect(s.availableMemoryBytes, 0);
      expect(s.batteryLevel, 1.0);
      expect(s.isLowPowerMode, isFalse);
    });

    test('accepts an integer battery level', () {
      expect(DeviceStatus.fromMap(const {'batteryLevel': 1}).batteryLevel, 1.0);
    });

    test('copyWith replaces only the given fields', () {
      final c = status.copyWith(batteryLevel: 0.9);
      expect(c.batteryLevel, 0.9);
      expect(c.thermalLevel, status.thermalLevel);
      expect(c, isNot(status));
      expect(status.copyWith(), status);
      expect(status.toString(), contains('serious'));
    });
  });

  group('DeviceCapabilities', () {
    const caps = DeviceCapabilities(
      maxHardwareDecoders: 4,
      supportedCodecs: ['video/avc', 'video/hevc'],
      totalMemoryBytes: 8 << 30,
      maxSupportedResolution: '4k',
    );

    test('round-trips through a channel map', () {
      expect(DeviceCapabilities.fromMap(caps.toMap()), caps);
      expect(DeviceCapabilities.fromMap(caps.toMap()).hashCode, caps.hashCode);
    });

    test('fills defaults for missing keys', () {
      final c = DeviceCapabilities.fromMap(const {});
      expect(c.maxHardwareDecoders, 0);
      expect(c.supportedCodecs, isEmpty);
      expect(c.totalMemoryBytes, 0);
      expect(c.maxSupportedResolution, isNull);
    });

    test('copyWith and equality', () {
      final c = caps.copyWith(maxHardwareDecoders: 2);
      expect(c.maxHardwareDecoders, 2);
      expect(c.supportedCodecs, caps.supportedCodecs);
      expect(c, isNot(caps));
      expect(caps.copyWith(), caps);
      expect(caps.toString(), isNotEmpty);
    });
  });

  group('BandwidthThresholds', () {
    test('defaults and value equality', () {
      const a = BandwidthThresholds();
      expect(a.highBandwidth, 2 * 1024 * 1024);
      expect(a.mediumBandwidth, 500 * 1024);
      expect(a.lowBandwidth, 100 * 1024);
      expect(a.hysteresisPercent, 10);
      expect(a, const BandwidthThresholds());
      expect(a.hashCode, const BandwidthThresholds().hashCode);
      expect(a, isNot(const BandwidthThresholds(highBandwidth: 1)));
    });
  });
}
