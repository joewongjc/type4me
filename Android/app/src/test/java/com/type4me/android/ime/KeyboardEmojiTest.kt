package com.type4me.android.ime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class KeyboardEmojiTest {

    @Test
    fun categoriesFillTheFourRowGrid() {
        assertEquals(8, KeyboardEmoji.categories.size)
        KeyboardEmoji.categories.forEach { category ->
            assertEquals(32, category.emojis.size)
            assertTrue(category.icon.isNotEmpty())
            assertTrue(category.emojis.all { it.isNotEmpty() })
        }
    }
}
