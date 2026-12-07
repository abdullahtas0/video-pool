# video_pool

Enterprise video orchestration for Flutter. Build TikTok, Reels, and Instagram-style video feeds with intelligent controller pooling, zero-jank scrolling, and automatic device protection.

[![pub package](https://img.shields.io/pub/v/video_pool.svg)](https://pub.dev/packages/video_pool)
[![pub points](https://img.shields.io/pub/points/video_pool)](https://pub.dev/packages/video_pool/score)
[![likes](https://img.shields.io/pub/likes/video_pool)](https://pub.dev/packages/video_pool/score)
[![CI](https://github.com/abdullahtas0/video-pool/actions/workflows/ci.yml/badge.svg)](https://github.com/abdullahtas0/video-pool/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**▶ [Try the live web demo](https://abdullahtas0.github.io/video-pool/)** — a real feed running in your browser.

<p align="center">
  <img src="https://raw.githubusercontent.com/abdullahtas0/video-pool/master/assets/demo.gif" alt="video_pool demo" width="280"/>
</p>

https://github.com/user-attachments/assets/3e04723e-20c4-43b1-b613-1926b4c1053c


## The Problem

Flutter developers building video feed apps face severe performance issues:

- **Freezing & jank** — creating/destroying `VideoPlayerController` on every scroll causes GC pressure and decoder teardown
- **Overheating** — uncontrolled concurrent video decoders push GPU/CPU to thermal limits
- **Memory leaks & OOM crashes** — each video texture consumes ~15-20MB GPU memory with no orchestration
- **Audio bleeding** — videos continue playing in background or when navigating away

The root cause: **no orchestration layer** manages the lifecycle of video controllers across a scrollable feed.

## The Solution

`video_pool` creates a fixed pool of player instances and **reuses them** as the user scrolls — swapping video sources without destroying the decoder pipeline. Combined with visibility tracking, thermal monitoring, and disk caching, it delivers smooth 60fps feeds on any device.

```dart
// That's it. A full TikTok-style feed in 4 lines of widget code.
VideoPoolScope(
  config: const VideoPoolConfig(maxConcurrent: 3, preloadCount: 1),
  adapterFactory: (_) => MediaKitAdapter(),
  // Only ever called with 0..videos.length - 1 — never a negative or
  // past-the-end index — so plain list indexing is safe.
  sourceResolver: (index) => videos[index],
  child: VideoFeedView(sources: videos),
)
```

## Features

| Feature | What it does |
|---------|-------------|
| **Controller Pooling** | Fixed pool of N players reused via `swapSource()`. Zero allocation during scroll. |
| **Visibility Lifecycle** | Intersection ratio tracking drives play/pause/preload. Most visible plays, adjacent preloads, distant releases. |
| **Thermal Throttling** | Native iOS/Android monitoring auto-reduces concurrency and preloading when the device heats up (see [Thermal & Memory Behavior](#thermal--memory-behavior)). |
| **Memory Pressure** | Shrinks the pool and memory budget under pressure (`onTrimMemory(RUNNING_*)` on Android, memory warnings and the memory-pressure source on iOS). Android `onLowMemory()` triggers an emergency flush to 1 player. Backgrounding (`TRIM_MEMORY_UI_HIDDEN`) is not treated as pressure. |
| **Play-while-caching** | A 500 MB LRU disk cache plus a local loopback proxy: the player streams through the proxy while the bytes are written to disk, so a partially cached video plays to the end and replays come from disk. HLS playlists are rewritten so segments go through the cache too. |
| **Preload budget** | Upcoming videos are prefetched in the swipe direction. `PreloadBudget.seconds(3)` (default) converts seconds to bytes from the source bitrate, or from the measured bandwidth tier when the bitrate is unknown. |
| **QoE metrics** | Time-to-first-frame and swipe-to-play p50/p95, rebuffer count/duration, rebuffer ratio and watch time in `MetricsSnapshot`, plus `PlaybackStartEvent` / `RebufferEvent` / `WatchTimeEvent` on the event stream. |
| **Audio Focus** | System audio session management. Auto-pause on background, phone call, Spotify, other media app. Responds to iOS interruptions and Android focus changes. |
| **HLS rendition choice** | With a disk cache, once bandwidth has been measured the pool opens the next HLS item at the highest variant that fits 80% of it (`VideoPoolConfig.abrPolicy`, an `HlsRenditionSelector`). Before the first measurement `MediaKitAdapter` starts master playlists at the lowest variant (`fastStartHls`, default on) so the first segment arrives quickly. libmpv keeps the chosen rendition for that item; it does not switch up or down mid-video. |
| **Ready-to-use Widgets** | `VideoFeedView` (TikTok), `VideoListView` (Instagram), `VideoCard` — all wiring handled. |
| **Custom Policies** | Pluggable `LifecyclePolicy` for battery-saver, data-saver, or custom behaviors. |
| **Imperative control** | `VideoPoolController`: `jumpTo`, `pauseAll`, `resume`, `setMuted`, the event stream and metrics from outside the widget tree. |
| **Debug Logging** | Configurable `LogLevel` shows pool state, swaps, thermal events in dev console. |

## Quick Start

### 1. Add dependency

```yaml
dependencies:
  video_pool: ^1.0.0
  media_kit: ^1.2.6
  media_kit_video: ^2.0.1
  media_kit_libs_video: ^1.0.7
```

### 2. Initialize

```dart
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:video_pool/video_pool.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const MyApp());
}
```

### 3. Build your feed

**TikTok / Reels (full-screen vertical feed):**

```dart
final videos = [
  const VideoSource(url: 'https://example.com/video1.mp4'),
  const VideoSource(url: 'https://example.com/video2.mp4'),
  const VideoSource(url: 'https://example.com/video3.mp4'),
];

@override
Widget build(BuildContext context) {
  return VideoPoolScope(
    config: const VideoPoolConfig(
      maxConcurrent: 3,
      preloadCount: 1,
    ),
    adapterFactory: (_) => MediaKitAdapter(),
    // Called only with indices 0..videos.length - 1.
    sourceResolver: (index) => videos[index],
    child: VideoFeedView(sources: videos),
  );
}
```

**Instagram (mixed content list):**

```dart
@override
Widget build(BuildContext context) {
  return VideoPoolScope(
    config: const VideoPoolConfig(
      maxConcurrent: 2,
      preloadCount: 1,
      visibilityPlayThreshold: 0.6,
      visibilityPauseThreshold: 0.4,
    ),
    adapterFactory: (_) => MediaKitAdapter(),
    sourceResolver: (index) => getVideoSource(index),
    child: VideoListView(
      itemCount: feedItems.length,
      itemExtent: 400,
      itemBuilder: (context, index) {
        final item = feedItems[index];
        if (item.isVideo) {
          return VideoCard(index: item.videoIndex, source: item.videoSource);
        }
        return TextPostWidget(item);
      },
    ),
  );
}
```

## How It Works

```
User swipes to video 5
         │
    VisibilityTracker computes intersection ratios
         │
    VideoPool.onVisibilityChanged(primary: 5, ratios: {4: 0.1, 5: 0.95, 6: 0.05})
         │
    LifecycleOrchestrator.reconcile()
    ├── Query DeviceMonitor → thermal=nominal, effectiveMax=3
    ├── toRelease: {2}     → Player holding video 2 returns to idle
    ├── toPreload: {6}     → Released player gets swapSource(video6)
    ├── toPlay:   {5}      → Plays (instant if preloaded from previous swipe)
    └── toPause:  {4}      → Pause but keep decoder allocated
         │
    Key: NO player.dispose() happened. Players REUSED via swapSource().
```

### Instance Reuse (Core Innovation)

Traditional approach: `dispose()` + `new Player()` on every scroll → decoder teardown, GC pressure, jank.

video_pool approach: Pool creates N players at init. They are **never disposed** during normal scroll:

```
Pool Init:   Create 3 Player instances
Scroll 1→2:  Player-0 stays on video 1 (pause), Player-1 plays video 2
Scroll 2→3:  Player-0 gets swapSource(video 4) for preload, Player-2 plays video 3
Scroll 3→4:  Player-1 gets swapSource(video 5) for preload, Player-0 plays video 4
...
Result: 3 players handle infinite scroll. Zero GC pressure. Instant transitions.
```

## Architecture

```
VideoPoolScope (widget — owns lifecycle; optional VideoPoolController)
├── VideoPool (coordinator — the brain)
│   ├── PoolEntry[0..N] (fixed slots, never disposed during scroll)
│   │   └── PlayerAdapter → MediaKitAdapter (swapSource reuse)
│   ├── LifecycleOrchestrator
│   │   └── LifecyclePolicy (pluggable strategy)
│   ├── MemoryManager (LRU budget tracking, emergency flush)
│   ├── QoeTracker (TTFF, rebuffer, watch time)
│   └── FilePreloadManager (disk cache + play-while-caching proxy)
├── AudioFocusManager (system audio session, lifecycle observer)
├── DeviceMonitor (native thermal + memory streams)
└── VisibilityTracker (intersection ratio computation)
```

## API Reference

### VideoPoolConfig

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `maxConcurrent` | `int` | `3` | Max simultaneous player instances in pool |
| `preloadCount` | `int` | `1` | Number of adjacent slots to preload ahead |
| `memoryBudgetBytes` | `int` | `150 MB` | Soft memory budget for all players combined |
| `visibilityPlayThreshold` | `double` | `0.6` | Min intersection ratio to auto-play (60%) |
| `visibilityPauseThreshold` | `double` | `0.4` | Ratio below which to auto-pause (40%) |
| `preloadTimeout` | `Duration` | `10s` | Max time for a preload operation |
| `defaultPlaybackConfig` | `PlaybackConfig` | `PlaybackConfig()` | Loop, volume and speed applied to every player |
| `lifecyclePolicy` | `LifecyclePolicy?` | `DefaultLifecyclePolicy` | Custom reconciliation strategy |
| `logLevel` | `LogLevel` | `none` | Diagnostic logging: none/error/warning/info/debug |
| `iosAudioCategory` | `IosAudioCategory` | `playback` | `AVAudioSession` category (`playback`, `ambient`, `soloAmbient`) |
| `preloadBudget` | `PreloadBudget` | `PreloadBudget.seconds(3)` | How much of each upcoming video to prefetch |
| `abrPolicy` | `HlsRenditionSelector?` | `HlsRenditionSelector()` | HLS variant choice from the measured bandwidth; `null` disables it |

### VideoSource

```dart
const VideoSource(
  url: 'https://example.com/video.mp4',
  type: VideoSourceType.network,  // .network (default), .file, .asset
  headers: {'Authorization': 'Bearer token'},
  thumbnailUrl: 'https://example.com/thumb.jpg',
  cacheKey: 'custom-key',  // defaults to url
  resolutionHint: ResolutionHint.hd1080,  // for memory estimation
)
```

### Widgets

| Widget | Purpose |
|--------|---------|
| `VideoPoolScope` | Owns pool lifecycle. Place above your feed widget. |
| `VideoFeedView` | TikTok/Reels full-screen `PageView` with snapping. |
| `VideoListView` | Instagram-style scrollable `ListView` for mixed content. |
| `VideoCard` | Individual video with lifecycle rendering (thumbnail → loading → playing → error). |
| `VideoThumbnail` | Placeholder image before video loads. |
| `VideoOverlay` | Play/pause/buffering overlay controls. |
| `VideoErrorWidget` | Error UI with retry button. |

### Custom LifecyclePolicy

Implement `LifecyclePolicy` to control how the pool allocates players:

```dart
class BatterySaverPolicy implements LifecyclePolicy {
  const BatterySaverPolicy();

  @override
  ReconciliationPlan reconcile({
    required int primaryIndex,
    required Map<int, double> visibilityRatios,
    required int effectiveMaxConcurrent,
    required int effectivePreloadCount,
    required Set<int> currentlyActive,
  }) {
    // Only play the primary video, release everything else immediately
    return ReconciliationPlan(
      toPlay: {primaryIndex},
      toRelease: currentlyActive.difference({primaryIndex}),
    );
  }
}

// Usage:
VideoPoolConfig(
  lifecyclePolicy: const BatterySaverPolicy(),
)
```

## Swappable Player Backends

The pool talks to players through the `PlayerAdapter` interface, so you can
choose the playback backend:

| Adapter | Backend | Notes |
|---------|---------|-------|
| `MediaKitAdapter` (default) | [media_kit](https://pub.dev/packages/media_kit) | Reuses the decoder pipeline via `swapSource` — lowest-latency transitions. HLS fast-start tuning built in. |
| `VideoPlayerAdapter` | [video_player](https://pub.dev/packages/video_player) | Uses the standard `video_player` interface, so you can swap in any compatible backend — e.g. [`fvp`](https://pub.dev/packages/fvp) (libmpv), ExoPlayer, or AVPlayer. |

Pick the adapter in `adapterFactory`. `VideoPlayerAdapter` lives in its own
library, so apps that only use media_kit never import it:

```dart
import 'package:video_pool/video_pool.dart';
import 'package:video_pool/video_pool_video_player.dart';

VideoPoolScope(
  config: const VideoPoolConfig(maxConcurrent: 3, preloadCount: 1),
  adapterFactory: (_) => VideoPlayerAdapter(), // instead of MediaKitAdapter()
  sourceResolver: (index) => videos[index],
  child: VideoFeedView(sources: videos),
)
```

To route `video_player` (and therefore `VideoPlayerAdapter`) through **fvp**,
call `fvp.registerWith()` once at app start — no other change is required:

```dart
import 'package:fvp/fvp.dart' as fvp;

void main() {
  fvp.registerWith(); // video_player now uses libmpv via fvp
  runApp(const MyApp());
}
```

> **Swap trade-off:** `video_player`'s controller has no in-place source swap, so
> `VideoPlayerAdapter.swapSource()` disposes the controller and creates a fresh
> one (the decoder is recreated, not reused). The video surface element stays
> mounted across swaps. `MediaKitAdapter` remains the lower-latency default;
> reach for `VideoPlayerAdapter` when you need a specific `video_player` backend.

## Thermal & Memory Behavior

The pool dynamically adapts to device conditions:

| Condition | Effect |
|-----------|--------|
| Thermal nominal | Full `maxConcurrent`, full `preloadCount` |
| Thermal fair | `preloadCount` − 1 |
| Thermal serious | `maxConcurrent` halved (at least 1), preloading disabled |
| Thermal critical | 1 player, preloading disabled |
| Memory warning (Android `TRIM_MEMORY_RUNNING_MODERATE`, iOS memory-pressure warning) | Preloading disabled, budget reduced to 75% |
| Memory critical (Android `TRIM_MEMORY_RUNNING_LOW` / `RUNNING_CRITICAL`, iOS memory warning or critical pressure) | `maxConcurrent` halved (at least 1), preloading disabled, budget reduced to 50% |
| Memory terminal (Android `onLowMemory()`) | 1 player, budget 25%, **emergency flush** — every player except the primary is disposed (skipped during the first 5 s after the pool starts) |
| Memory recovery (terminal → normal) | Pool auto-recovers to `maxConcurrent` entries and re-reconciles |

Thermal and memory reductions are applied one after the other, so they stack.

## Platform Setup

This package uses [media_kit](https://pub.dev/packages/media_kit) for video playback. Follow the [media_kit platform setup guide](https://github.com/media-kit/media-kit#platform-specific-preparation) for:

- **iOS**: Add to `Podfile` and run `pod install`. Swift Package Manager is also supported (Flutter 3.44+) — no extra steps; the same native sources back both build systems.
- **Android**: No additional setup needed (uses bundled native libraries). The
  plugin uses Built-in Kotlin and does not apply the Kotlin Gradle Plugin, so it
  builds on both AGP 8 and AGP 9.

### Platform Support

| Platform | Status | Notes |
|----------|--------|-------|
| Android | ✅ Supported | Full native monitoring (thermal, memory, audio focus) |
| iOS | ✅ Supported | Full native monitoring (thermal, memory, audio focus) |
| macOS / Windows / Linux | ✅ Supported | Pooling + playback work via media_kit. A no-op device monitor is selected automatically (no native thermal/memory throttling or audio focus — those are Android/iOS only). Verified end-to-end on macOS (builds, runs, pool active, no `MissingPluginException`). |
| Web | ✅ Supported | Compiles and runs via conditional compilation — with both dart2js and **WebAssembly** (`flutter build web --wasm`). The HLS `setProperty` tuning and the `dart:io` disk cache / thumbnail extractor fall back to no-op web stubs, so the pool streams network URLs directly. |

> The package selects platform implementations at compile time, so the same `import 'package:video_pool/video_pool.dart'` works everywhere. On web and desktop the disk cache and native device monitor become no-ops; pooling, visibility lifecycle, and playback still work. The package declares all six platforms (Android, iOS, web, macOS, Windows, Linux) — native channels back Android/iOS, and the rest use pure-Dart fallbacks.

> Want to swap the playback backend (e.g. fvp instead of media_kit)? See
> [Swappable Player Backends](#swappable-player-backends).

### Minimum Requirements

| Platform | Minimum Version |
|----------|----------------|
| iOS | 15.0 |
| Android | API 24 (7.0) |
| Flutter | 3.47.0 |
| Dart | 3.13.0 |

## Dependencies

| Package | Purpose |
|---------|---------|
| [media_kit](https://pub.dev/packages/media_kit) | Cross-platform GPU-accelerated video playback |
| [media_kit_video](https://pub.dev/packages/media_kit_video) | Video rendering widget |
| [media_kit_libs_video](https://pub.dev/packages/media_kit_libs_video) | Native video codec libraries |
| [video_player](https://pub.dev/packages/video_player) | Only used by the optional `VideoPlayerAdapter` (`package:video_pool/video_pool_video_player.dart`) |
| [crypto](https://pub.dev/packages/crypto) | SHA-256 hashing for disk cache filenames |

Disk cache uses `dart:io` + `Isolate`. Audio focus uses platform channels. State management uses `InheritedWidget` + `ValueNotifier` — no Provider/Riverpod required.

## Example App

See the [`example/`](example/) directory. The showcase app has three tabs:

- **Feed** — Full-screen vertical (TikTok-style) feed with disk caching and a live event overlay
- **Discover** — Instagram-style list mixing video cards and text posts
- **Insights** — Live pool state, QoE metrics (TTFF, rebuffering, watch time), cache and device status

A custom `LifecyclePolicy` is shown in [Custom LifecyclePolicy](#custom-lifecyclepolicy) above; the example app uses the default policy.

```bash
cd example
flutter run            # full showcase (lib/main.dart)
flutter run -t lib/minimal_example.dart   # the 5-line minimal feed
```

## How does it compare?

`video_pool` is not a player or a "play one video" widget — it's the
**orchestration layer** for feeds of *many* videos. Use whatever fits:

| Package | Best for | vs. video_pool |
|---------|----------|----------------|
| [`video_player`](https://pub.dev/packages/video_player) / [`chewie`](https://pub.dev/packages/chewie) | A single video or a player with controls | No pooling — one controller per video; rebuilding a feed re-creates decoders on every scroll. `video_pool` can *drive* `video_player` via `VideoPlayerAdapter`. |
| [`better_player`](https://pub.dev/packages/better_player) (1.39+) | An all-in-one player: DRM, subtitles, PiP, its own cache, and — since 1.39 — a feed (`BetterPlayerFeed`) with a player pool and QoE telemetry | The closest alternative. Choose it if you need DRM, subtitles or PiP. `video_pool` differs in: thermal throttling and memory-pressure handling (native iOS/Android signals shrink the pool), a play-while-caching proxy (partially cached videos keep playing, HLS segments cached), swipe-direction preload budgets, and a swappable backend (media_kit **or** any `video_player` implementation). |
| [`preload_page_view`](https://pub.dev/packages/preload_page_view) | Pre-building adjacent pages in a `PageView` | Solves widget pre-building, not *player* lifecycle. You still create/dispose controllers yourself. `video_pool` manages the players. |
| **video_pool** | TikTok/Reels/Instagram feeds of many videos | Fixed pool reused via `swapSource()`, visibility lifecycle, thermal/memory throttling, play-while-caching disk cache, QoE metrics, swappable backend (media_kit **or** video_player/fvp). No DRM, subtitles or PiP. |

Rule of thumb: one video → `video_player`/`chewie`; a scrollable feed of videos →
`video_pool`.

## Roadmap

- ✅ Web & desktop support (0.4.0)
- ✅ `video_player`-compatible adapter for fvp / ExoPlayer / AVPlayer (0.5.0)
- ✅ WebAssembly (WASM) support, play-while-caching proxy, QoE metrics, HLS rendition choice (1.0.0)
- ⏳ Subtitle pass-through (gathering interest)

### A note on media_kit

`MediaKitAdapter` is the default because media_kit can swap sources without
tearing down the decoder. media_kit has not published a release since
December 2025 (media_kit 1.2.6, media_kit_video 2.0.1). If that becomes a
problem on a future Flutter or OS release, switch to `VideoPlayerAdapter` —
the pool, widgets and cache do not depend on media_kit, only the adapter does.

Ideas and feedback are welcome — open an issue or see
[CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT — see [LICENSE](LICENSE) for details.
