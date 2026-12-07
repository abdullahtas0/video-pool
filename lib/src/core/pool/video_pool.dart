import 'dart:async';

import 'package:flutter/foundation.dart';

import '../adapter/player_adapter.dart';
import '../adapter/player_state.dart';
import '../cache/bandwidth_estimator.dart';
import '../events/event_ring_buffer.dart';
import '../events/metrics_snapshot.dart';
import '../events/pool_event.dart';
import '../cache/file_preload_manager.dart';
import '../cache/hls_playlist.dart';
import '../cache/preload_budget.dart';
import '../lifecycle/lifecycle_orchestrator.dart';
import '../lifecycle/lifecycle_policy.dart';
import '../lifecycle/lifecycle_state.dart';
import '../memory/memory_manager.dart';
import '../metrics/qoe_tracker.dart';
import '../memory/memory_pressure_level.dart';
import '../models/playback_config.dart';
import '../models/thermal_status.dart';
import '../models/video_source.dart';
import '../prediction/predictive_scroll_engine.dart';
import 'bandwidth_thresholds.dart';
import 'decoder_budget.dart';
import 'pool_config.dart';
import 'pool_entry.dart';
import 'pool_statistics.dart';
import 'video_pool_logger.dart';

/// Callback to resolve a video index to its [VideoSource].
///
/// The pool calls this when it needs to assign a player to a new index
/// during reconciliation (e.g. for preloading adjacent slots).
typedef VideoSourceResolver = VideoSource? Function(int index);

/// The central video pool coordinator.
///
/// Creates a fixed number of [PlayerAdapter] instances at initialization and
/// reuses them via [PlayerAdapter.swapSource] as the user scrolls. Players
/// are **never** disposed during normal scrolling — only during pool shutdown
/// or emergency memory pressure.
///
/// Usage:
/// ```dart
/// final pool = VideoPool(
///   config: const VideoPoolConfig(),
///   adapterFactory: (id) => MediaKitAdapter(id: id),
///   sourceResolver: (index) => videoSources[index],
/// );
/// ```
class VideoPool {
  /// Creates a [VideoPool] with the given [config] and adapter factory.
  ///
  /// [adapterFactory] is called [config.maxConcurrent] times to create
  /// the initial pool of player instances.
  ///
  /// [sourceResolver] maps a video index to its [VideoSource]. Called during
  /// reconciliation to get the source for preloading/playing.
  ///
  /// [filePreloadManager] enables disk caching. When provided, the pool
  /// checks the cache before network requests and prefetches adjacent videos.
  ///
  /// [decoderBudget] enables cooperative multi-pool token sharing. When
  /// provided, the pool requests decoder tokens from the shared budget
  /// instead of using [VideoPoolConfig.maxConcurrent] directly. This allows
  /// multiple pools (e.g. main feed + PiP) to share hardware decoder slots.
  ///
  /// [clock] is the time source for QoE metrics ([QoeEvent]s); it defaults
  /// to [DateTime.now] and exists so tests can use a fake clock.
  VideoPool({
    required this.config,
    required PlayerAdapter Function(int id) adapterFactory,
    required this.sourceResolver,
    this._filePreloadManager,
    this._decoderBudget,
    DateTime Function()? clock,
  }) : _adapterFactory = adapterFactory,
       _qoe = QoeTracker(clock ?? DateTime.now),
       _poolId = 'pool_${_poolIdCounter++}',
       _logger = VideoPoolLogger(level: config.logLevel),
       _orchestrator = LifecycleOrchestrator(
         policy: config.lifecyclePolicy ?? const DefaultLifecyclePolicy(),
         logger: VideoPoolLogger(level: config.logLevel),
       ),
       _memoryManager = MemoryManager(
         budgetBytes: config.memoryBudgetBytes,
         logger: VideoPoolLogger(level: config.logLevel),
       ) {
    // Determine how many entries to create.
    final desiredCount = config.maxConcurrent.clamp(1, 10);
    final int effectiveMaxConcurrent;

    if (_decoderBudget != null) {
      // Request tokens from the shared budget.
      _grantedTokens = _decoderBudget.requestTokens(_poolId, desiredCount);
      effectiveMaxConcurrent = _grantedTokens;

      // Listen for token revocations targeting this pool.
      _tokenSubscription = _decoderBudget.tokenEvents.listen(_onTokenEvent);
    } else {
      _grantedTokens = desiredCount;
      effectiveMaxConcurrent = desiredCount;
    }

    // Create the initial pool of player instances.
    for (var i = 0; i < effectiveMaxConcurrent; i++) {
      final adapter = adapterFactory(i);
      final entry = PoolEntry(id: _nextEntryId++, adapter: adapter);
      _entries.add(entry);
      _memoryManager.track(entry);
      _totalCreated++;
    }

    _cacheSubscription = _filePreloadManager?.events.listen(_onCacheEvent);

    _logger.info(
      'Pool $_poolId initialized with ${_entries.length} entries '
      '(requested $desiredCount, granted $effectiveMaxConcurrent), '
      'budget: ${config.memoryBudgetBytes ~/ (1024 * 1024)}MB',
    );
  }

  /// Global pool ID counter for generating unique pool identifiers.
  static int _poolIdCounter = 0;

  /// Pool configuration.
  final VideoPoolConfig config;

  /// Factory for creating new adapters (used for recovery after emergency flush).
  final PlayerAdapter Function(int id) _adapterFactory;

  /// Optional disk cache manager for preloading video data.
  final FilePreloadManager? _filePreloadManager;

  /// Optional shared decoder budget for cooperative multi-pool operation.
  final DecoderBudget? _decoderBudget;

  /// Unique identifier for this pool instance (used with [DecoderBudget]).
  final String _poolId;

  /// Number of decoder tokens currently granted to this pool.
  int _grantedTokens = 0;

  /// Subscription to token events from the decoder budget.
  StreamSubscription<TokenEvent>? _tokenSubscription;

  /// Subscription to disk-cache events (errors, hits, transfers).
  StreamSubscription<PoolEvent>? _cacheSubscription;

  /// Smallest network transfer that counts as a bandwidth sample; tiny
  /// probe requests are dominated by latency and would skew the estimate.
  static const int _minBandwidthSampleBytes = 64 * 1024;

  /// Forward cache events and feed real transfer sizes to the estimator.
  void _onCacheEvent(PoolEvent event) {
    if (_disposed) return;
    _emit(event);
    if (event is CacheEvent) {
      final ms = event.downloadDurationMs;
      if (ms != null && event.sizeBytes >= _minBandwidthSampleBytes) {
        _bandwidthEstimator.addSample(event.sizeBytes, ms);
        _emit(
          BandwidthSampleEvent(
            bytesReceived: event.sizeBytes,
            durationMs: ms,
            estimatedBytesPerSec: _bandwidthEstimator.estimatedBytesPerSec ?? 0,
            concurrentDownloadsCount: 1,
          ),
        );
      }
    }
  }

  /// Estimates network bandwidth from prefetch download durations.
  final BandwidthEstimator _bandwidthEstimator = BandwidthEstimator();

