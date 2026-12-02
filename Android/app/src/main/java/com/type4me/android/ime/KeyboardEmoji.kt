package com.type4me.android.ime

import com.type4me.android.R

/**
 * Emoji palette shown by the emoji panel. Each category fills the four-row
 * grid, and the strip under the grid switches between them.
 */
object KeyboardEmoji {
    data class Category(
        val labelRes: Int,
        val icon: String,
        val emojis: List<String>,
    )

    val categories: List<Category> = listOf(
        Category(
            labelRes = R.string.emoji_category_smileys,
            icon = "😀",
            emojis = listOf(
                "😀", "😃", "😄", "😁", "😆", "😅", "😂", "🤣",
                "🥲", "☺️", "😊", "😇", "🙂", "🙃", "😉", "😌",
                "😍", "🥰", "😘", "😗", "😙", "😚", "😋", "😛",
                "😝", "😜", "🤪", "🤨", "🧐", "🤓", "😎", "🥸",
            ),
        ),
        Category(
            labelRes = R.string.emoji_category_gestures,
            icon = "👍",
            emojis = listOf(
                "👍", "👎", "👌", "🤌", "✌️", "🤞", "🫰", "🤟",
                "🤘", "🤙", "👈", "👉", "👆", "👇", "☝️", "🫵",
                "👏", "🙌", "🫶", "🤝", "🙏", "💪", "🦾", "🖐️",
                "✋", "🤚", "🖖", "👋", "🤲", "🫱", "🫲", "🫳",
            ),
        ),
        Category(
            labelRes = R.string.emoji_category_hearts,
            icon = "❤️",
            emojis = listOf(
                "❤️", "🧡", "💛", "💚", "💙", "💜", "🖤", "🤍",
                "🤎", "💔", "❤️‍🔥", "❤️‍🩹", "💕", "💞", "💓", "💗",
                "💖", "💘", "💝", "💟", "♥️", "♦️", "♠️", "♣️",
                "🃏", "🎴", "🀄", "💋", "💌", "💐", "🌹", "🌷",
            ),
        ),
        Category(
            labelRes = R.string.emoji_category_animals,
            icon = "🐻",
            emojis = listOf(
                "🐶", "🐱", "🐭", "🐹", "🐰", "🦊", "🐻", "🐼",
                "🐨", "🐯", "🦁", "🐮", "🐷", "🐸", "🐵", "🙈",
                "🙉", "🙊", "🐔", "🐧", "🐦", "🐤", "🦆", "🦅",
                "🦉", "🦇", "🐺", "🐗", "🐴", "🦄", "🐝", "🐛",
            ),
        ),
        Category(
            labelRes = R.string.emoji_category_food,
            icon = "🍔",
            emojis = listOf(
                "🍏", "🍎", "🍐", "🍊", "🍋", "🍌", "🍉", "🍇",
                "🍓", "🫐", "🍈", "🍒", "🍑", "🥭", "🍍", "🥥",
                "🥝", "🍅", "🍆", "🥑", "🥦", "🥬", "🥒", "🌶️",
                "🫑", "🌽", "🥕", "🫒", "🧄", "🧅", "🥔", "🍠",
            ),
        ),
        Category(
            labelRes = R.string.emoji_category_activities,
            icon = "⚽",
            emojis = listOf(
                "⚽", "🏀", "🏈", "⚾", "🥎", "🎾", "🏐", "🏉",
                "🥏", "🎱", "🪀", "🏓", "🏸", "🏒", "🏑", "🥍",
                "🏏", "🪃", "🥅", "⛳", "🪁", "🏹", "🎣", "🤿",
                "🥊", "🥋", "🎽", "🛹", "🛼", "🛷", "⛸️", "🥌",
            ),
        ),
        Category(
            labelRes = R.string.emoji_category_travel,
            icon = "🚗",
            emojis = listOf(
                "🚗", "🚕", "🚙", "🚌", "🚎", "🏎️", "🚓", "🚑",
                "🚒", "🚐", "🛻", "🚚", "🚛", "🚜", "🦯", "🦽",
                "🦼", "🛴", "🚲", "🛫", "🛬", "🛩️", "💺", "🛰️",
                "🚀", "🛸", "🚁", "🛶", "⛵", "🚤", "🛳️", "⛴️",
            ),
        ),
        Category(
            labelRes = R.string.emoji_category_objects,
            icon = "💡",
            emojis = listOf(
                "⌚", "📱", "💻", "⌨️", "🖥️", "🖨️", "🖱️", "🖲️",
                "🕹️", "🗜️", "💽", "💾", "💿", "📀", "📼", "📷",
                "📸", "📹", "🎥", "📞", "☎️", "📟", "📠", "📺",
                "📻", "🎙️", "🎚️", "🎛️", "🧭", "⏱️", "⏲️", "⏰",
            ),
        ),
    )
}
