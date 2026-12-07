import 'package:material_ui/material_ui.dart';

import '../core/lifecycle/lifecycle_state.dart';

/// Overlay shown on top of the video surface for play/pause controls
/// and loading indicators.
///
/// Displays different UI based on the current [lifecycleState]:
/// - [LifecycleState.playing] — tap area with optional pause icon
/// - [LifecycleState.paused] — play icon overlay
/// - [LifecycleState.buffering] — loading spinner
/// - [LifecycleState.preparing] — loading spinner
class VideoOverlay extends StatelessWidget {
  /// Creates a [VideoOverlay].
  const VideoOverlay({
    super.key,
    required this.lifecycleState,
    this.onTap,
    this.showControls = true,
    this.playLabel = 'Play video',
    this.pauseLabel = 'Pause video',
    this.loadingLabel = 'Loading video',
  });

  /// The current lifecycle state of the video.
  final LifecycleState lifecycleState;

  /// Called when the overlay is tapped (typically to toggle play/pause).
  final VoidCallback? onTap;

  /// Whether to show play/pause control icons.
  final bool showControls;

  /// Screen reader label while paused (tapping plays).
  final String playLabel;

  /// Screen reader label while playing (tapping pauses).
  final String pauseLabel;

  /// Screen reader label while preparing or buffering.
  final String loadingLabel;

  String? get _semanticLabel => switch (lifecycleState) {
    LifecycleState.buffering || LifecycleState.preparing => loadingLabel,
    LifecycleState.paused || LifecycleState.ready => playLabel,
    LifecycleState.playing => pauseLabel,
    _ => null,
  };

  @override
  Widget build(BuildContext context) {
    final label = _semanticLabel;
    final loading =
        lifecycleState == LifecycleState.buffering ||
        lifecycleState == LifecycleState.preparing;
    return Semantics(
      container: true,
      label: label,
      button: onTap != null && !loading && label != null,
      liveRegion: loading,
      onTap: onTap,
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: _buildOverlayContent(),
      ),
    );
  }

  Widget _buildOverlayContent() {
    switch (lifecycleState) {
      case LifecycleState.buffering:
      case LifecycleState.preparing:
        return const Center(
          child: CircularProgressIndicator(
            color: Colors.white,
            strokeWidth: 3.0,
          ),
        );

      case LifecycleState.paused:
        if (!showControls) return const SizedBox.expand();
        return Center(
          child: Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              color: Colors.black45,
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.play_arrow, color: Colors.white, size: 40),
          ),
        );

      case LifecycleState.playing:
        // Transparent tap area — no visible controls while playing.
        return const SizedBox.expand();

      default:
        return const SizedBox.expand();
    }
  }
}
