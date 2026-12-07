import 'dart:io' show File;

import 'package:video_player/video_player.dart';

/// Controller for the local file at [path].
VideoPlayerController fileVideoPlayerController(String path) =>
    VideoPlayerController.file(File(path));
