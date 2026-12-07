package com.videopool

import android.content.ComponentCallbacks2
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@Suppress("DEPRECATION")
class MemoryPressureTrackerTest {
    private var now = 0L
    private val tracker = MemoryPressureTracker(clock = { now }, decayMs = 30_000L)

    @Test
    fun uiHiddenIsNotMemoryPressure() {
        tracker.onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN)
        assertEquals(0, tracker.currentLevel)
        assertTrue(tracker.isBackgrounded)
        tracker.onForeground()
        assertFalse(tracker.isBackgrounded)
    }

    @Test
    fun backgroundLevelsAreNotMemoryPressure() {
        tracker.onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_BACKGROUND)
        tracker.onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_COMPLETE)
        assertEquals(0, tracker.currentLevel)
        assertTrue(tracker.isBackgrounded)
    }

    @Test
    fun runningCriticalIsCriticalAndDecaysAfterQuietPeriod() {
        tracker.onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL)
        assertEquals(2, tracker.currentLevel)
        now += 29_999L
        assertEquals(2, tracker.currentLevel)
        now += 1L
        assertEquals(0, tracker.currentLevel)
    }

    @Test
    fun newSignalRestartsTheQuietPeriod() {
        tracker.onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE)
        assertEquals(1, tracker.currentLevel)
        now += 20_000L
        tracker.onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW)
        assertEquals(2, tracker.currentLevel)
        now += 20_000L
        assertEquals(2, tracker.currentLevel)
        now += 10_000L
        assertEquals(0, tracker.currentLevel)
    }

    @Test
    fun lowMemoryIsTerminalAndSamplesKeepPressureAlive() {
        tracker.onLowMemory()
        assertEquals(3, tracker.currentLevel)
        now += 31_000L
        assertEquals(0, tracker.currentLevel)
        tracker.onMemorySample(lowMemory = true)
        assertEquals(2, tracker.currentLevel)
        tracker.onMemorySample(lowMemory = false)
        now += 30_000L
        assertEquals(0, tracker.currentLevel)
    }
}
