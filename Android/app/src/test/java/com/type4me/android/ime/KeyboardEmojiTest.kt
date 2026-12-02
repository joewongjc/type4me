package com.type4me.android.ime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class KeyboardEmojiTest {

    @Test
    fun categoriesCoverFullEmojiSet() {
        assertEquals(9, KeyboardEmoji.categories.size)
        val all = mutableListOf<String>()
        KeyboardEmoji.categories.forEach { category ->
            assertTrue(category.icon.isNotEmpty())
            assertTrue(category.emojis.isNotEmpty())
            assertTrue(category.emojis.all { it.isNotEmpty() })
            all.addAll(category.emojis)
        }
        assertTrue("expected a full palette, got ${all.size}", all.size >= 1800)
        assertEquals(all.size, all.toSet().size)
    }

    @Test
    fun paletteExcludesSkinToneModifierSequences() {
        KeyboardEmoji.categories.forEach { category ->
            category.emojis.forEach { emoji ->
                emoji.codePoints().forEach { cp ->
                    assertFalse(
                        "skin tone modifier in $emoji",
                        cp in 0x1F3FB..0x1F3FF,
                    )
                }
            }
        }
    }
}
