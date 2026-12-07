# Migrating from 0.6 to 1.0

Most apps that use `VideoPoolScope` with `VideoFeedView` or `VideoListView` only
need the first two steps.

## 1. Toolchain

1.0 needs **Flutter 3.47 / Dart 3.13** or newer, and these dependency floors:
`media_kit ^1.2.6`, `media_kit_video ^2.0.1`, `video_player ^2.14.0`.

## 2. `VideoPlayerAdapter` has its own import

```dart
// 0.6
import 'package:video_pool/video_pool.dart';

// 1.0
import 'package:video_pool/video_pool.dart';
import 'package:video_pool/video_pool_video_player.dart'; // VideoPlayerAdapter
```

The split keeps `dart:io` out of the main library, so web builds work with
`--wasm`. `MediaKitAdapter` is still exported from `video_pool.dart`.

## 3. Removed exports

These were internals and are no longer exported from `video_pool.dart`:

| Removed | Use instead |
|---------|-------------|
| `DeviceMonitor` | `defaultVideoPoolPlatform()` (returns the native monitor on Android/iOS, a no-op elsewhere) |
| `LruCache`, `MemoryManager`, `LifecycleOrchestrator` | Nothing; configure through `VideoPoolConfig` and `LifecyclePolicy` |
| `PredictiveScrollEngine`, `BandwidthEstimator` | Read `VideoPool.metrics` / `VideoPoolController.metrics` |
| `ThumbnailExtractor` | `VideoThumbnail` widget |
| `VideoPoolLogger` | `VideoPoolConfig.logLevel` |
| `VideoPoolDesktopPlugin` | Nothing; Flutter registers it for you |

If you really need one of them, import it from `package:video_pool/src/...`, but
those paths are not part of the API and may change in any release.

## 4. Pausing everything

0.6 apps paused all players by reporting a negative primary index:

```dart
// 0.6 (no longer works: negative indices are ignored)
pool.onVisibilityChanged(primaryIndex: -1, visibilityRatios: const {});

// 1.0
await pool.pauseAll();
// ...later
await pool.resumePrimary();
```

or, with a controller:

```dart
final controller = VideoPoolController();
VideoPoolScope(controller: controller, /* ... */);

await controller.pauseAll();
await controller.resume();
```

`VideoPoolScope` already pauses on app backgrounding and audio-focus loss. The
source resolver is now only called with indices from `0` to `itemCount - 1`, so
`(index) => videos[index]` is safe.

## 5. `PlaybackConfig` now takes effect

In 0.6, `VideoPoolConfig.defaultPlaybackConfig` and `VideoCard.playbackConfig`
were ignored: every video looped at full volume. In 1.0:

- `loop` and `speed` are applied after every source swap.
- `volume` is applied when a video starts; `VideoPool.setMuted(true)` mutes all
  players without losing the configured volume.
- `VideoCard(playbackConfig: ...)` overrides the pool default for that item.

If you set `PlaybackConfig(volume: 0)` or `loop: false` somewhere and relied on
it being ignored, remove it.

`preloadTimeout`, `visibilityPauseThreshold` and `memoryBudgetBytes` also take
effect now: a prepare that takes longer than `preloadTimeout` (10 s by default)
shows the error widget with a retry button.

## 6. Cache strategy

With a `FilePreloadManager`, network videos now play through a local proxy on
`127.0.0.1`: cached bytes come from disk, the rest streams from the origin and is
written to the cache while it plays. HLS playlists are rewritten to go through
the proxy too. DASH (`.mpd`) and non-network sources play from their original
URL. On the web there is no disk cache and URLs are used as they are.

What changes for you:

- `getCachedPath(key)` returns a path only when the **whole** file is on disk.
  A prefetched prefix is no longer reported as a playable file; play it through
  `playbackUrlFor(source)` instead.
- Headers from `VideoSource.headers` are sent to the origin by the proxy; they
  never appear in the proxy URL.
- How much is prefetched is set by `VideoPoolConfig.preloadBudget`
  (`PreloadBudget.seconds(3)` by default). `prefetch(..., bytesToFetch: ...)`
  still works for manual calls.
- On a network with a bandwidth estimate, HLS items open at the rendition picked
  by `VideoPoolConfig.abrPolicy`. Set `abrPolicy: null` to always hand the master
  playlist to the player.

## 7. Custom platform implementations

`VideoPoolPlatform` has a new method, `setIosAudioCategory`. Classes that
`extends VideoPoolPlatform` or `NoOpVideoPoolPlatform` inherit a no-op; classes
that `implements VideoPoolPlatform` must add it:

```dart
@override
void setIosAudioCategory(IosAudioCategory category) {}
```

## 8. Exhaustive switches over `PoolEvent`

`PoolEvent` has a new sealed subtype, `QoeEvent` (`PlaybackStartEvent`,
`RebufferEvent`, `WatchTimeEvent`). Add a case:

```dart
switch (event) {
  // ...existing cases
  QoeEvent() => 'qoe',
}
```
