package com.videopool

import android.content.ComponentCallbacks2

/// Turns Android memory signals into the pool's memory-pressure level
/// (0 = normal, 1 = warning, 2 = critical, 3 = terminal).
///
/// Only the `TRIM_MEMORY_RUNNING_*` levels describe pressure on a running,
/// foreground app. `TRIM_MEMORY_UI_HIDDEN` and the background levels only
/// mean "your UI is gone / you are cached" and set [isBackgrounded] instead;
/// treating them as pressure used to drop the pool to one player for the
/// rest of the session after the first trip to the background.
///
/// Pressure is not sticky: when no new signal arrives for [decayMs] the
/// level returns to normal. API 34+ no longer delivers `RUNNING_*` levels,
/// so [DeviceMonitor] also feeds periodic `ActivityManager.MemoryInfo`
/// samples through [onMemorySample].
class MemoryPressureTracker(
    private val clock: () -> Long = { System.currentTimeMillis() },
    private val decayMs: Long = 30_000L,
) {
    private var level = 0
    private var lastSignalAt = 0L

    /// Whether the app's UI is hidden (set by UI_HIDDEN / background trims).
    var isBackgrounded = false
        private set

    /// Current pressure level, decayed to normal after [decayMs] of quiet.
    val currentLevel: Int
        get() {
            if (level > 0 && clock() - lastSignalAt >= decayMs) level = 0
            return level
        }

    @Suppress("DEPRECATION")
    fun onTrimMemory(trimLevel: Int) {
        when (trimLevel) {
            ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE -> raise(1)
            ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW -> raise(2)
            ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL -> raise(2)
            else -> {
                // UI_HIDDEN, BACKGROUND, MODERATE, COMPLETE: not foreground
                // pressure — the process is just hidden or cached.
                if (trimLevel >= ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN) {
                    isBackgrounded = true
                }
            }
        }
    }

    /// `onLowMemory()` — the system is about to kill background processes.
    fun onLowMemory() = raise(3)

    /// A periodic `ActivityManager.MemoryInfo` sample.
    fun onMemorySample(lowMemory: Boolean) {
        if (lowMemory) raise(2)
    }

    /// The UI is visible again.
    fun onForeground() {
        isBackgrounded = false
    }

    private fun raise(newLevel: Int) {
        val current = currentLevel
        level = if (newLevel > current) newLevel else current
        lastSignalAt = clock()
    }
}
