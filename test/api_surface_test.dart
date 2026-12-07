import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:video_pool/video_pool.dart';
import 'package:video_pool/video_pool_video_player.dart';

/// Guards the public API. A change here is a deliberate API change: update
/// the expected list, CHANGELOG and MIGRATION.md together.
void main() {
  List<String> exportsOf(String library) {
    final source = File(library).readAsLinesSync();
    return [
      for (final line in source)
        if (line.startsWith('export ')) line.trim(),
    ]..sort();
  }

  test('video_pool.dart exports exactly the public API', () {
    expect(exportsOf('lib/video_pool.dart'), [
      "export 'src/core/adapter/media_kit_adapter.dart';",
      "export 'src/core/adapter/player_adapter.dart';",
      "export 'src/core/adapter/player_state.dart';",
      "export 'src/core/audio/audio_focus_manager.dart';",
      "export 'src/core/cache/file_preload_manager.dart';",
      "export 'src/core/cache/hls_playlist.dart' show HlsVariant;",
      "export 'src/core/cache/hls_rendition_selector.dart';",
      "export 'src/core/cache/preload_budget.dart';",
      "export 'src/core/events/metrics_snapshot.dart';",
      "export 'src/core/events/pool_event.dart';",
      "export 'src/core/lifecycle/lifecycle_policy.dart';",
      "export 'src/core/lifecycle/lifecycle_state.dart';",
      "export 'src/core/memory/memory_pressure_level.dart';",
      "export 'src/core/models/playback_config.dart';",
      "export 'src/core/models/thermal_status.dart';",
      "export 'src/core/models/video_source.dart';",
      "export 'src/core/pool/bandwidth_thresholds.dart';",
      "export 'src/core/pool/decoder_budget.dart';",
      "export 'src/core/pool/pool_config.dart';",
      "export 'src/core/pool/pool_entry.dart';",
      "export 'src/core/pool/pool_statistics.dart';",
      "export 'src/core/pool/video_pool.dart';",
      "export 'src/core/pool/video_pool_controller.dart';",
      "export 'src/platform/default_platform.dart';",
      "export 'src/platform/device_capabilities.dart';",
      "export 'src/platform/device_status.dart';",
      "export 'src/platform/noop_platform.dart';",
      "export 'src/platform/platform_interface.dart';",
      "export 'src/widgets/video_card.dart';",
      "export 'src/widgets/video_error_widget.dart';",
      "export 'src/widgets/video_feed_view.dart';",
      "export 'src/widgets/video_list_view.dart';",
      "export 'src/widgets/video_overlay.dart';",
      "export 'src/widgets/video_pool_provider.dart';",
      "export 'src/widgets/video_pool_scope.dart';",
      "export 'src/widgets/video_thumbnail.dart';",
      "export 'src/widgets/visibility_tracker.dart';",
    ]);
  });

  test('video_pool_video_player.dart exports only the adapter', () {
    expect(exportsOf('lib/video_pool_video_player.dart'), [
      "export 'src/core/adapter/video_player_adapter.dart';",
    ]);
  });

  test('internal classes are not exported', () {
    final exports = exportsOf('lib/video_pool.dart').join('\n');
    for (final internal in [
      'lru_cache',
      'memory_manager',
      'lifecycle_orchestrator',
      'device_monitor',
      'dart_plugin_registrants',
      'predictive_scroll_engine',
      'bandwidth_estimator',
      'video_pool_logger',
      'video_player_adapter',
    ]) {
      expect(exports, isNot(contains(internal)), reason: internal);
    }
  });

  test('key public types resolve from the public libraries', () {
    // Compile-time check: these must stay reachable without src/ imports.
    const types = <Type>[
      VideoPool,
      VideoPoolController,
      VideoPoolScope,
      VideoFeedView,
      VideoListView,
      VideoCard,
      VideoPoolConfig,
      VideoSource,
      PlaybackConfig,
      PlayerAdapter,
      MediaKitAdapter,
      VideoPlayerAdapter,
      LifecyclePolicy,
      MetricsSnapshot,
      PoolEvent,
      FilePreloadManager,
      VideoPoolPlatform,
      IosAudioCategory,
    ];
    expect(types, hasLength(18));
  });
}
