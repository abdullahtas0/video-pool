/// Video orchestration for Flutter feeds.
///
/// Pools and reuses player instances, plays what is visible, preloads the
/// neighbours, caches while playing, and backs off under thermal or memory
/// pressure. Drop a [VideoPoolScope] above a [VideoFeedView] or
/// [VideoListView] to get started; use [VideoPoolController] to drive it
/// from app code.
///
/// The `video_player` backend lives in
/// `package:video_pool/video_pool_video_player.dart`.
library;

// Models
export 'src/core/models/playback_config.dart';
export 'src/core/models/thermal_status.dart';
export 'src/core/models/video_source.dart';

// Adapters
export 'src/core/adapter/media_kit_adapter.dart';
export 'src/core/adapter/player_adapter.dart';
export 'src/core/adapter/player_state.dart';

// Cache
export 'src/core/cache/file_preload_manager.dart';
export 'src/core/cache/hls_playlist.dart' show HlsVariant;
export 'src/core/cache/hls_rendition_selector.dart';
export 'src/core/cache/preload_budget.dart';

// Lifecycle
export 'src/core/lifecycle/lifecycle_policy.dart';
export 'src/core/lifecycle/lifecycle_state.dart';
export 'src/core/memory/memory_pressure_level.dart';

// Events and metrics
export 'src/core/events/metrics_snapshot.dart';
export 'src/core/events/pool_event.dart';

// Pool
export 'src/core/pool/bandwidth_thresholds.dart';
export 'src/core/pool/decoder_budget.dart';
export 'src/core/pool/pool_config.dart';
export 'src/core/pool/pool_entry.dart';
export 'src/core/pool/pool_statistics.dart';
export 'src/core/pool/video_pool.dart';
export 'src/core/pool/video_pool_controller.dart';

// Platform
export 'src/platform/default_platform.dart';
export 'src/platform/device_capabilities.dart';
export 'src/platform/device_status.dart';
export 'src/platform/noop_platform.dart';
export 'src/platform/platform_interface.dart';

// Audio
export 'src/core/audio/audio_focus_manager.dart';

// Widgets
export 'src/widgets/video_card.dart';
export 'src/widgets/video_error_widget.dart';
export 'src/widgets/video_feed_view.dart';
export 'src/widgets/video_list_view.dart';
export 'src/widgets/video_overlay.dart';
export 'src/widgets/video_pool_provider.dart';
export 'src/widgets/video_pool_scope.dart';
export 'src/widgets/video_thumbnail.dart';
export 'src/widgets/visibility_tracker.dart';