  /// Next entry ID (monotonically increasing, never reused).
  int _nextEntryId = 0;

  /// Direction of the last swipe: 1 towards higher indices, -1 back.
  int _scrollDirection = 1;

  /// Bandwidth tier from the current estimate.
  BandwidthTier get _bandwidthTier => BandwidthTier.of(
    _bandwidthEstimator.estimatedBytesPerSec,
    config.bandwidthThresholds ?? const BandwidthThresholds(),
  );

  /// Fetch the item just past the preloaded players, in the swipe
  /// direction, to disk using [VideoPoolConfig.preloadBudget]. When the
  /// direction flips, prefetches for the old direction are cancelled.
  void _prefetchAhead(int primary, int previousPrimary) {
    final manager = _filePreloadManager;
    if (manager == null || _disposed) return;
    var flipped = false;
    if (previousPrimary >= 0) {
      final direction = primary > previousPrimary ? 1 : -1;
      flipped = direction != _scrollDirection;
      _scrollDirection = direction;
    }
    final target = primary + _scrollDirection * (config.preloadCount + 1);
    final source = _isValidIndex(target) ? _resolve(target) : null;
    if (flipped) {
      manager.cancelPrefetchesExcept({?source?.cacheKey});
    }
    if (source == null || _suspended) return;
    final budget = config.preloadBudget;
    unawaited(
      manager
          .prefetch(
            source,
            bytesToFetch: budget.progressiveBytes(
              bitrateBitsPerSec: source.bitrateBitsPerSec,
              tier: _bandwidthTier,
            ),
            hlsSeconds: budget.hlsSeconds,
            hlsVariantSelector: _variantChooser(),
          )
          .catchError((Object e, StackTrace st) {
            _logger.error('Prefetch of $target failed', e, st);
            return null;
          }),
    );
  }

  /// The [VideoPoolConfig.abrPolicy] choice for [source], once bandwidth
  /// is known; `null` keeps the source as it is.
  Future<VideoSource?> _renditionFor(
    FilePreloadManager manager,
    VideoSource source,
  ) async {
    final choose = _variantChooser();
    if (choose == null || !isHlsPlaylistUrl(source.url)) return null;
    final rendition = await manager.hlsRendition(source, choose);
    if (rendition != null) {
      _logger.debug('HLS rendition for ${source.url}: ${rendition.url}');
    }
    return rendition;
  }

  /// Variant chooser from [VideoPoolConfig.abrPolicy] and the current
  /// bandwidth estimate, or `null` without a policy or a measurement.
  HlsVariant Function(List<HlsVariant>)? _variantChooser() {
    final policy = config.abrPolicy;
    final bytesPerSec = _bandwidthEstimator.estimatedBytesPerSec;
    if (policy == null || bytesPerSec == null) return null;
    return (variants) =>
        policy.select(variants, bandwidthBitsPerSec: bytesPerSec * 8);
  }

  /// Quality-of-experience bookkeeping for the primary item.
  final QoeTracker _qoe;

  void _emitAll(List<PoolEvent> events) {
    for (final event in events) {
      _emit(event);
    }
  }

  /// Elapsed time since pool creation.
  ///
  /// Used to prevent emergency flush during the initial warmup period.
  /// Some devices (e.g. MIUI on Redmi) report terminal memory pressure
  /// immediately on app start, which would destroy all entries permanently.
  /// Uses [Stopwatch] instead of [DateTime] for monotonic timing that is
  /// immune to system clock changes.
  final Stopwatch _warmupWatch = Stopwatch()..start();

  /// Resolves a video index to its source.
  /// Maps indices to sources. Replacing it affects items the pool opens
  /// from now on; players already showing an item keep their source.
  VideoSourceResolver sourceResolver;

  /// The lifecycle orchestrator.
  final LifecycleOrchestrator _orchestrator;

  /// Memory manager for budget tracking and eviction.
  final MemoryManager _memoryManager;

  /// Logger.
  final VideoPoolLogger _logger;

  /// All pool entries (both active and idle).
  final List<PoolEntry> _entries = [];

  /// Whether the pool has been disposed.
  bool _disposed = false;

  /// Number of queued steps currently executing (0 or 1).
  int _stepsRunning = 0;

  /// How long [dispose] waits for an in-flight step before tearing down.
  static const Duration disposeStepTimeout = Duration(seconds: 5);

  /// Ring buffer storing the last 1000 pool events for metrics computation.
  final EventRingBuffer _eventBuffer = EventRingBuffer();

  /// Broadcast stream controller for pool events.
  final StreamController<PoolEvent> _eventController =
      StreamController<PoolEvent>.broadcast(sync: true);

  /// A broadcast stream of all pool events.
  ///
  /// Listeners receive events in real time. For aggregated metrics, use
  /// the [metrics] getter instead.
  Stream<PoolEvent> get eventStream => _eventController.stream;

  /// Computes a point-in-time metrics snapshot from the event ring buffer.
  MetricsSnapshot get metrics => MetricsSnapshot.fromBuffer(_eventBuffer);

  /// Emits a pool event to both the ring buffer and the stream.
  void _emit(PoolEvent event) {
    if (_disposed) return;
    _eventBuffer.add(event);
    _eventController.add(event);
  }

  /// Notifies listeners when reconciliation completes and entries change.
  ///
  /// Widgets like [VideoCard] listen to this to rebuild when a pool entry
  /// is assigned to their index.
  final ValueNotifier<int> reconciliationNotifier = ValueNotifier<int>(0);

  /// Guards against concurrent reconciliation.
  Future<void>? _activeReconciliation;

  /// Monotonically increasing version to implement "latest wins" for rapid scroll.
  int _reconciliationVersion = 0;

  // --- Statistics counters ---
  int _totalCreated = 0;
  int _swapCount = 0;
  int _disposeCount = 0;
  int _cacheHits = 0;
  int _cacheMisses = 0;

  // --- Device state ---
  ThermalLevel _thermalLevel = ThermalLevel.nominal;
  MemoryPressureLevel _memoryPressure = MemoryPressureLevel.normal;

  /// Whether any device status has been received yet. The first one is
  /// always reported; later ones only when thermal or memory level changes.
  bool _hasDeviceStatus = false;

  /// Whether the current terminal-pressure episode has already been flushed.
  bool _terminalFlushed = false;

  // --- Last known visibility state (for resume after background) ---
  int _lastPrimaryIndex = -1;

  final ValueNotifier<int> _primaryIndex = ValueNotifier<int>(-1);

  /// Index of the item the pool currently treats as primary (the one that
  /// plays), or -1 before the first visibility update.
  ValueListenable<int> get primaryIndex => _primaryIndex;
  Map<int, double> _lastVisibilityRatios = const {};

  // --- Threshold state for deduplication ---
  Set<int> _lastPlayableIndices = {};

  // --- Predictive scroll engine ---
  final PredictiveScrollEngine _scrollEngine = const PredictiveScrollEngine();
  int? _lastPredictedIndex;
  int _predictionStableCount = 0;

