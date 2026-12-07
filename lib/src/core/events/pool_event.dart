import '../lifecycle/lifecycle_state.dart';
import '../memory/memory_pressure_level.dart';
import '../models/thermal_status.dart';

/// Base class for all pool events.
///
/// Every event carries a [timestamp] (milliseconds since epoch) recorded at
/// creation time, enabling replay, ordering, and latency analysis.
sealed class PoolEvent {
  /// Creates a pool event with the current time as its timestamp.
  PoolEvent() : timestamp = DateTime.now().millisecondsSinceEpoch;

  /// The wall-clock time this event was created, in milliseconds since epoch.
  final int timestamp;
}

/// Emitted when a player instance swaps its media source to a new index.
///
/// Tracks whether the swap was a warm start (reusing a previously prepared
/// decoder) and how long the swap operation took.
class SwapEvent extends PoolEvent {
  /// Creates a swap event.
  SwapEvent({
    required this.entryId,
    required this.fromIndex,
    required this.toIndex,
    required this.durationMs,
    required this.isWarmStart,
  });

  /// The pool entry (player slot) that performed the swap.
  final int entryId;

  /// The feed index the player was previously assigned to.
  final int fromIndex;

  /// The feed index the player is now assigned to.
  final int toIndex;

  /// How long the swap operation took in milliseconds.
  final int durationMs;

  /// Whether the swap reused a warm decoder pipeline (`true`) or required a
  /// cold start (`false`).
  final bool isWarmStart;
}

/// Emitted after the orchestrator completes a reconciliation pass.
///
/// Contains the counts from the resulting [ReconciliationPlan] so callers
/// can track how the pool is being managed over time.
class ReconcileEvent extends PoolEvent {
  /// Creates a reconcile event.
  ReconcileEvent({
    required this.primaryIndex,
    required this.playCount,
    required this.preloadCount,
    required this.pauseCount,
    required this.releaseCount,
  });

  /// The feed index currently considered primary (most visible).
  final int primaryIndex;

  /// Number of entries moved to the playing state.
  final int playCount;

  /// Number of entries moved to the preloading state.
  final int preloadCount;

  /// Number of entries paused in this reconciliation.
  final int pauseCount;

  /// Number of entries released (returned to idle) in this reconciliation.
  final int releaseCount;
}

/// Emitted when thermal or memory conditions cause the pool to throttle.
///
/// Records the device state and the effective concurrency limit that resulted.
class ThrottleEvent extends PoolEvent {
  /// Creates a throttle event.
  ThrottleEvent({
    required this.thermalLevel,
    required this.memoryPressure,
    required this.effectiveMaxConcurrent,
  });

  /// The current thermal level reported by the OS.
  final ThermalLevel thermalLevel;

  /// The current memory pressure level reported by the OS.
  final MemoryPressureLevel memoryPressure;

  /// The effective maximum concurrent players after throttling is applied.
  final int effectiveMaxConcurrent;
}

/// Actions that can occur on a cache entry.
enum CacheAction {
  /// The requested video was found in the disk cache.
  hit,

  /// The requested video was not in the disk cache.
  miss,

  /// A cached entry was evicted (LRU or size-based).
  evict,

  /// A prefetch download completed and was written to cache.
  prefetchComplete,
}

/// Emitted on disk cache interactions (hit, miss, evict, prefetch complete).
class CacheEvent extends PoolEvent {
  /// Creates a cache event.
  CacheEvent({
    required this.cacheKey,
    required this.action,
    required this.sizeBytes,
    this.downloadDurationMs,
    this.diskBytes = 0,
  });

  /// The cache key (typically the video URL or a hash of it).
  final String cacheKey;

  /// What happened to this cache entry.
  final CacheAction action;

  /// Bytes involved in this event.
  ///
  /// For [CacheAction.hit] / [CacheAction.miss] (a request served by the
  /// play-while-caching proxy) this is the number of bytes fetched from the
  /// network; for [CacheAction.prefetchComplete] the bytes downloaded; for
  /// [CacheAction.evict] the size of the deleted file.
  final int sizeBytes;

  /// Bytes served from disk for a proxied request (0 otherwise).
  final int diskBytes;

  /// How long the network transfer took in milliseconds, when bytes were
  /// downloaded (prefetch or proxied request); `null` otherwise.
  final int? downloadDurationMs;
}

/// Emitted when a pool entry transitions between lifecycle states.
class LifecycleEvent extends PoolEvent {
  /// Creates a lifecycle event.
  LifecycleEvent({
    required this.entryId,
    required this.index,
    required this.fromState,
    required this.toState,
  });

  /// The pool entry whose state changed.
  final int entryId;

  /// The feed index associated with this entry.
  final int index;

  /// The lifecycle state before the transition.
  final LifecycleState fromState;

  /// The lifecycle state after the transition.
  final LifecycleState toState;
}

/// Emitted when an emergency memory flush disposes all non-primary players.
class EmergencyFlushEvent extends PoolEvent {
  /// Creates an emergency flush event.
  EmergencyFlushEvent({
    required this.survivorEntryId,
    required this.disposedCount,
  });

  /// The entry ID of the surviving (primary) player, or `null` if everything
  /// was disposed.
  final int? survivorEntryId;

  /// The number of player instances that were disposed during the flush.
  final int disposedCount;
}

