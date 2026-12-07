/// `video_player` backend for `video_pool`.
///
/// Import this library next to `package:video_pool/video_pool.dart` to use
/// [VideoPlayerAdapter] instead of the default media_kit adapter:
///
/// ```dart
/// import 'package:video_pool/video_pool.dart';
/// import 'package:video_pool/video_pool_video_player.dart';
///
/// VideoPoolScope(
///   adapterFactory: (_) => VideoPlayerAdapter(),
///   // ...
/// );
/// ```
library;

export 'src/core/adapter/video_player_adapter.dart';