  /// Called by the visibility tracker when viewport changes.
  ///
  /// [primaryIndex] is the most visible slot index.
  /// [visibilityRatios] maps visible slot indices to their visibility (0.0–1.0).
  ///
  /// Uses threshold state comparison to skip redundant reconciliations.
  /// Only reconciles when the primary index changes or a video crosses the
  /// [VideoPoolConfig.visibilityPlayThreshold] boundary.
  ///
  /// [itemCount], when given, bounds every index the pool will hand to the
  /// source resolver. Indices `< 0` or `>= itemCount` are never resolved; a
  /// negative [primaryIndex] is ignored (use [pauseAll] to stop playback).
  void onVisibilityChanged({
    required int primaryIndex,
    required Map<int, double> visibilityRatios,
    int? itemCount,
  }) {
    if (_disposed) return;
    if (itemCount != null) this.itemCount = itemCount;
    if (!_isValidIndex(primaryIndex)) return;
    if (visibilityRatios.keys.any((i) => !_isValidIndex(i))) {
      visibilityRatios = {
        for (final e in visibilityRatios.entries)
          if (_isValidIndex(e.key)) e.key: e.value,
      };
    }

    // Compute which indices are above the play threshold.
    final currentPlayable = <int>{};
    for (final entry in visibilityRatios.entries) {
      if (entry.value >= config.visibilityPlayThreshold) {
        currentPlayable.add(entry.key);
      }
    }

    _qoe.updateVisibility(visibilityRatios);

    // Hysteresis on the primary's visibility: it starts playing at
    // visibilityPlayThreshold and pauses only below
    // visibilityPauseThreshold. A primary without a ratio counts as visible.
    final primaryRatio = visibilityRatios[primaryIndex] ?? 1.0;
    final wasVisible = primaryIndex == _lastPrimaryIndex && _primaryVisible;
    final primaryVisible = primaryRatio >= config.visibilityPlayThreshold
        ? true
        : primaryRatio < config.visibilityPauseThreshold
        ? false
        : wasVisible || primaryIndex != _lastPrimaryIndex;

    // Skip reconciliation if nothing meaningful changed.
    if (primaryIndex == _lastPrimaryIndex &&
        primaryVisible == _primaryVisible &&
        setEquals(_lastPlayableIndices, currentPlayable)) {
      return;
    }
    _primaryVisible = primaryVisible;

    // State changed — update tracking.
    final previousPrimary = _lastPrimaryIndex;
    _lastPrimaryIndex = primaryIndex;
    _primaryIndex.value = primaryIndex;
    _emitAll(_qoe.onPrimary(primaryIndex));
    if (previousPrimary != primaryIndex) {
      _prefetchAhead(primaryIndex, previousPrimary);
    }
    _lastPlayableIndices = currentPlayable;
    // Store reference directly — no Map.of() copy (zero GC pressure).
    _lastVisibilityRatios = visibilityRatios;

    // Resolve any outstanding scroll prediction.
    if (_lastPredictedIndex != null) {
      _emit(
        PredictionEvent(
          predictedIndex: _lastPredictedIndex!,
          confidence: 0.0, // resolved
          actualIndex: primaryIndex,
        ),
      );
      _lastPredictedIndex = null;
      _predictionStableCount = 0;
    }

    // "Latest wins" — bump version so stale reconciliations bail out early.
    _reconciliationVersion++;
    final version = _reconciliationVersion;

    // Serialize reconciliation: wait for previous run to finish, then
    // only run if no newer call has superseded us.
    _enqueue('reconcile', () async {
      if (version == _reconciliationVersion) {
        await _reconcile(primaryIndex, visibilityRatios);
      }
    });
  }

  /// Number of items in the feed, when known.
  ///
  /// Indices outside `0..itemCount-1` are never passed to the source
  /// resolver. The feed widgets keep this up to date through
  /// [onVisibilityChanged].
  int? itemCount;

  bool _isValidIndex(int index) =>
      index >= 0 && (itemCount == null || index < itemCount!);

  /// Whether the primary is visible enough to play (see
  /// [VideoPoolConfig.visibilityPauseThreshold]).
  bool _primaryVisible = true;

  /// Whether playback is suspended by [pauseAll] (background, audio focus
  /// loss, or the app). Reconciliation still prepares entries while
  /// suspended but does not start playback.
  bool _suspended = false;

  /// Whether playback is currently suspended by [pauseAll].
  bool get isSuspended => _suspended;

  /// Pause every playing entry and suspend auto-play until [resumePrimary].
  ///
  /// Used for app backgrounding and audio-focus loss. Scrolling while
  /// suspended still assigns and prepares players, it just does not start
  /// them.
  Future<void> pauseAll() {
    if (_disposed) return Future<void>.value();
    _suspended = true;
    return _enqueue('pauseAll', () async {
      for (final entry in List<PoolEntry>.of(_entries)) {
        final state = entry.lifecycleState;
        if (state != LifecycleState.playing &&
            state != LifecycleState.buffering) {
          continue;
        }
        try {
          await entry.adapter.pause();
        } catch (e, st) {
          _logger.error('pauseAll: pause failed for ${entry.id}', e, st);
        }
        if (_disposed) return;
        _setState(entry, LifecycleState.paused);
      }
    });
  }

  /// Lift a [pauseAll] suspension and resume the primary (most visible)
  /// video from the last known visibility state.
  Future<void> resumePrimary() {
    if (_disposed) return Future<void>.value();
    _suspended = false;
    resumeLastState();
    return _activeReconciliation ?? Future<void>.value();
  }

  /// Run [step] after every previously queued step.
  ///
  /// A failing step is reported as an [ErrorEvent] and never breaks the
  /// chain: the next step always runs. Steps are skipped once the pool is
  /// disposed.
  Future<void> _enqueue(String name, Future<void> Function() step) {
    final previous = _activeReconciliation ?? Future<void>.value();
    final next = previous.then((_) async {
      if (_disposed) return;
      _stepsRunning++;
      try {
        await step();
      } catch (e, st) {
        _logger.error('Pool step "$name" failed', e, st);
        _emit(
          ErrorEvent(
            code: 'STEP_FAILED',
            message: '$name failed: $e',
            fatal: false,
          ),
        );
      } finally {
        _stepsRunning--;
      }
    });
    _activeReconciliation = next;
    return next;
  }

  /// Set [entry]'s lifecycle state unless the pool or entry is gone.
  void _setState(PoolEntry entry, LifecycleState state) {
    if (_disposed || !_entries.contains(entry)) return;
    final from = entry.lifecycleState;
    if (from == state) return;
    entry.lifecycleNotifier.value = state;
    _emit(
      LifecycleEvent(
        entryId: entry.id,
        index: entry.assignedIndex ?? -1,
        fromState: from,
        toState: state,
      ),
    );
  }

  /// Report a failure for [index] and put [entry] into the error state.
  void _fail(PoolEntry entry, int index, String code, Object error) {
    _emit(
      ErrorEvent(
        code: code,
        message: 'Index $index (entry ${entry.id}): $error',
        fatal: false,
      ),
    );
    if (entry.assignedIndex == index) _setState(entry, LifecycleState.error);
  }