/// Base class for all token-related events in the decoder budget system.
///
/// Token events are emitted by [DecoderBudget] implementations when tokens
/// are requested, granted (released back), or revoked.
sealed class TokenEvent extends PoolEvent {
  /// Creates a token event for the given [poolId].
  TokenEvent({required this.poolId});

  /// The pool that this token event relates to.
  final String poolId;
}

/// Emitted when a pool requests tokens from the decoder budget.
///
/// Records both the [requested] amount and the actually [granted] amount,
/// which may be less if the budget is partially or fully exhausted.
class TokenRequestEvent extends TokenEvent {
  /// Creates a token request event.
  TokenRequestEvent({
    required super.poolId,
    required this.requested,
    required this.granted,
  });

  /// The number of tokens the pool requested.
  final int requested;

  /// The number of tokens actually granted (<= [requested]).
  final int granted;
}

/// Emitted when tokens are revoked from a pool due to budget reduction.
///
/// This can happen when [GlobalDecoderBudget.reduceBudget] is called
/// (e.g. after a decoder initialization failure) and the pool is
/// over-allocated.
class TokenRevokedEvent extends TokenEvent {
  /// Creates a token revoked event.
  TokenRevokedEvent({
    required super.poolId,
    required this.revokedCount,
    required this.reason,
  });

  /// The number of tokens revoked.
  final int revokedCount;

  /// A machine-readable reason for the revocation (e.g. `budget_reduced`).
  final String reason;
}

/// Emitted when tokens are released back to the budget, making them
/// available for other pools.
class TokenGrantedEvent extends TokenEvent {
  /// Creates a token granted event.
  TokenGrantedEvent({required super.poolId, required this.grantedCount});

  /// The number of tokens that were released (now available).
  final int grantedCount;
}

/// A bandwidth measurement sample from a completed download.
///
/// Emitted after each successful prefetch, allowing consumers to track
/// network conditions over time.
class BandwidthSampleEvent extends PoolEvent {
  /// Creates a bandwidth sample event.
  BandwidthSampleEvent({
    required this.bytesReceived,
    required this.durationMs,
    required this.estimatedBytesPerSec,
    required this.concurrentDownloadsCount,
  });

  /// Number of bytes downloaded in this sample.
  final int bytesReceived;

  /// Download duration in milliseconds.
  final int durationMs;

  /// Current EMA-smoothed bandwidth estimate in bytes/second.
  final int estimatedBytesPerSec;

  /// Number of concurrent downloads at the time of measurement.
  final int concurrentDownloadsCount;
}

/// Emitted when an error occurs within the pool or one of its subsystems.
class ErrorEvent extends PoolEvent {
  /// Creates an error event.
  ErrorEvent({required this.code, required this.message, required this.fatal});

  /// A short, machine-readable error code (e.g. `SWAP_TIMEOUT`).
  final String code;

  /// A human-readable description of the error.
  final String message;

  /// Whether the error is fatal (requires user intervention or restart).
  final bool fatal;
}

/// Emitted when the predictive scroll engine makes or resolves a prediction.
///
/// When first emitted, [actualIndex] is `null` — the prediction is outstanding.
/// When the user stops scrolling, a second [PredictionEvent] is emitted with
/// [actualIndex] set to the true landing index, allowing accuracy tracking.
class PredictionEvent extends PoolEvent {
  /// Creates a prediction event.
  PredictionEvent({
    required this.predictedIndex,
    required this.confidence,
    this.actualIndex,
  });

  /// The feed index the engine predicted the scroll would land on.
  final int predictedIndex;

  /// Confidence of this prediction (0.0 – 1.0).
  ///
  /// A confidence of 0.0 on a resolved event (where [actualIndex] is set)
  /// indicates this is a resolution, not a fresh prediction.
  final double confidence;

  /// The actual index the user landed on, or `null` if not yet resolved.
  final int? actualIndex;
}

/// Quality-of-experience measurements for the item that is playing.
///
/// All durations come from the pool's clock, so tests can drive them with a
/// fake clock (see `VideoPool.clock`).
sealed class QoeEvent extends PoolEvent {
  /// Creates a QoE event for [index].
  QoeEvent({required this.index});

  /// The feed index the measurement belongs to.
  final int index;
}

/// The primary item showed its first frame.
class PlaybackStartEvent extends QoeEvent {
  /// Creates a playback start event.
  PlaybackStartEvent({
    required super.index,
    required this.timeToFirstFrameMs,
    required this.swipeToPlayMs,
  });

  /// Time from the item first becoming visible to its first frame.
  final int timeToFirstFrameMs;

  /// Time from the item becoming the primary (the swipe settling on it) to
  /// its first frame. At most [timeToFirstFrameMs].
  final int swipeToPlayMs;
}

/// Playback of the primary item stalled to buffer and then continued (or
/// stopped).
class RebufferEvent extends QoeEvent {
  /// Creates a rebuffer event.
  RebufferEvent({required super.index, required this.durationMs});

  /// How long the stall lasted.
  final int durationMs;
}

/// A stretch of uninterrupted playback of the primary item ended.
class WatchTimeEvent extends QoeEvent {
  /// Creates a watch time event.
  WatchTimeEvent({required super.index, required this.durationMs});

  /// How long the item played in this stretch.
  final int durationMs;
}
