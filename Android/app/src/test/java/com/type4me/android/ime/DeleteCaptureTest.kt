package com.type4me.android.ime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Pure buffer diff for one backspace; the InputConnection path needs a device. */
class DeleteCaptureTest {

    @Test
    fun supplementaryCodePointIsRemovedInOnePiece() {
        val emoji = "\uD83D\uDE00"
        assertEquals(emoji, DeleteCapture.removed("hi$emoji", "hi"))
    }

    @Test
    fun wechatStyleImageSpanIsRemovedInOnePiece() {
        assertEquals("[呲牙]", DeleteCapture.removed("好[呲牙]", "好"))
    }

    @Test
    fun saturatedWindowRefillsFromTheLeft() {
        // 32-unit window: the four units of "[呲牙]" leave and four older
        // characters slide in from further left.
        val before = "x".repeat(28) + "[呲牙]"
        val after = "yyyy" + "x".repeat(28)
        assertEquals("[呲牙]", DeleteCapture.removed(before, after))
    }

    @Test
    fun partialWindowRefillIsAccepted() {
        // Only one older character was left to slide in for the four deleted.
        assertEquals("[呲牙]", DeleteCapture.removed("xy[呲牙]", "wxy"))
    }

    @Test
    fun unchangedBuffersReportNothing() {
        assertNull(DeleteCapture.removed("abc", "abc"))
    }

    @Test
    fun insertionIsNotRecordedAsDeletion() {
        assertNull(DeleteCapture.removed("abc", "abcd"))
        assertNull(DeleteCapture.removed("aa", "aaa"))
    }
}