  /// Called by scroll widgets with current scroll metrics for prediction.
  ///
  /// Runs the predictive scroll engine to estimate where the scroll will
  /// land. When confidence is high enough (>= 0.7) and a [FilePreloadManager]
  /// is available, triggers a disk prefetch for the predicted target video.
  ///
  /// Call it once per fling, when the finger lifts, with the release
  /// [velocity] (pixels/second, positive towards higher indices). Set
  /// [paged] for page-snapping views such as `PageView`. `VideoFeedView`
  /// and `VideoListView` do this for you.
  void onScrollUpdate({
    required double position,
    required double velocity,
    required double itemExtent,
    required int itemCount,
    bool paged = false,
  }) {
    if (_disposed) return;

    final prediction = _scrollEngine.predict(
      position: position,
      velocity: velocity,
      itemExtent: itemExtent,
      itemCount: itemCount,
      paged: paged,
    );

    if (prediction == null) {
      _lastPredictedIndex = null;
      _predictionStableCount = 0;
      return;
    }

    // Target stabilization: if prediction only changed by +/-1, don't
    // re-trigger after the first emission.
    if (_lastPredictedIndex != null &&
        (prediction.targetIndex - _lastPredictedIndex!).abs() <= 1 &&
        _predictionStableCount > 0) {
      return;
    }

    _lastPredictedIndex = prediction.targetIndex;
    _predictionStableCount++;

    _emit(
      PredictionEvent(
        predictedIndex: prediction.targetIndex,
        confidence: prediction.confidence,
      ),
    );

    // Budget allocation based on confidence.
    if (prediction.confidence >= 0.7) {
      // High confidence: trigger prefetch for target (disk cache only, no
      // decoder allocation).
      final source = _resolve(prediction.targetIndex);
      final manager = _filePreloadManager;
      if (source != null && manager != null) {
        unawaited(
          manager.prefetch(source).catchError((Object e, StackTrace st) {
            _logger.error('Predictive prefetch failed', e, st);
            return null;
          }),
        );
      }
    }
    // Low confidence: don't do anything extra, normal adjacent preload
    // handles it.
  }

  /// Internal reconciliation — the heart of the pool.
  ///
  /// 1. Compute effective limits from device conditions.
  /// 2. Delegate to the orchestrator/policy for a plan.
  /// 3. Execute: release, preload, play, pause.
  Future<void> _reconcile(int primaryIndex, Map<int, double> ratios) async {
    if (_disposed) return;

    // Step 1: Compute effective limits.
    final limits = _orchestrator.computeEffectiveLimits(
      config: config,
      thermalLevel: _thermalLevel,
      memoryPressure: _memoryPressure,
      bandwidthEstimate: _bandwidthEstimator.estimatedBytesPerSec,
    );

    // Step 2: Determine currently active slot indices.
    final currentlyActive = <int>{};
    for (final entry in _entries) {
      if (entry.assignedIndex != null) {
        currentlyActive.add(entry.assignedIndex!);
      }
    }

    // Step 3: Get reconciliation plan from the orchestrator.
    final plan = _orchestrator.reconcile(
      primaryIndex: primaryIndex,
      visibilityRatios: ratios,
      effectiveMaxConcurrent: limits.maxConcurrent,
      effectivePreloadCount: limits.preloadCount,
      currentlyActive: currentlyActive,
    );

    _emit(
      ReconcileEvent(
        primaryIndex: primaryIndex,
        playCount: plan.toPlay.length,
        preloadCount: plan.toPreload.length,
        pauseCount: plan.toPause.length,
        releaseCount: plan.toRelease.length,
      ),
    );

    // Step 4: Execute the plan. Every slot is handled on its own: one
    // failing adapter marks only its entry as errored.

    // 4a: Release entries that are no longer needed.
    for (final index in plan.toRelease) {
      if (_disposed) return;
      final entry = _getEntryForIndex(index);
      if (entry != null) await _releaseEntry(entry);
    }

    // Any neighbour preparation from an earlier step is now stale.
    final token = _preloadToken = Object();

    // 4b: Demote previously playing entries that are now only preloaded,
    // before the primary starts, so two videos never play at once.
    for (final index in plan.toPreload) {
      if (_disposed) return;
      final entry = _getEntryForIndex(index);
      if (entry != null && entry.lifecycleState == LifecycleState.playing) {
        await _demote(entry);
      }
    }

    // 4c: Play the primary index first — it must not wait for neighbours.
    for (final index in plan.toPlay) {
      if (_disposed) return;
      await _playIndex(index);
    }

    // 4d: Pause visible-but-not-primary slots.
    for (final index in plan.toPause) {
      if (_disposed) return;
      final entry = _getEntryForIndex(index);
      if (entry == null) continue;
      _setState(entry, LifecycleState.paused);
      try {
        await entry.adapter.pause();
      } catch (e, st) {
        _logger.error('Pause failed for index $index', e, st);
      }
    }

    if (_disposed) return;
    // Notify widgets that reconciliation is complete so they can rebuild
    // and pick up newly assigned entries.
    reconciliationNotifier.value++;

    // 4e: Prepare neighbours in the background. A newer step replaces
    // [_preloadToken], which stops this loop before its next neighbour.
    final neighbours = plan.toPreload.toList(growable: false);
    if (neighbours.isNotEmpty) {
      unawaited(_preloadNeighbours(neighbours, token));
    }
  }

  /// Token of the current background neighbour preparation.
  Object? _preloadToken;

  /// Whether background preparation for [token] should continue.
  bool _preloadCurrent(Object token) =>
      !_disposed && identical(token, _preloadToken);

  Future<void> _preloadNeighbours(List<int> indices, Object token) async {
    for (final index in indices) {
      if (!_preloadCurrent(token)) return;
      try {
        await _preloadIndex(index, token);
      } catch (e, st) {
        _logger.error('Background preload failed for index $index', e, st);
      }
    }
    if (_preloadCurrent(token)) reconciliationNotifier.value++;
  }

  /// Pause an entry that was playing but is now only a preloaded neighbour.
  Future<void> _demote(PoolEntry entry) async {
    _logger.debug('Pausing preloaded entry ${entry.id} (was playing)');
    try {
      await entry.adapter.setVolume(0);
      await entry.adapter.pause();
    } catch (e, st) {
      _logger.error('Pause preloaded entry failed for ${entry.id}', e, st);
    }
    _setState(entry, LifecycleState.paused);
  }

