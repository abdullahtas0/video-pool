import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:mocktail/mocktail.dart';
import 'package:video_pool/src/core/adapter/network_tuning_io.dart';

class _MockPlayer extends Mock implements Player {}

class _MockNativePlayer extends Mock implements NativePlayer {}

void main() {
  test('non-native players are left alone', () async {
    final player = _MockPlayer();
    when(() => player.platform).thenReturn(null);
    await applyNetworkTuning(player);
    await applyHlsStartTuning(player, isHls: true);
    verify(() => player.platform).called(2);
  });

  group('native player', () {
    late _MockPlayer player;
    late _MockNativePlayer native;
    late Map<String, String> props;

    setUp(() {
      player = _MockPlayer();
      native = _MockNativePlayer();
      props = {};
      when(() => player.platform).thenReturn(native);
      when(() => native.setProperty(any(), any())).thenAnswer((inv) async {
        props[inv.positionalArguments[0] as String] =
            inv.positionalArguments[1] as String;
      });
    });

    test('network tuning sets the cache and timeout properties', () async {
      await applyNetworkTuning(player);
      expect(props, {
        'cache': 'yes',
        'cache-secs': '10',
        'demuxer-readahead-secs': '5',
        'network-timeout': '10',
      });
      expect(props.containsKey('hls-bitrate'), isFalse);
    });

    test('HLS start tuning starts low only for HLS', () async {
      await applyHlsStartTuning(player, isHls: true);
      expect(props['hls-bitrate'], 'min');
      await applyHlsStartTuning(player, isHls: false);
      expect(props['hls-bitrate'], 'max');
    });

    test('unsupported properties are ignored', () async {
      when(() => native.setProperty(any(), any()))
          .thenThrow(Exception('unknown property'));
      await applyNetworkTuning(player);
      await applyHlsStartTuning(player, isHls: true);
    });
  });
}
