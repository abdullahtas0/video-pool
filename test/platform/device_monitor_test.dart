import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_pool/src/platform/device_monitor.dart';
import 'package:video_pool/video_pool.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.video_pool/device_monitor');
  late List<MethodCall> calls;

  setUp(() {
    DeviceMonitor.resetForTesting();
    calls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.method == 'requestAudioFocus' ? true : null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    DeviceMonitor.resetForTesting();
  });

  List<String> methods() => calls.map((c) => c.method).toList();

  test('native monitoring starts once and stops after the last user', () async {
    final a = DeviceMonitor();
    final b = DeviceMonitor();

    await a.startMonitoring();
    await a.startMonitoring(); // repeat call from the same owner is a no-op
    await b.startMonitoring();
    expect(methods(), ['startMonitoring']);
    expect(DeviceMonitor.activeMonitorCount, 2);

    await a.stopMonitoring();
    expect(methods(), ['startMonitoring'], reason: 'b still monitors');

    await b.stopMonitoring();
    await b.stopMonitoring();
    expect(methods(), ['startMonitoring', 'stopMonitoring']);
  });

  test('audio focus changes reach every monitoring instance', () async {
    final a = DeviceMonitor();
    final b = DeviceMonitor();
    await a.startMonitoring();
    await b.startMonitoring();
    final seenA = <bool>[];
    final seenB = <bool>[];
    a.audioFocusStream.listen(seenA.add);
    b.audioFocusStream.listen(seenB.add);

    Future<void> nativeSays(String status) async {
      final data = const StandardMethodCodec().encodeMethodCall(
        MethodCall('onAudioFocusChange', {'status': status}),
      );
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(channel.name, data, (_) {});
    }

    await nativeSays('lost');
    await nativeSays('gained');
    expect(seenA, [false, true]);
    expect(seenB, [false, true]);

    // Stopping closes the instance's focus stream.
    var done = false;
    a.audioFocusStream.listen(null, onDone: () => done = true);
    await a.stopMonitoring();
    await Future<void>.delayed(Duration.zero);
    expect(done, isTrue);
    await b.stopMonitoring();
  });

  test('requestAudioFocus sends the configured iOS category', () async {
    final m = DeviceMonitor();
    expect(await m.requestAudioFocus(), isTrue);
    m.setIosAudioCategory(IosAudioCategory.ambient);
    await m.requestAudioFocus();
    final args = calls
        .where((c) => c.method == 'requestAudioFocus')
        .map((c) => (c.arguments as Map)['category'])
        .toList();
    expect(args, ['playback', 'ambient']);
  });
}
