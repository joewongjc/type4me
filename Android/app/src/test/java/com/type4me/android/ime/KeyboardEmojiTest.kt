package com.type4me.android.ime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class KeyboardEmojiTest {

    @Test
    fun categoriesMatchEmojipediaOrder() {
        assertEquals(
            listOf("😀", "👍", "🐻", "🍔", "⚽", "🚗", "💡", "💕", "🚩"),
            KeyboardEmoji.categories.map { it.icon },
        )
    }

    @Test
    fun categoriesCoverFullEmojiSet() {
        val all = mutableListOf<String>()
        KeyboardEmoji.categories.forEach { category ->
            assertTrue(category.icon.isNotEmpty())
            assertTrue(category.emojis.isNotEmpty())
            assertTrue(category.emojis.all { it.isNotEmpty() })
            all.addAll(category.emojis)
        }
        assertEquals(1907, all.size)
        assertEquals(all.size, all.toSet().size)
    }

    @Test
    fun smileysDropTheUnsupportedNewFaceAndSymbolsOwnTheHearts() {
        val smileys = KeyboardEmoji.categories[0]
        val symbols = KeyboardEmoji.categories[7]
        assertFalse(smileys.emojis.contains("🫫"))
        assertEquals("🙂", smileys.emojis[8])
        assertTrue(symbols.emojis.contains("❤️"))
        assertFalse(smileys.emojis.contains("❤️"))
    }

    @Test
    fun gridRowsAlwaysUseTheConfiguredColumnCount() {
        for (count in 1..KeyboardEmoji.COLUMNS) {
            val row = KeyboardEmoji.gridRow(List(count) { "$it" })
            assertEquals(KeyboardEmoji.COLUMNS, row.size)
            assertEquals(List(count) { "$it" }, row.take(count))
            assertTrue(row.drop(count).all { it.isEmpty() })
        }
        val fullRow = List(KeyboardEmoji.COLUMNS) { "$it" }
        assertEquals(fullRow, KeyboardEmoji.gridRow(fullRow))
        assertTrue(KeyboardEmoji.gridRow(emptyList()).isEmpty())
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