  /// Assign and prepare an entry for [index] without playing it.
  ///
  /// Stops early when [token] is superseded by a newer step.
  Future<void> _preloadIndex(int index, Object token) async {
    final existingEntry = _getEntryForIndex(index);
    if (existingEntry != null) {
      // Already assigned — cache hit.
      _cacheHits++;
      if (existingEntry.lifecycleState == LifecycleState.playing) {
        await _demote(existingEntry);
      }
      return;
    }
    final source = _resolve(index);
    if (source == null) return;

    final idleEntry = _findIdleEntry();
    if (idleEntry == null) {
      _logger.warning('No idle entry available for preload of index $index');
      return;
    }
    // A source with a known resolution may need more memory than the idle
    // player currently holds; skip the preload if that breaks the budget.
    final needed =
        (source.estimatedMemoryBytes ?? 0) -
        idleEntry.adapter.estimatedMemoryBytes;
    if (needed > 0 && _memoryManager.wouldExceedBudget(needed)) {
      _logger.info('Skipping preload of $index: memory budget');
      return;
    }
    _cacheMisses++;
    if (!await _assignEntry(idleEntry, index, source)) return;
    if (!_preloadCurrent(token) || idleEntry.assignedIndex != index) return;
    _setState(idleEntry, LifecycleState.preparing);
    try {
      await _prepare(idleEntry);
      if (_disposed) return;
      if (idleEntry.assignedIndex == index &&
          idleEntry.lifecycleState == LifecycleState.preparing) {
        _setState(idleEntry, LifecycleState.ready);
      }
    } catch (e, st) {
      _logger.error('Preload failed for index $index', e, st);
      _fail(
        idleEntry,
        index,
        e is TimeoutException ? 'PREPARE_TIMEOUT' : 'PREPARE_FAILED',
        e,
      );
    }
  }

  /// Make sure [index] has a prepared entry and start playback.
  Future<void> _playIndex(int index) async {
    var entry = _getEntryForIndex(index);
    if (entry != null) {
      _cacheHits++;
      if (entry.lifecycleState == LifecycleState.error) return;
    } else {
      final source = _resolve(index);
      if (source == null) return;
      entry = _findIdleEntry();
      if (entry == null) {
        _logger.warning('No idle entry available for play of index $index');
        return;
      }
      _cacheMisses++;
      if (!await _assignEntry(entry, index, source)) return;
      if (_disposed || entry.assignedIndex != index) return;
      _setState(entry, LifecycleState.preparing);
      try {
        await _prepare(entry);
      } catch (e, st) {
        _logger.error('Prepare failed for index $index', e, st);
        _fail(
          entry,
          index,
          e is TimeoutException ? 'PREPARE_TIMEOUT' : 'PREPARE_FAILED',
          e,
        );
        return;
      }
      if (_disposed || entry.assignedIndex != index) return;
    }
    if (_suspended || !_primaryVisible) {
      // Suspended (background / focus loss) or scrolled mostly out of
      // view: keep the frame, don't play.
      if (entry.lifecycleState == LifecycleState.playing ||
          entry.lifecycleState == LifecycleState.buffering) {
        try {
          await entry.adapter.pause();
        } catch (e, st) {
          _logger.error('Pause failed for index $index', e, st);
        }
        _setState(entry, LifecycleState.paused);
        return;
      }
      if (entry.lifecycleState == LifecycleState.preparing) {
        _setState(entry, LifecycleState.ready);
      }
      return;
    }
    _setState(entry, LifecycleState.playing);
    try {
      // Restore full volume before playing. A cached/reused entry may have
      // been muted earlier — either when it was demoted to a preload slot
      // or released. Without this, scrolling back to an already-loaded
      // video would replay it silently.
      await entry.adapter.setVolume(_volumeFor(index));
      if (_disposed) return;
      await entry.adapter.play();
    } catch (e, st) {
      _logger.error('Play failed for index $index', e, st);
      _fail(entry, index, 'PLAY_FAILED', e);
    }
  }

  /// Prepare [entry], failing with a [TimeoutException] after
  /// [VideoPoolConfig.preloadTimeout].
  Future<void> _prepare(PoolEntry entry) =>
      entry.adapter.prepare().timeout(config.preloadTimeout);

  /// Resolve [index] to a source, treating resolver exceptions as "no
  /// source" (reported as an [ErrorEvent]).
  VideoSource? _resolve(int index) {
    if (!_isValidIndex(index)) return null;
    try {
      return sourceResolver(index);
    } catch (e, st) {
      _logger.error('sourceResolver threw for index $index', e, st);
      _emit(
        ErrorEvent(
          code: 'RESOLVER_FAILED',
          message: 'sourceResolver($index) threw: $e',
          fatal: false,
        ),
      );
      return null;
    }
  }

  /// Release a player from its current assignment back to the idle pool.
  ///
  /// The adapter is NOT disposed — it remains available for reuse.
  Future<void> _releaseEntry(PoolEntry entry) async {
    _logger.debug(
      'Releasing entry ${entry.id} from index ${entry.assignedIndex}',
    );

    // Unlock cache key before releasing.
    if (_filePreloadManager != null && entry.currentSource != null) {
      _filePreloadManager.unlockKey(entry.currentSource!.cacheKey);
    }

    try {
      // Set volume to 0 first to prevent audio bleed during async pause.
      await entry.adapter.setVolume(0);
      await entry.adapter.pause();
    } catch (e, st) {
      _logger.error('Pause during release failed for entry ${entry.id}', e, st);
    }
    if (_disposed || !_entries.contains(entry)) return;
    _unwatchAdapter(entry);
    entry.release();
  }

  /// Assign an idle entry to a new video index via [PlayerAdapter.swapSource].
  ///
  /// Returns `false` when the swap failed; the entry then stays assigned to
  /// [index] in the [LifecycleState.error] state so the UI can offer a retry.
  Future<bool> _assignEntry(
    PoolEntry entry,
    int index,
    VideoSource source,
  ) async {
    _logger.debug('Assigning entry ${entry.id} to index $index');
    final fromIndex = entry.lastAssignedIndex ?? -1;

    // Play through the cache proxy when a disk cache is configured: cached
    // bytes come from disk, the rest streams from the origin and is cached
    // while it plays. Returns null on web and for DASH/non-network sources,
    // which then play from their original URL.
    var effectiveSource = source;
    var warmStart = false;
    final manager = _filePreloadManager;
    // Claim the entry before the first await so a concurrent step cannot
    // pick the same idle entry.
    entry.assignTo(index, source);
    _watchAdapter(entry);
    if (manager != null) {
      warmStart = manager.isCached(source.cacheKey);
      final playSource = await _renditionFor(manager, source) ?? source;
      if (_disposed) return false;
      final proxied = await manager.playbackUrlFor(playSource);
      if (_disposed) return false;
      if (proxied != null) {
        effectiveSource = playSource.copyWith(url: proxied, headers: const {});
        manager.lockKey(source.cacheKey);
        _logger.debug('Index $index plays through cache proxy: $proxied');
      }
    }

    try {
      final sw = Stopwatch()..start();
      await entry.adapter.swapSource(effectiveSource);
      sw.stop();
      if (_disposed) return false;
      _swapCount++;
      await _applyPlaybackConfig(entry, index);
      if (_disposed) return false;
      _emit(
        SwapEvent(
          entryId: entry.id,
          fromIndex: fromIndex,
          toIndex: index,
          durationMs: sw.elapsedMilliseconds,
          isWarmStart: warmStart,
        ),
      );
      return true;
    } catch (e, st) {
      _logger.error('swapSource failed for entry ${entry.id}', e, st);
      _emit(
        ErrorEvent(
          code: 'SWAP_FAILED',
          message: 'swapSource failed for entry ${entry.id}: $e',
          fatal: false,
        ),
      );
      if (!_disposed && entry.assignedIndex == index) {
        _setState(entry, LifecycleState.error);
      }
      return false;
    }
  }

