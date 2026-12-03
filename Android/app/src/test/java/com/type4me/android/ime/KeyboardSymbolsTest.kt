package com.type4me.android.ime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class KeyboardSymbolsTest {

    @Test
    fun everyPageHasTwoTenKeyRows() {
        repeat(KeyboardSymbols.PAGE_COUNT) { page ->
            val rows = KeyboardSymbols.charRows(page)
            assertEquals(2, rows.size)
            rows.forEach { row -> assertEquals(10, row.size) }
            assertTrue(rows.flatten().all { it.isNotEmpty() })
        }
    }

    @Test
    fun punctuationRowHasSixMarksInBothWidths() {
        repeat(KeyboardSymbols.PAGE_COUNT) { page ->
            assertEquals(6, KeyboardSymbols.punctuation(page, fullWidth = true).size)
            assertEquals(6, KeyboardSymbols.punctuation(page, fullWidth = false).size)
        }
    }

    @Test
    fun fullWidthAndAsciiRowsDiffer() {
        assertTrue(
            KeyboardSymbols.punctuation(0, fullWidth = true) !=
                KeyboardSymbols.punctuation(0, fullWidth = false),
        )
    }

    @Test
    fun outOfRangePageFallsBackToFirstPage() {
        assertEquals(KeyboardSymbols.charRows(0), KeyboardSymbols.charRows(2))
        assertEquals(
            KeyboardSymbols.punctuation(1, fullWidth = true),
            KeyboardSymbols.punctuation(3, fullWidth = true),
        )
    }
}
