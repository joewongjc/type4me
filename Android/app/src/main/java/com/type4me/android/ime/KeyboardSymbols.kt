package com.type4me.android.ime

/**
 * Symbol pages shown by the keyboard panel. Page one mirrors the prototype
 * (numbers, common marks, a punctuation row); page two holds the extended
 * marks. Punctuation follows the existing full-width preference so the
 * Android setting keeps working on the new panel.
 */
object KeyboardSymbols {
    const val PAGE_COUNT = 2

    fun charRows(page: Int): List<List<String>> = when (page.mod(PAGE_COUNT)) {
        0 -> listOf(
            listOf("1", "2", "3", "4", "5", "6", "7", "8", "9", "0"),
            listOf("-", "/", ":", "~", "(", ")", "…", "@", "“", "”"),
        )

        else -> listOf(
            listOf("#", "$", "%", "&", "*", "_", "+", "=", "<", ">"),
            listOf("[", "]", "{", "}", "|", "^", "`", "´", "«", "»"),
        )
    }

    fun punctuation(page: Int, fullWidth: Boolean): List<String> =
        if (page.mod(PAGE_COUNT) == 0) {
            if (fullWidth) {
                listOf("。", "，", "、", "？", "！", ".")
            } else {
                listOf(",", ".", "?", "!", "'", ";")
            }
        } else {
            if (fullWidth) {
                listOf("；", "：", "—", "…", "·", "℃")
            } else {
                listOf(":", ";", "-", "_", "~", "\"")
            }
        }
}