  /// Adapter state listeners, keyed by entry id.
  final Map<int, ({ValueNotifier<PlayerState> notifier, VoidCallback listener})>
  _adapterWatches = {};

  /// Mirror runtime adapter state (errors, stalls) into the entry's
  /// lifecycle so the UI can show an error or a buffering indicator.
  void _watchAdapter(PoolEntry entry) {
    _unwatchAdapter(entry);
    final ValueNotifier<PlayerState> notifier;
    try {
      notifier = entry.adapter.stateNotifier;
    } catch (_) {
      return;
    }
    void listener() => _onAdapterState(entry, notifier.value);
    notifier.addListener(listener);
    _adapterWatches[entry.id] = (notifier: notifier, listener: listener);
  }

  void _unwatchAdapter(PoolEntry entry) {
    final watch = _adapterWatches.remove(entry.id);
    if (watch == null) return;
    try {
      watch.notifier.removeListener(watch.listener);
    } catch (_) {
      // Adapter already disposed its notifier.
    }
  }

  void _onAdapterState(PoolEntry entry, PlayerState state) {
    if (_disposed || entry.isIdle || !_entries.contains(entry)) return;
    final index = entry.assignedIndex!;
    final current = entry.lifecycleState;
    if (index == _lastPrimaryIndex) _emitAll(_qoe.onPhase(index, state.phase));
    switch (state.phase) {
      case PlaybackPhase.error:
        if (current != LifecycleState.error) {
          _logger.error(
            'Adapter error for index $index: ${state.errorMessage}',
          );
          _fail(
            entry,
            index,
            'PLAYBACK_ERROR',
            state.errorMessage ?? 'unknown playback error',
          );
        }
      case PlaybackPhase.buffering:
        if (current == LifecycleState.playing) {
          _setState(entry, LifecycleState.buffering);
        }
      case PlaybackPhase.playing:
        if (current == LifecycleState.buffering) {
          _setState(entry, LifecycleState.playing);
        }
      case PlaybackPhase.ready:
        if (current == LifecycleState.preparing) {
          _setState(entry, LifecycleState.ready);
        }
      case PlaybackPhase.paused:
        if (current == LifecycleState.buffering) {
          _setState(entry, LifecycleState.paused);
        }
      case PlaybackPhase.idle:
      case PlaybackPhase.preparing:
      case PlaybackPhase.disposed:
        break;
    }
  }

  /// Retry the video at [index] after an error: the entry is reset and the
  /// slot is reconciled again from the last visibility state.
  Future<void> retry(int index) {
    if (_disposed) return Future<void>.value();
    final step = _enqueue('retry', () async {
      final entry = _getEntryForIndex(index);
      if (entry != null) await _releaseEntry(entry);
    });
    if (_lastPrimaryIndex >= 0) {
      resumeLastState();
    } else {
      onVisibilityChanged(primaryIndex: index, visibilityRatios: {index: 1.0});
    }
    return _activeReconciliation ?? step;
  }

  // ─────────────────────────── Playback config ───────────────────────────

  /// Per-index overrides registered by [VideoCard.playbackConfig].
  final Map<int, PlaybackConfig> _playbackOverrides = {};

  bool _muted = false;

  /// Whether all players are muted by [setMuted].
  bool get isMuted => _muted;

  /// The playback configuration in effect for [index]: a card-level
  /// override when one is registered, else
  /// [VideoPoolConfig.defaultPlaybackConfig].
  PlaybackConfig playbackConfigFor(int index) =>
      _playbackOverrides[index] ?? config.defaultPlaybackConfig;

  /// Register (or clear, with `null`) a playback configuration override for
  /// [index]. Applied immediately when that index already has a player.
  void setPlaybackConfig(int index, PlaybackConfig? playbackConfig) {
    if (_disposed) return;
    final previous = _playbackOverrides[index];
    if (playbackConfig == null) {
      if (_playbackOverrides.remove(index) == null) return;
    } else {
      if (previous == playbackConfig) return;
      _playbackOverrides[index] = playbackConfig;
    }
    final entry = _getEntryForIndex(index);
    if (entry != null) {
      _enqueue('applyPlaybackConfig', () => _applyPlaybackConfig(entry, index));
    }
  }

  /// Mute or unmute every player. Overrides [PlaybackConfig.volume] while
  /// muted; the configured volume returns on unmute.
  Future<void> setMuted(bool muted) {
    if (_disposed || _muted == muted) return Future<void>.value();
    _muted = muted;
    return _enqueue('setMuted', () async {
      for (final entry in List<PoolEntry>.of(_entries)) {
        final index = entry.assignedIndex;
        if (index == null) continue;
        final state = entry.lifecycleState;
        if (state != LifecycleState.playing &&
            state != LifecycleState.buffering) {
          continue;
        }
        try {
          await entry.adapter.setVolume(_volumeFor(index));
        } catch (e, st) {
          _logger.error('setVolume failed for ${entry.id}', e, st);
        }
      }
    });
  }

  double _volumeFor(int index) {
    final cfg = playbackConfigFor(index);
    return (_muted || cfg.mute) ? 0.0 : cfg.volume;
  }

  /// Apply looping and speed (and, when playing, volume) for [index].
  Future<void> _applyPlaybackConfig(PoolEntry entry, int index) async {
    if (_disposed || entry.assignedIndex != index) return;
    final cfg = playbackConfigFor(index);
    try {
      await entry.adapter.setLooping(cfg.loop);
      await entry.adapter.setSpeed(cfg.speed);
      final state = entry.lifecycleState;
      if (state == LifecycleState.playing ||
          state == LifecycleState.buffering) {
        await entry.adapter.setVolume(_volumeFor(index));
      }
    } catch (e, st) {
      _logger.error('Applying playback config failed for $index', e, st);
    }
  }

  /// Get the [PoolEntry] assigned to a specific [index], if any.
  PoolEntry? getEntryForIndex(int index) => _getEntryForIndex(index);

  /// Re-emit the last known visibility state.
  ///
  /// Useful when the app returns from background — the last playing video
  /// will be resumed without requiring a scroll event.
  ///
  /// Resets threshold state to force reconciliation even if the visibility
  /// hasn't changed since the last call.
  void resumeLastState() {
    if (_disposed || _lastPrimaryIndex < 0) return;
    final primary = _lastPrimaryIndex;
    final ratios = _lastVisibilityRatios;
    // Reset threshold state so onVisibilityChanged won't skip this call.
    _lastPlayableIndices = {};
    _lastPrimaryIndex = -1;
    onVisibilityChanged(primaryIndex: primary, visibilityRatios: ratios);
  }

