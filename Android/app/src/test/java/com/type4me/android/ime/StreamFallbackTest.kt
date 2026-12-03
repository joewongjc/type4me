package com.type4me.android.ime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Pure fallback choice between a settled transcript and the live partial. */
class StreamFallbackTest {

    @Test
    fun settledTranscriptIsDeliveredAsFinal() {
        assertEquals(
            StreamFallback.Result(text = "你好，世界。", degraded = false),
            StreamFallback.resolve(finished = "你好，世界。", partial = "你好"),
        )
    }

    @Test
    fun failedSessionDeliversPartialAsDegraded() {
        assertEquals(
            StreamFallback.Result(text = "你好", degraded = true),
            StreamFallback.resolve(finished = null, partial = "你好"),
        )
    }

    @Test
    fun nothingHeardIsNoResult() {
        assertNull(StreamFallback.resolve(finished = null, partial = ""))
        assertNull(StreamFallback.resolve(finished = " ", partial = ""))
    }
}
