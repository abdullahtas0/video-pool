import 'package:video_player/video_player.dart';

/// The web has no filesystem: the path is tried as a network URI, which
/// works for blob and same-origin URLs.
VideoPlayerController fileVideoPlayerController(String path) =>
    VideoPlayerController.networkUrl(Uri.parse(path));