  /// Toggle play/pause for the video at [index].
  ///
  /// This goes through the pool (not directly mutating the entry) so that
  /// internal state tracking remains consistent.
  Future<void> togglePlayPause(int index) async {
    if (_disposed) return;
    final entry = _getEntryForIndex(index);
    if (entry == null) return;

    final state = entry.lifecycleState;
    if (state == LifecycleState.playing) {
      try {
        await entry.adapter.pause();
        _setState(entry, LifecycleState.paused);
      } catch (e, st) {
        _logger.error('Pause failed for index $index', e, st);
      }
    } else if (state == LifecycleState.paused ||
        state == LifecycleState.ready) {
      try {
        // Restore the configured volume in case this entry was muted while
        // paused.
        await entry.adapter.setVolume(_volumeFor(index));
        await entry.adapter.play();
        _setState(entry, LifecycleState.playing);
      } catch (e, st) {
        _logger.error('Play failed for index $index', e, st);
        _fail(entry, index, 'PLAY_FAILED', e);
      }
    }
  }

  PoolEntry? _getEntryForIndex(int index) {
    for (final entry in _entries) {
      if (entry.isAssignedTo(index)) return entry;
    }
    return null;
  }

  /// Find an idle (unassigned) entry. Returns null if all are busy.
  PoolEntry? _findIdleEntry() {
    for (final entry in _entries) {
      if (entry.isIdle) return entry;
    }
    return null;
  }

  /// Handles token events from the shared [DecoderBudget].
  void _onTokenEvent(TokenEvent event) {
    if (_disposed) return;
    // Forward token events to the pool's event stream.
    _emit(event);
    if (event is TokenRevokedEvent && event.poolId == _poolId) {
      _grantedTokens = (_grantedTokens - event.revokedCount).clamp(0, 10);
      _enqueue('tokenRevoked', _shrinkToGrantedTokens);
    }
  }

  /// Dispose entries until no more adapters exist than decoder tokens are
  /// granted. Idle entries go first, then the one farthest from the primary;
  /// the primary itself is never disposed and one entry always survives.
  Future<void> _shrinkToGrantedTokens() async {
    while (_entries.length > _grantedTokens && _entries.length > 1) {
      if (_disposed) return;
      final victim = _farthestEntry();
      if (victim == null) return;
      _logger.info('Decoder token revoked: disposing entry ${victim.id}');
      if (victim.currentSource != null) {
        _filePreloadManager?.unlockKey(victim.currentSource!.cacheKey);
      }
      _unwatchAdapter(victim);
      _entries.remove(victim);
      _memoryManager.untrack(victim.id);
      try {
        await victim.adapter.dispose();
      } catch (e, st) {
        _logger.error('Dispose after revoke failed for ${victim.id}', e, st);
      }
      victim.disposeNotifier();
      _disposeCount++;
    }
    if (!_disposed) reconciliationNotifier.value++;
  }

  PoolEntry? _farthestEntry() {
    PoolEntry? best;
    var bestScore = -1;
    for (final entry in _entries) {
      final index = entry.assignedIndex;
      if (index != null && index == _lastPrimaryIndex) continue;
      final score = index == null
          ? 1 <<
                30 // idle entries are the cheapest to drop
          : (index - _lastPrimaryIndex).abs();
      if (score > bestScore) {
        bestScore = score;
        best = entry;
      }
    }
    return best;
  }

  /// Get current pool statistics.
  PoolStatistics get statistics {
    var active = 0;
    var idle = 0;
    for (final entry in _entries) {
      if (entry.isIdle) {
        idle++;
      } else {
        active++;
      }
    }
    return PoolStatistics(
      totalCreated: _totalCreated,
      currentActive: active,
      currentIdle: idle,
      swapCount: _swapCount,
      disposeCount: _disposeCount,
      cacheHits: _cacheHits,
      cacheMisses: _cacheMisses,
      estimatedMemoryBytes: _memoryManager.currentUsageBytes,
    );
  }

  /// Handle device status changes (thermal + memory).
  ///
  /// Updates internal state and triggers emergency flush if needed.
  void onDeviceStatusChanged({
    required ThermalLevel thermalLevel,
    required MemoryPressureLevel memoryPressure,
  }) {
    if (_disposed) return;
    final changed =
        !_hasDeviceStatus ||
        thermalLevel != _thermalLevel ||
        memoryPressure != _memoryPressure;
    // Native monitors report every couple of seconds; only a change is
    // reported as a ThrottleEvent. Repeats still let the pool recover
    // entries (e.g. after the decoder budget grows back) and run a terminal
    // flush that was deferred during warm-up.
    _hasDeviceStatus = true;
    _thermalLevel = thermalLevel;
    _memoryPressure = memoryPressure;
    if (memoryPressure != MemoryPressureLevel.terminal) {
      _terminalFlushed = false;
    }

    if (changed) {
      _emit(
        ThrottleEvent(
          thermalLevel: thermalLevel,
          memoryPressure: memoryPressure,
          effectiveMaxConcurrent: _orchestrator
              .computeEffectiveLimits(
                config: config,
                thermalLevel: thermalLevel,
                memoryPressure: memoryPressure,
              )
              .maxConcurrent,
        ),
      );
    }

    _memoryManager.scaleBudget(memoryPressure);
    if (_memoryManager.wouldExceedBudget(0)) {
      _enqueue('enforceMemoryBudget', _enforceMemoryBudget);
    }

    if (memoryPressure == MemoryPressureLevel.terminal && !_terminalFlushed) {
      // Don't flush within the first 5 seconds of pool creation.
      // Some devices (e.g. MIUI on Redmi) aggressively report terminal
      // memory pressure on launch, which would destroy all entries before
      // any video starts playing.
      if (_warmupWatch.elapsedMilliseconds < 5000) {
        _logger.warning('Ignoring terminal pressure during pool warmup');
        return;
      }
      // Serialize emergency flush through the reconciliation chain to
      // prevent concurrent modification of entries.
      _terminalFlushed = true;
      _enqueue('emergencyFlush', _emergencyFlush);
    }

    // When pressure drops from terminal/critical to normal/warning,
    // attempt to recover disposed entries back to maxConcurrent.
    if (_memoryPressure == MemoryPressureLevel.normal ||
        _memoryPressure == MemoryPressureLevel.warning) {
      _tryRecoverEntries();
    }

    if (changed) {
      _logger.info(
        'Device status: thermal=$thermalLevel, memory=$memoryPressure',
      );
    }
  }

