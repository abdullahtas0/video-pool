/// Builds a `VideoPlayerController` for a local file path.
///
/// Uses `dart:io` where it exists. On the web, which has no filesystem, the
/// path is tried as a network URI instead, so this library never imports
/// `dart:io` there and stays compatible with WebAssembly builds.
library;

export 'video_player_file_web.dart'
    if (dart.library.io) 'video_player_file_io.dart';
