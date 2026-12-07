package com.videopool

import org.junit.Assert.assertEquals
import org.junit.Test

class HardwareCapabilitiesTest {
    @Test
    fun fallsBackToMemoryClassWhenCodecReportsNothing() {
        assertEquals(4, HardwareCapabilities.decoderLimit(null, 256))
        assertEquals(2, HardwareCapabilities.decoderLimit(0, 64))
    }

    @Test
    fun codecLimitCapsTheMemoryEstimate() {
        assertEquals(2, HardwareCapabilities.decoderLimit(2, 512))
        assertEquals(1, HardwareCapabilities.decoderLimit(1, 256))
    }

    @Test
    fun memoryCapsAGenerousCodecLimit() {
        assertEquals(3, HardwareCapabilities.decoderLimit(32, 128))
        assertEquals(6, HardwareCapabilities.decoderLimit(16, 1024))
    }
}