  /// Dispose idle players until the estimated memory use fits the
  /// (pressure-scaled) [VideoPoolConfig.memoryBudgetBytes]. Assigned
  /// players and the last remaining player are kept.
  Future<void> _enforceMemoryBudget() async {
    final excess =
        _memoryManager.currentUsageBytes - _memoryManager.effectiveBudgetBytes;
    if (excess <= 0) return;
    final candidates = _memoryManager.getEvictionCandidates(excess);
    var disposed = 0;
    for (final entry in candidates) {
      if (_disposed || _entries.length <= 1) break;
      if (!entry.isIdle || !_entries.contains(entry)) continue;
      _entries.remove(entry);
      _memoryManager.untrack(entry.id);
      _unwatchAdapter(entry);
      try {
        await entry.adapter.dispose();
      } catch (e, st) {
        _logger.error('Budget dispose failed for ${entry.id}', e, st);
      }
      entry.disposeNotifier();
      _disposeCount++;
      disposed++;
    }
    if (disposed > 0) {
      _logger.info('Memory budget: disposed $disposed idle player(s)');
      if (_decoderBudget != null) {
        _decoderBudget.releaseTokens(_poolId, disposed);
        _grantedTokens = (_grantedTokens - disposed).clamp(0, 10);
      }
    }
  }

  /// Memory estimate for one more player.
  int get _perPlayerEstimate {
    if (_entries.isEmpty) return 1920 * 1080 * 4 * 3;
    return _memoryManager.currentUsageBytes ~/ _entries.length;
  }

  /// Attempt to recover pool entries after emergency flush.
  ///
  /// Creates new adapters to fill the pool back to [config.maxConcurrent]
  /// when memory pressure has subsided.
  void _tryRecoverEntries() {
    final desired = config.maxConcurrent.clamp(1, 10);
    final budget = _decoderBudget;
    if (budget != null && _grantedTokens < desired) {
      // Ask the shared budget for the tokens given up earlier; recovery
      // never creates more adapters than tokens are granted.
      _grantedTokens += budget.requestTokens(_poolId, desired - _grantedTokens);
    }
    final target = budget == null ? desired : _grantedTokens;
    final toRecover = target - _entries.length;
    if (toRecover <= 0) return;

    _logger.info('Recovering $toRecover pool entries after pressure relief');

    for (var i = 0; i < toRecover; i++) {
      // Never recover past the memory budget.
      if (_entries.isNotEmpty &&
          _memoryManager.wouldExceedBudget(_perPlayerEstimate)) {
        _logger.info('Recovery stopped at the memory budget');
        break;
      }
      final id = _nextEntryId++;
      final adapter = _adapterFactory(id);
      final entry = PoolEntry(id: id, adapter: adapter);
      _entries.add(entry);
      _memoryManager.track(entry);
      _totalCreated++;
    }

    _logger.info('Recovery complete. Pool now has ${_entries.length} entries');

    // Re-reconcile with the last known visibility state so that
    // recovered entries are immediately put to use.
    // Reset threshold state to force reconciliation.
    if (_lastPrimaryIndex >= 0) {
      final primary = _lastPrimaryIndex;
      final ratios = _lastVisibilityRatios;
      _lastPlayableIndices = {};
      _lastPrimaryIndex = -1;
      onVisibilityChanged(primaryIndex: primary, visibilityRatios: ratios);
    }
  }

  /// Emergency flush — dispose all except the primary player.
  ///
  /// Always keeps at least one entry alive to prevent the pool from
  /// becoming permanently empty (which would make the app appear dead).
  Future<void> _emergencyFlush() async {
    _logger.warning('Emergency flush triggered!');

    // Find the primary entry (the one currently playing).
    PoolEntry? primary;
    for (final entry in _entries) {
      if (entry.lifecycleState == LifecycleState.playing) {
        primary = entry;
        break;
      }
    }

    // If nothing is playing, keep the first entry alive so the pool
    // is never left completely empty.
    if (primary == null && _entries.isNotEmpty) {
      primary = _entries.first;
    }

    _logger.warning('Emergency flush! Keeping entry ${primary?.id}');

    final toEvict = _memoryManager.emergencyFlush(primary?.id);
    // Collect entries to remove (avoid modifying list while iterating).
    final toRemove = <PoolEntry>[];
    for (final entry in toEvict) {
      // Never dispose the kept entry.
      if (entry.id == primary?.id) continue;
      _logger.debug('Emergency disposing entry ${entry.id}');
      entry.lifecycleNotifier.value = LifecycleState.disposed;
      try {
        await entry.adapter.dispose();
      } catch (e, st) {
        _logger.error('Emergency dispose failed for entry ${entry.id}', e, st);
      }
      _unwatchAdapter(entry);
      entry.disposeNotifier();
      _memoryManager.untrack(entry.id);
      toRemove.add(entry);
      _disposeCount++;
    }
    for (final entry in toRemove) {
      _entries.remove(entry);
    }

    // Release tokens for disposed entries back to the shared budget.
    if (_decoderBudget != null && toRemove.isNotEmpty) {
      _decoderBudget.releaseTokens(_poolId, toRemove.length);
      _grantedTokens = (_grantedTokens - toRemove.length).clamp(
        0,
        _grantedTokens,
      );
    }

    _emit(
      EmergencyFlushEvent(
        survivorEntryId: primary?.id,
        disposedCount: toRemove.length,
      ),
    );

    _logger.warning(
      'Emergency flush complete. Remaining entries: ${_entries.length}',
    );
  }

  /// Dispose all entries and shut down the pool.
  ///
  /// After calling this, the pool cannot be used again.
  ///
  /// Waits (up to [disposeStepTimeout]) for an in-flight step to observe
  /// the disposal and unwind before adapters and notifiers are torn down,
  /// so no step touches a disposed adapter or notifier.
  ///
  /// The [FilePreloadManager] given to the pool is disposed too unless
  /// [disposeFilePreloadManager] is false (e.g. when a new pool takes it
  /// over).
  Future<void> dispose({bool disposeFilePreloadManager = true}) async {
    if (_disposed) return;
    _disposed = true;

    final inFlight = _activeReconciliation;
    if (inFlight != null && _stepsRunning > 0) {
      try {
        await inFlight.timeout(disposeStepTimeout);
      } catch (_) {
        // A hung adapter call must not block shutdown forever.
      }
    }

    // Cancel token subscription before releasing tokens, to prevent
    // the listener from trying to emit through the closing event controller.
    await _tokenSubscription?.cancel();
    await _cacheSubscription?.cancel();

    // Release all tokens back to the shared budget.
    if (_decoderBudget != null && _grantedTokens > 0) {
      _decoderBudget.releaseTokens(_poolId, _grantedTokens);
      _grantedTokens = 0;
    }

    await _eventController.close();

    _logger.info('Disposing pool with ${_entries.length} entries');
    reconciliationNotifier.dispose();
    _primaryIndex.dispose();

    // Copy to avoid concurrent modification if emergency flush already removed some.
    final remaining = List<PoolEntry>.of(_entries);
    _entries.clear();

    for (final entry in remaining) {
      try {
        if (entry.currentSource != null) {
          _filePreloadManager?.unlockKey(entry.currentSource!.cacheKey);
        }
        await entry.adapter.dispose();
        _memoryManager.untrack(entry.id);
        _disposeCount++;
      } catch (e, st) {
        _logger.error('Dispose failed for entry ${entry.id}', e, st);
      }
      _unwatchAdapter(entry);
      entry.disposeNotifier();
    }

    if (disposeFilePreloadManager) {
      await _filePreloadManager?.dispose();
    }

    _logger.info('Pool disposed');
  }
}
