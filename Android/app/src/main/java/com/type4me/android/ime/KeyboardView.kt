package com.type4me.android.ime

import android.annotation.SuppressLint
import android.content.Context
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.text.TextUtils
import android.util.AttributeSet
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.WindowInsets
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import androidx.core.content.ContextCompat
import com.type4me.android.R
import com.type4me.android.data.AppSettings
import com.type4me.android.pipeline.Mode
import com.type4me.android.pipeline.ModeDefinition
import com.type4me.android.pipeline.ModeLibrary

/**
 * The keyboard surface from the Android prototype: a logo button that hides
 * the keyboard, a current-mode button that opens the mode menu, a voice /
 * symbols segmented control, the voice surface with floating emoji / backspace
 * / return buttons, and the symbol and emoji panels. The mic and its recording
 * gestures keep their existing behaviour.
 */
@SuppressLint("ClickableViewAccessibility")
class KeyboardView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
) : LinearLayout(context, attrs) {

    interface Listener {
        fun onMicDown()
        fun onMicMove(cancelArmed: Boolean)
        fun onMicUp(
            cancelArmed: Boolean,
            lockArmed: Boolean,
            sendArmed: Boolean,
            quickTap: Boolean,
        )

        fun onCancelRecording()
        fun onLockRecording()
        fun onFinishRecording()
        fun onSendRecording()
        fun onDelete()
        fun onClear()
        fun onUndo()
        fun onRedo()
        fun onCursorMove(step: Int)
        fun onSpace()
        fun onText(text: String)
        fun onEnter()
        fun onNewline()
        fun onHideKeyboard()
        fun onSettings()
        fun onModeSelected(mode: ModeDefinition)
        fun onPasteClipboard(text: String)
        fun onDismissClipboard()
        fun onRememberCorrection(word: String)
    }

    private enum class Panel { VOICE, SYMBOLS, EMOJI }

    var listener: Listener? = null

    private lateinit var logoButton: FrameLayout
    private lateinit var brandButton: LinearLayout
    private lateinit var brandModeLabel: TextView
    private lateinit var historyKey: ImageButton
    private lateinit var voiceSegment: FrameLayout
    private lateinit var keysSegment: FrameLayout
    private lateinit var panelHost: FrameLayout

    private lateinit var clipboardBar: LinearLayout
    private lateinit var clipboardLabel: TextView
    private lateinit var voicePanel: LinearLayout
    private lateinit var voiceCard: LinearLayout
    private lateinit var captionArea: FrameLayout
    private lateinit var transcriptScroll: ScrollView
    private lateinit var partialText: TextView
    private lateinit var placeholderText: TextView
    private lateinit var correctionChip: TextView
    private lateinit var micStage: FrameLayout
    private lateinit var micFrame: FrameLayout
    private lateinit var micCircle: View
    private lateinit var micGlyph: RecordingMicView
    private lateinit var micProgress: ProgressBar
    private lateinit var sendButton: LinearLayout
    private lateinit var leftKey: SideKeyView
    private lateinit var rightKey: SideKeyView
    private lateinit var statusText: TextView
    private lateinit var deleteCell: FrameLayout
    private lateinit var deleteIcon: ImageView
    private lateinit var enterCell: FrameLayout
    private lateinit var voiceActionOverlay: FrameLayout

    private lateinit var symbolPanel: LinearLayout
    private lateinit var symbolGrid: LinearLayout
    private lateinit var symbolEnterKey: TextView
    private lateinit var emojiPanel: LinearLayout
    private lateinit var emojiGrid: LinearLayout
    private lateinit var emojiCategoryScroll: HorizontalScrollView
    private lateinit var emojiCategoryBar: LinearLayout
    private lateinit var emojiEnterKey: TextView
    private lateinit var emojiDeleteKey: FrameLayout
    private var emojiCategoryIndex = 0
    private val emojiGlyphSupport = mutableMapOf<String, Boolean>()

    private var availableModes: List<ModeDefinition> = listOf(ModeDefinition.builtIn(Mode.QUICK))
    private var selectedMode = ModeDefinition.builtIn(Mode.QUICK)
    private var panel = Panel.VOICE
    private var symbolPage = 0
    private var enterLabelRes = R.string.key_enter

    private var ready = false
    private var hasMic = false
    private var hasLlm = true
    private var recording = false
    private var processing = false
    private var locked = false
    private var cancelArmed = false
    private var lockArmed = false
    private var sendArmed = false
    private var sendSupported = false
    private var correctionAvailable = false
    private var downX = 0f
    private var downY = 0f
    private var downAt = 0L
    private var navigationInset = 0
    private var canUndo = false
    private var canRedo = false
    private var clipboardText: String? = null

    private val regularTypeface by lazy { Typeface.create("sans-serif", Typeface.NORMAL) }
    private val mediumTypeface by lazy { Typeface.create("sans-serif-medium", Typeface.NORMAL) }

    private val repeatHandler = Handler(Looper.getMainLooper())
    private val audioManager by lazy { context.getSystemService(AudioManager::class.java) }
    private var voiceDeleteTouch: DeleteKeyTouch? = null
    private var symbolDeleteTouch: DeleteKeyTouch? = null
    private var emojiDeleteTouch: DeleteKeyTouch? = null
    private var symbolSpaceTouch: SpaceKeyTouch? = null

    private data class ModeMenuRow(val mode: ModeDefinition, val view: View)

    private var modeMenuLayer: FrameLayout? = null
    private var modeMenuPanel: View? = null
    private val modeMenuRows = mutableListOf<ModeMenuRow>()
    private var highlightedModeIndex = -1
    private var brandTouchActive = false
    private var brandLongPressTriggered = false
    private var brandTouchCancelled = false
    private var brandDownX = 0f
    private var brandDownY = 0f
    private val brandLongPress = Runnable {
        if (!brandTouchActive || modeMenuLayer != null) return@Runnable
        brandLongPressTriggered = true
        if (AppSettings.keyHaptics(context)) {
            performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
        }
        showModeMenu()
    }

    init {
        orientation = VERTICAL
        setBackgroundColor(color(R.color.keyboard_bg))
        clipChildren = false
        clipToPadding = false
        applyInsetPadding()
        addView(buildTopBar(), LayoutParams(LayoutParams.MATCH_PARENT, topBarHeight))
        addView(buildPanelHost(), LayoutParams(LayoutParams.MATCH_PARENT, 0, 1f))
        setModes(ModeLibrary.keyboard(context), ModeLibrary.current(context))
        showPanel(Panel.VOICE)
        showIdle()
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        applyWindowHeight()
    }

    override fun onApplyWindowInsets(insets: WindowInsets): WindowInsets {
        val bottom = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            insets.getInsets(WindowInsets.Type.navigationBars()).bottom
        } else {
            @Suppress("DEPRECATION")
            insets.systemWindowInsetBottom
        }
        if (bottom != navigationInset) {
            navigationInset = bottom
            applyInsetPadding()
            applyWindowHeight()
        }
        return super.onApplyWindowInsets(insets)
    }

    override fun onDetachedFromWindow() {
        repeatHandler.removeCallbacks(brandLongPress)
        brandTouchActive = false
        dismissModeMenu()
        voiceDeleteTouch?.cancel()
        symbolDeleteTouch?.cancel()
        emojiDeleteTouch?.cancel()
        symbolSpaceTouch?.cancel()
        super.onDetachedFromWindow()
    }

    // MARK: - Public state

    fun refresh(
        modes: List<ModeDefinition>,
        mode: ModeDefinition,
        hasService: Boolean,
        hasMicrophone: Boolean,
        hasTextModel: Boolean,
        enterLabel: Int,
        sendSupported: Boolean,
        correction: String?,
    ) {
        hasMic = hasMicrophone
        hasLlm = hasTextModel
        ready = hasService && hasMicrophone
        this.sendSupported = sendSupported
        setModes(modes, mode)
        setEnterLabel(enterLabel)
        setCorrection(correction)
        if (!recording && !processing) showIdle()
    }

    fun setUndoState(undo: Boolean, redo: Boolean) {
        canUndo = undo
        canRedo = redo
        updateHistoryKey()
    }

    fun setEnterLabel(label: Int) {
        enterLabelRes = label
        if (::symbolEnterKey.isInitialized) symbolEnterKey.text = context.getString(label)
        if (::emojiEnterKey.isInitialized) emojiEnterKey.text = context.getString(label)
        if (::enterCell.isInitialized) enterCell.contentDescription = context.getString(label)
    }

    /** Re-reads labels captured at construction after a locale change. */
    fun refreshStaticText() {
        val res = context.resources
        if (::logoButton.isInitialized) {
            logoButton.contentDescription = res.getString(R.string.key_hide_keyboard)
        }
        if (::brandButton.isInitialized) {
            updateBrandLabel()
        }
        if (::voiceSegment.isInitialized) {
            voiceSegment.contentDescription = res.getString(R.string.kb_panel_voice)
        }
        if (::keysSegment.isInitialized) {
            keysSegment.contentDescription = res.getString(R.string.kb_panel_symbols)
        }
        if (::deleteCell.isInitialized) {
            deleteCell.contentDescription = res.getString(R.string.kb_backspace)
        }
        if (::enterCell.isInitialized) {
            enterCell.contentDescription = res.getString(enterLabelRes)
        }
        if (::symbolPanel.isInitialized) renderSymbolKeys()
        if (::emojiEnterKey.isInitialized) emojiEnterKey.text = res.getString(enterLabelRes)
        if (::emojiDeleteKey.isInitialized) {
            emojiDeleteKey.contentDescription = res.getString(R.string.kb_backspace)
        }
        if (::emojiCategoryBar.isInitialized) {
            KeyboardEmoji.categories.forEachIndexed { index, category ->
                emojiCategoryBar.getChildAt(index)?.contentDescription =
                    res.getString(category.labelRes)
            }
        }
        updateMicDescription()
    }

    fun selectedMode(): ModeDefinition = selectedMode

    fun setModes(modes: List<ModeDefinition>, mode: ModeDefinition) {
        val available = modes.ifEmpty { listOf(ModeDefinition.builtIn(Mode.QUICK)) }
        availableModes = available
        val effective = mode.takeIf { candidate ->
            available.any { it.id == candidate.id } && (!candidate.usesTextModel || hasLlm)
        } ?: available.firstOrNull { !it.usesTextModel || hasLlm }
            ?: ModeDefinition.builtIn(Mode.QUICK)
        selectedMode = effective
        updateBrandLabel()
    }

    fun setPartial(text: String) {
        partialText.text = text
        placeholderText.visibility =
            if (text.isBlank() && processing) View.VISIBLE else View.GONE
        updateTranscript()
        if (text.isNotBlank()) {
            transcriptScroll.post { transcriptScroll.fullScroll(View.FOCUS_DOWN) }
        }
    }

    fun setCorrection(selected: String?) {
        correctionAvailable = !selected.isNullOrBlank()
        if (correctionAvailable) {
            val shown = selected!!.trim().let {
                if (it.length > 10) it.take(10) + "…" else it
            }
            correctionChip.text = context.getString(R.string.kb_correct_selected, shown)
            correctionChip.contentDescription = correctionChip.text
        }
        updateChrome()
        if (!recording && !processing && panel == Panel.VOICE) showIdle()
    }

    fun showClipboardSuggestion(text: String) {
        if (text.isBlank() || recording || processing || correctionAvailable) return
        clipboardText = text
        val preview = text.replace(Regex("\\s+"), " ").trim().let {
            if (it.length > 80) it.take(80) + "…" else it
        }
        clipboardLabel.text = context.getString(R.string.kb_clipboard_paste, preview)
        clipboardBar.visibility = View.VISIBLE
    }

    fun hideClipboardSuggestion() {
        clipboardText = null
        if (::clipboardBar.isInitialized) clipboardBar.visibility = View.GONE
    }

    fun setRecording(level: Float, isLocked: Boolean) {
        recording = true
        processing = false
        micGlyph.setLevel(level)
        locked = isLocked
        cancelArmed = false
        lockArmed = false
        sendArmed = false
        cancelDeleteRepeat()
        cancelSpaceRepeat()
        hideClipboardSuggestion()
        showPanel(Panel.VOICE)

        statusText.visibility = View.GONE
        voiceActionOverlay.visibility = View.GONE
        placeholderText.setTextColor(color(R.color.transcript_placeholder))
        placeholderText.visibility = View.GONE

        micGlyph.visibility = View.VISIBLE
        micGlyph.start()
        micProgress.visibility = View.GONE
        setMicRecordingAppearance()
        updateMicDescription()

        leftKey.visibility = View.VISIBLE
        rightKey.visibility = View.VISIBLE
        applyRecordingSideKeys()
        updateTranscript()
        updateChrome()
        setLevel(level)
    }

    fun setProcessing(label: Int = R.string.kb_processing) {
        recording = false
        processing = true
        locked = false
        cancelArmed = false
        lockArmed = false
        sendArmed = false
        cancelDeleteRepeat()
        cancelSpaceRepeat()

        statusText.visibility = View.GONE
        voiceActionOverlay.visibility = View.VISIBLE
        placeholderText.setTextColor(color(R.color.transcript_placeholder))
        placeholderText.setText(label)
        placeholderText.visibility = View.VISIBLE

        leftKey.visibility = View.GONE
        rightKey.visibility = View.GONE
        setMicProcessingAppearance()
        updateMicDescription()
        updateTranscript()
        updateChrome()
    }

    fun showDone(message: String? = null) {
        finishState()
        statusText.visibility = View.VISIBLE
        statusText.text = message ?: context.getString(R.string.kb_done)
        statusText.setTextColor(color(if (message == null) R.color.success else R.color.ink_secondary))
        statusText.isClickable = false
        statusText.setOnClickListener(null)
    }

    fun showCorrectionDone(message: String, rememberWord: String?) {
        finishState()
        statusText.visibility = View.VISIBLE
        statusText.text = if (rememberWord != null) {
            "$message · ${context.getString(R.string.kb_remember)}"
        } else {
            message
        }
        statusText.setTextColor(color(R.color.success))
        statusText.isClickable = rememberWord != null
        statusText.setOnClickListener {
            rememberWord?.let { listener?.onRememberCorrection(it) }
        }
    }

    fun showError(message: String) {
        finishState()
        statusText.visibility = View.GONE
        placeholderText.setTextColor(color(R.color.brand_red))
        placeholderText.text = message
        placeholderText.visibility = View.VISIBLE
        partialText.visibility = View.GONE
        transcriptScroll.visibility = View.VISIBLE
    }

    fun showIdle() {
        recording = false
        processing = false
        locked = false
        cancelArmed = false
        lockArmed = false
        sendArmed = false
        restoreMic()
        voiceActionOverlay.visibility = View.VISIBLE
        setPartial("")
        placeholderText.setTextColor(color(R.color.transcript_placeholder))
        placeholderText.visibility = View.GONE

        val idleHint = when {
            !hasMic -> R.string.kb_idle_no_mic
            !ready -> R.string.kb_idle_no_config
            correctionAvailable -> R.string.kb_correct_hint
            else -> 0
        }
        statusText.visibility = if (idleHint != 0) View.VISIBLE else View.GONE
        if (idleHint != 0) statusText.setText(idleHint)
        statusText.setTextColor(color(R.color.ink_secondary))
        statusText.isClickable = false
        statusText.setOnClickListener(null)
        updateMicDescription()

        leftKey.visibility = View.GONE
        rightKey.visibility = View.GONE
        applyIdleChrome()
        updateTranscript()
        updateChrome()
    }

    fun setLevel(level: Float) {
        if (!recording) return
        micGlyph.setLevel(level)
    }

    fun setCancelArmed(armed: Boolean) {
        if (!recording) return
        setHoldZones(armed, if (armed) false else lockArmed, if (armed) false else sendArmed)
    }

    private fun setHoldZones(cancel: Boolean, lock: Boolean, send: Boolean) {
        if (cancelArmed == cancel && lockArmed == lock && sendArmed == send) return
        cancelArmed = cancel
        lockArmed = lock
        sendArmed = send
        if (::leftKey.isInitialized) leftKey.setDanger(cancel)
        if (::rightKey.isInitialized) {
            rightKey.setContent(
                if (locked) R.drawable.ic_check else R.drawable.ic_lock,
                if (locked) R.string.key_done else R.string.key_lock,
            )
            rightKey.setDanger(lock)
        }
        if (::sendButton.isInitialized) {
            sendButton.visibility = if (send) View.VISIBLE else View.GONE
            if (send) sendButton.bringToFront()
            sendButton.animate()
                .scaleX(if (send) 1f else 0.82f)
                .scaleY(if (send) 1f else 0.82f)
                .alpha(if (send) 1f else 0f)
                .setDuration(120L)
                .start()
        }
    }

    fun selectMode(mode: ModeDefinition, notify: Boolean = true) {
        selectedMode = mode
        updateBrandLabel()
        if (notify) {
            tapFeedback()
            listener?.onModeSelected(mode)
        }
    }

    // MARK: - Panels

    private fun showPanel(target: Panel) {
        if (target != Panel.VOICE && (recording || processing)) return
        dismissModeMenu()
        panel = target
        if (::voicePanel.isInitialized) {
            voicePanel.visibility = if (target == Panel.VOICE) View.VISIBLE else View.GONE
            symbolPanel.visibility = if (target == Panel.SYMBOLS) View.VISIBLE else View.GONE
            emojiPanel.visibility = if (target == Panel.EMOJI) View.VISIBLE else View.GONE
        }
        if (target == Panel.SYMBOLS) renderSymbolKeys()
        updateSegments()
        updateHistoryKey()
    }

    private fun updateSegments() {
        if (!::voiceSegment.isInitialized) return
        val voiceActive = panel == Panel.VOICE || panel == Panel.EMOJI
        val keysActive = panel == Panel.SYMBOLS
        voiceSegment.setBackgroundResource(
            if (voiceActive) R.drawable.segment_active_background else 0,
        )
        keysSegment.setBackgroundResource(
            if (keysActive) R.drawable.segment_active_background else 0,
        )
        val activeTint = color(R.color.ink)
        val idleTint = color(R.color.ink_secondary)
        voiceSegment.getChildAt(0)?.let { icon ->
            (icon as? ImageView)?.imageTintList =
                ColorStateList.valueOf(if (voiceActive) activeTint else idleTint)
        }
        keysSegment.getChildAt(0)?.let { icon ->
            (icon as? ImageView)?.imageTintList =
                ColorStateList.valueOf(if (keysActive) activeTint else idleTint)
        }
        val enabled = !recording && !processing
        voiceSegment.alpha = if (enabled) 1f else 0.45f
        keysSegment.alpha = if (enabled) 1f else 0.45f
        brandButton.alpha = if (enabled) 1f else 0.45f
    }

    private fun updateChrome() {
        updateSegments()
        updateHistoryKey()
        if (::correctionChip.isInitialized) {
            val showCorrection = !recording && !processing && correctionAvailable
            correctionChip.visibility = if (showCorrection) View.VISIBLE else View.GONE
            if (showCorrection) transcriptScroll.visibility = View.GONE
        }
    }

    private fun updateHistoryKey() {
        if (!::historyKey.isInitialized) return
        val visible = !recording && !processing && (canUndo || canRedo)
        historyKey.visibility = if (visible) View.VISIBLE else View.GONE
        if (!visible) return
        val redo = canRedo
        historyKey.setImageResource(if (redo) R.drawable.ic_redo else R.drawable.ic_undo)
        historyKey.contentDescription = context.getString(if (redo) R.string.key_redo else R.string.key_undo)
        historyKey.setOnClickListener {
            tapFeedback()
            if (canRedo) listener?.onRedo() else listener?.onUndo()
        }
    }

    // MARK: - Layout

    private fun buildTopBar(): View {
        val bar = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(2), dp(2), dp(2), dp(2))
        }

        logoButton = FrameLayout(context).apply {
            setBackgroundResource(R.drawable.logo_button_background)
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(R.string.key_hide_keyboard)
            setOnClickListener {
                tapFeedback()
                listener?.onHideKeyboard()
            }
        }
        logoButton.addView(
            ImageView(context).apply {
                setImageResource(R.drawable.ic_type4me_logo)
                scaleType = ImageView.ScaleType.FIT_CENTER
                contentDescription = null
            },
            FrameLayout.LayoutParams(dp(26), dp(26), Gravity.CENTER),
        )
        bar.addView(
            logoButton,
            LinearLayout.LayoutParams(dp(36), dp(36)).apply { marginEnd = dp(2) },
        )

        brandButton = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(4), dp(3), dp(6), dp(3))
            setBackgroundResource(R.drawable.brand_button_background)
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(R.string.kb_mode_menu)
            setOnClickListener {
                tapFeedback()
                showModeMenu()
            }
            setOnTouchListener { _, event -> handleBrandTouch(event) }
        }
        brandModeLabel = TextView(context).apply {
            textSize = 15f
            typeface = mediumTypeface
            letterSpacing = 0.01f
            maxLines = 1
            maxWidth = dp(170)
            ellipsize = TextUtils.TruncateAt.END
            includeFontPadding = false
            setTextColor(color(R.color.ink))
            text = selectedMode.label(context)
        }
        brandButton.addView(
            brandModeLabel,
            LinearLayout.LayoutParams(
                LayoutParams.WRAP_CONTENT,
                LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(4) },
        )
        val chevron = ImageView(context).apply {
            setImageResource(R.drawable.ic_chevron_down)
            imageTintList = ColorStateList.valueOf(color(R.color.ink_secondary))
        }
        brandButton.addView(chevron, LinearLayout.LayoutParams(dp(13), dp(13)))
        bar.addView(brandButton, LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.MATCH_PARENT))

        historyKey = ImageButton(context).apply {
            setImageResource(R.drawable.ic_undo)
            imageTintList = ColorStateList.valueOf(color(R.color.ink_secondary))
            setBackgroundResource(R.drawable.brand_button_background)
            setPadding(dp(7), dp(7), dp(7), dp(7))
            contentDescription = context.getString(R.string.key_undo)
            visibility = View.GONE
        }
        bar.addView(
            historyKey,
            LinearLayout.LayoutParams(dp(36), dp(36)).apply { marginStart = dp(3) },
        )

        bar.addView(View(context), LinearLayout.LayoutParams(0, 1, 1f))

        val segmentTrack = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundResource(R.drawable.segment_track_background)
            setPadding(dp(3), dp(3), dp(3), dp(3))
        }
        voiceSegment = buildSegmentItem(R.drawable.ic_mic, R.string.kb_panel_voice) {
            showPanel(Panel.VOICE)
        }
        keysSegment = buildSegmentItem(R.drawable.ic_symbols, R.string.kb_panel_symbols) {
            showPanel(Panel.SYMBOLS)
        }
        segmentTrack.addView(voiceSegment, LinearLayout.LayoutParams(dp(44), dp(32)))
        segmentTrack.addView(keysSegment, LinearLayout.LayoutParams(dp(44), dp(32)))
        bar.addView(segmentTrack, LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
        return bar
    }

    private fun buildSegmentItem(iconRes: Int, descriptionRes: Int, action: () -> Unit): FrameLayout {
        val item = FrameLayout(context).apply {
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(descriptionRes)
            setOnClickListener {
                tapFeedback()
                action()
            }
        }
        item.addView(
            ImageView(context).apply {
                setImageResource(iconRes)
                imageTintList = ColorStateList.valueOf(color(R.color.ink_secondary))
            },
            FrameLayout.LayoutParams(dp(20), dp(20), Gravity.CENTER),
        )
        return item
    }

    private fun buildPanelHost(): View {
        panelHost = FrameLayout(context).apply {
            clipChildren = false
            clipToPadding = false
        }
        panelHost.addView(
            buildVoicePanel(),
            FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT),
        )
        panelHost.addView(
            buildSymbolPanel(),
            FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT),
        )
        panelHost.addView(
            buildEmojiPanel(),
            FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT),
        )
        return panelHost
    }

    private fun buildVoicePanel(): View {
        voicePanel = LinearLayout(context).apply {
            orientation = VERTICAL
            clipChildren = false
            clipToPadding = false
        }

        clipboardBar = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundResource(R.drawable.clipboard_background)
            setPadding(dp(12), 0, dp(4), 0)
            visibility = View.GONE
        }
        val pasteIcon = ImageView(context).apply {
            setImageResource(R.drawable.ic_content_paste)
            imageTintList = ColorStateList.valueOf(color(R.color.key_text))
        }
        clipboardBar.addView(
            pasteIcon,
            LinearLayout.LayoutParams(dp(18), dp(18)).apply { marginEnd = dp(8) },
        )
        clipboardLabel = TextView(context).apply {
            textSize = 13f
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(color(R.color.key_text))
            isClickable = true
            setOnClickListener {
                clipboardText?.let { listener?.onPasteClipboard(it) }
                hideClipboardSuggestion()
            }
        }
        clipboardBar.addView(
            clipboardLabel,
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f),
        )
        val clipboardClose = ImageButton(context).apply {
            setImageResource(R.drawable.ic_close)
            imageTintList = ColorStateList.valueOf(color(R.color.ink_secondary))
            setBackgroundResource(0)
            contentDescription = context.getString(R.string.kb_clipboard_dismiss)
            setPadding(dp(9), dp(9), dp(9), dp(9))
            setOnClickListener {
                listener?.onDismissClipboard()
                hideClipboardSuggestion()
            }
        }
        clipboardBar.addView(
            clipboardClose,
            LinearLayout.LayoutParams(dp(36), dp(36)),
        )
        voicePanel.addView(
            clipboardBar,
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(38)).apply {
                bottomMargin = dp(6)
            },
        )

        voiceCard = LinearLayout(context).apply {
            orientation = VERTICAL
        }
        voiceCard.addView(
            buildCaptionArea(),
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f),
        )
        voiceCard.addView(
            buildMicStage(),
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, micFrameSize),
        )
        val voiceBody = FrameLayout(context).apply {
            clipChildren = false
            clipToPadding = false
        }
        voiceBody.addView(
            voiceCard,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ).apply {
                bottomMargin = voiceActionBandHeight
            },
        )
        voiceBody.addView(
            buildVoiceActionOverlay().also { voiceActionOverlay = it },
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        voicePanel.addView(
            voiceBody,
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f),
        )
        return voicePanel
    }

    private fun buildCaptionArea(): View {
        captionArea = FrameLayout(context).apply {
            clipChildren = false
            clipToPadding = false
        }

        transcriptScroll = ScrollView(context).apply {
            isFillViewport = true
            isVerticalScrollBarEnabled = false
            overScrollMode = View.OVER_SCROLL_NEVER
            clipToPadding = false
            setPadding(dp(4), dp(2), dp(4), dp(2))
        }
        val textHost = LinearLayout(context).apply {
            orientation = VERTICAL
            gravity = Gravity.CENTER
        }
        partialText = TextView(context).apply {
            textSize = if (compact) 14f else 16f
            typeface = mediumTypeface
            letterSpacing = 0.01f
            gravity = Gravity.CENTER
            setTextColor(color(R.color.key_text))
            includeFontPadding = false
            setLineSpacing(dp(3).toFloat(), 1f)
            setPadding(dp(18), dp(2), dp(18), dp(2))
            visibility = View.GONE
        }
        textHost.addView(
            partialText,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ),
        )
        placeholderText = TextView(context).apply {
            textSize = if (compact) 13f else 14f
            gravity = Gravity.CENTER
            setTextColor(color(R.color.transcript_placeholder))
            includeFontPadding = false
            visibility = View.GONE
        }
        textHost.addView(
            placeholderText,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ),
        )
        transcriptScroll.addView(
            textHost,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
            ),
        )
        captionArea.addView(
            transcriptScroll,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )

        correctionChip = TextView(context).apply {
            textSize = 13f
            typeface = mediumTypeface
            gravity = Gravity.CENTER
            includeFontPadding = false
            letterSpacing = 0.01f
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding(dp(16), 0, dp(16), 0)
            setTextColor(color(R.color.ink))
            setBackgroundResource(R.drawable.dial_background)
            visibility = View.GONE
        }
        captionArea.addView(
            correctionChip,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                dp(32),
                Gravity.CENTER,
            ),
        )

        sendButton = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER
            setPadding(dp(14), 0, dp(16), 0)
            setBackgroundResource(R.drawable.send_button_background)
            elevation = dp(6).toFloat()
            isClickable = true
            isFocusable = true
            visibility = View.GONE
            alpha = 0f
            scaleX = 0.82f
            scaleY = 0.82f
            contentDescription = context.getString(R.string.kb_send_release)
            setOnClickListener {
                tapFeedback()
                listener?.onSendRecording()
            }

            val icon = ImageView(context).apply {
                setImageResource(R.drawable.ic_send)
                imageTintList = ColorStateList.valueOf(Color.WHITE)
            }
            addView(icon, LinearLayout.LayoutParams(dp(16), dp(16)))
            addView(
                TextView(context).apply {
                    text = context.getString(R.string.key_send)
                    textSize = 13f
                    typeface = mediumTypeface
                    gravity = Gravity.CENTER
                    includeFontPadding = false
                    setTextColor(Color.WHITE)
                },
                LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.MATCH_PARENT).apply {
                    marginStart = dp(6)
                },
            )
        }
        captionArea.addView(
            sendButton,
            FrameLayout.LayoutParams(
                dp(88),
                dp(36),
                Gravity.CENTER,
            ),
        )
        statusText = TextView(context).apply {
            textSize = 12f
            typeface = mediumTypeface
            letterSpacing = 0.01f
            gravity = Gravity.CENTER
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(color(R.color.ink_secondary))
            includeFontPadding = false
            setPadding(dp(18), dp(1), dp(18), dp(3))
            visibility = View.GONE
        }
        captionArea.addView(
            statusText,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM,
            ).apply {
                bottomMargin = dp(2)
            },
        )
        return captionArea
    }

    private fun buildMicStage(): View {
        micStage = FrameLayout(context).apply {
            clipChildren = false
            clipToPadding = false
        }
        micStage.addView(
            buildMic(),
            FrameLayout.LayoutParams(micFrameSize, micFrameSize, Gravity.CENTER),
        )

        leftKey = SideKeyView(context).apply { visibility = View.GONE }
        micStage.addView(
            leftKey,
            FrameLayout.LayoutParams(
                sideKeyWidth,
                sideKeyHeight,
                Gravity.START or Gravity.CENTER_VERTICAL,
            ).apply { marginStart = dp(18) },
        )

        rightKey = SideKeyView(context).apply { visibility = View.GONE }
        micStage.addView(
            rightKey,
            FrameLayout.LayoutParams(
                sideKeyWidth,
                sideKeyHeight,
                Gravity.END or Gravity.CENTER_VERTICAL,
            ).apply { marginEnd = dp(18) },
        )
        return micStage
    }

    private fun buildVoiceActionOverlay(): FrameLayout {
        val overlay = FrameLayout(context).apply {
            clipChildren = false
            clipToPadding = false
        }
        val buttonSize = voiceActionButtonSize

        val emojiButton = FrameLayout(context).apply {
            setBackgroundResource(R.drawable.action_button_background)
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(R.string.kb_emoji)
            addView(
                ImageView(context).apply {
                    setImageResource(R.drawable.ic_emoji)
                    imageTintList = ColorStateList.valueOf(color(R.color.key_text))
                },
                FrameLayout.LayoutParams(dp(24), dp(24), Gravity.CENTER),
            )
            setOnClickListener {
                tapFeedback()
                showPanel(Panel.EMOJI)
            }
        }
        overlay.addView(
            emojiButton,
            FrameLayout.LayoutParams(
                buttonSize,
                buttonSize,
                Gravity.BOTTOM or Gravity.START,
            ).apply {
                marginStart = dp(10)
                bottomMargin = dp(8)
            },
        )

        val stack = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.BOTTOM
        }
        enterCell = FrameLayout(context).apply {
            setBackgroundResource(R.drawable.action_button_background)
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(R.string.key_enter)
            addView(
                ImageView(context).apply {
                    setImageResource(R.drawable.ic_return)
                    imageTintList = ColorStateList.valueOf(color(R.color.key_text))
                },
                FrameLayout.LayoutParams(dp(24), dp(24), Gravity.CENTER),
            )
            setOnClickListener {
                tapFeedback()
                listener?.onEnter()
            }
            setOnLongClickListener {
                if (AppSettings.keyHaptics(context)) {
                    performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                }
                listener?.onNewline()
                true
            }
        }
        stack.addView(
            enterCell,
            LinearLayout.LayoutParams(buttonSize, buttonSize).apply {
                marginEnd = dp(8)
            },
        )

        deleteCell = FrameLayout(context).apply {
            setBackgroundResource(R.drawable.action_button_background)
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(R.string.kb_backspace)
        }
        deleteIcon = ImageView(context).apply {
            setImageResource(R.drawable.ic_backspace)
            imageTintList = ColorStateList.valueOf(color(R.color.key_text))
        }
        deleteCell.addView(
            deleteIcon,
            FrameLayout.LayoutParams(dp(24), dp(24), Gravity.CENTER),
        )
        voiceDeleteTouch = DeleteKeyTouch(allowClear = true) { armed ->
            deleteCell.setBackgroundResource(
                if (armed) R.drawable.action_button_armed else R.drawable.action_button_background,
            )
            deleteIcon.setImageResource(if (armed) R.drawable.ic_close else R.drawable.ic_backspace)
            deleteIcon.imageTintList = ColorStateList.valueOf(
                if (armed) Color.WHITE else color(R.color.key_text),
            )
        }
        deleteCell.setOnTouchListener(voiceDeleteTouch)
        stack.addView(deleteCell, LinearLayout.LayoutParams(buttonSize, buttonSize))

        overlay.addView(
            stack,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.END,
            ).apply {
                marginEnd = dp(10)
                bottomMargin = dp(8)
            },
        )
        return overlay
    }

    private fun buildSymbolPanel(): View {
        symbolPanel = LinearLayout(context).apply {
            orientation = VERTICAL
            visibility = View.GONE
        }
        symbolGrid = LinearLayout(context).apply {
            orientation = VERTICAL
        }
        symbolPanel.addView(
            symbolGrid,
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f),
        )
        renderSymbolKeys()
        return symbolPanel
    }

    private fun renderSymbolKeys() {
        if (!::symbolGrid.isInitialized) return
        symbolDeleteTouch?.cancel()
        symbolSpaceTouch?.cancel()
        symbolGrid.removeAllViews()

        val page = symbolPage.mod(KeyboardSymbols.PAGE_COUNT)
        val fullWidth = AppSettings.fullWidthPunctuation(context)
        val rows = KeyboardSymbols.charRows(page)
        rows.forEachIndexed { index, keys ->
            symbolGrid.addView(
                symbolCharRow(keys),
                rowParams(top = index > 0),
            )
        }

        val punctuationRow = LinearLayout(context).apply {
            orientation = HORIZONTAL
        }
        val toggle = symbolTextKey(
            context.getString(R.string.kb_symbols_panel),
            textSize = 14f,
        )
        toggle.contentDescription = context.getString(R.string.kb_symbol_page)
        toggle.setOnClickListener {
            tapFeedback()
            symbolPage = if (symbolPage == 0) 1 else 0
            renderSymbolKeys()
        }
        punctuationRow.addView(toggle, symbolKeyParams(1.5f))
        KeyboardSymbols.punctuation(page, fullWidth).forEach { mark ->
            punctuationRow.addView(symbolCharKey(mark), symbolKeyParams(1f))
        }
        punctuationRow.addView(buildSymbolBackspace(), symbolKeyParams(1.35f))
        symbolGrid.addView(punctuationRow, rowParams(top = true))
        symbolGrid.addView(buildSymbolBottomRow(), rowParams(top = true))
    }

    private fun symbolCharRow(keys: List<String>): LinearLayout {
        val row = LinearLayout(context).apply { orientation = HORIZONTAL }
        keys.forEach { key ->
            row.addView(symbolCharKey(key), symbolKeyParams(1f))
        }
        return row
    }

    private fun symbolCharKey(label: String): TextView = symbolTextKey(
        label,
        textSize = if (label.length > 1) 15f else 20f,
    ).apply {
        setOnClickListener {
            tapFeedback()
            listener?.onText(label)
        }
    }

    private fun buildSymbolBackspace(): View {
        val key = FrameLayout(context).apply {
            setBackgroundResource(R.drawable.key_background)
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(R.string.kb_backspace)
        }
        val icon = ImageView(context).apply {
            setImageResource(R.drawable.ic_backspace)
            imageTintList = ColorStateList.valueOf(color(R.color.key_text))
        }
        key.addView(icon, FrameLayout.LayoutParams(dp(26), dp(24), Gravity.CENTER))
        symbolDeleteTouch = DeleteKeyTouch(allowClear = false)
        key.setOnTouchListener(symbolDeleteTouch)
        return key
    }

    private fun buildEmojiBackspace(): FrameLayout {
        val key = FrameLayout(context).apply {
            setBackgroundResource(R.drawable.key_background)
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(R.string.kb_backspace)
        }
        val icon = ImageView(context).apply {
            setImageResource(R.drawable.ic_backspace)
            imageTintList = ColorStateList.valueOf(color(R.color.key_text))
        }
        key.addView(icon, FrameLayout.LayoutParams(dp(26), dp(24), Gravity.CENTER))
        val touch = DeleteKeyTouch(allowClear = false)
        emojiDeleteTouch = touch
        key.setOnTouchListener(touch)
        return key
    }

    private fun buildSymbolBottomRow(): LinearLayout {
        val row = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        row.addView(
            buildBackKey(),
            symbolKeyParams(1.2f),
        )
        row.addView(
            symbolIconKey(R.drawable.ic_emoji, R.string.kb_emoji) {
                showPanel(Panel.EMOJI)
            },
            symbolKeyParams(1f),
        )
        row.addView(buildSpaceKey(), symbolKeyParams(4.5f))
        symbolEnterKey = symbolTextKey(
            context.getString(enterLabelRes),
            textSize = 14f,
        )
        symbolEnterKey.setOnClickListener {
            tapFeedback()
            listener?.onEnter()
        }
        symbolEnterKey.setOnLongClickListener {
            if (AppSettings.keyHaptics(context)) {
                performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            }
            listener?.onNewline()
            true
        }
        row.addView(symbolEnterKey, symbolKeyParams(1.4f))
        return row
    }

    private fun buildEmojiPanel(): View {
        emojiPanel = LinearLayout(context).apply {
            orientation = VERTICAL
            visibility = View.GONE
        }
        emojiGrid = LinearLayout(context).apply {
            orientation = VERTICAL
        }
        emojiPanel.addView(
            emojiGrid,
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f).apply {
                bottomMargin = dp(6)
            },
        )

        val bottom = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        bottom.addView(buildBackKey(), symbolKeyParams(1.0f))

        emojiCategoryBar = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        KeyboardEmoji.categories.forEachIndexed { index, category ->
            val button = TextView(context).apply {
                text = category.icon
                textSize = 18f
                gravity = Gravity.CENTER
                includeFontPadding = false
                setBackgroundResource(R.drawable.emoji_category_background)
                isClickable = true
                isFocusable = true
                contentDescription = context.getString(category.labelRes)
                setOnClickListener {
                    tapFeedback()
                    renderEmojiCategory(index)
                }
            }
            emojiCategoryBar.addView(
                button,
                LinearLayout.LayoutParams(dp(38), dp(36)).apply {
                    marginStart = dp(2)
                    marginEnd = dp(2)
                },
            )
        }
        emojiCategoryScroll = HorizontalScrollView(context).apply {
            isHorizontalScrollBarEnabled = false
            overScrollMode = View.OVER_SCROLL_NEVER
            clipToPadding = false
            isFillViewport = true
            addView(
                emojiCategoryBar,
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.WRAP_CONTENT,
                    FrameLayout.LayoutParams.MATCH_PARENT,
                ),
            )
        }
        bottom.addView(
            emojiCategoryScroll,
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 4.3f).apply {
                marginStart = dp(3)
                marginEnd = dp(3)
            },
        )

        emojiDeleteKey = buildEmojiBackspace()
        bottom.addView(emojiDeleteKey, symbolKeyParams(1.15f))

        emojiEnterKey = symbolTextKey(
            context.getString(enterLabelRes),
            textSize = 14f,
        )
        emojiEnterKey.setOnClickListener {
            tapFeedback()
            listener?.onEnter()
        }
        bottom.addView(emojiEnterKey, symbolKeyParams(1.15f))
        emojiPanel.addView(
            bottom,
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, emojiBottomRowHeight),
        )
        renderEmojiCategory(0)
        return emojiPanel
    }

    private fun renderEmojiCategory(index: Int) {
        if (!::emojiGrid.isInitialized) return
        emojiCategoryIndex = index.coerceIn(0, KeyboardEmoji.categories.lastIndex)
        val category = KeyboardEmoji.categories[emojiCategoryIndex]
        emojiGrid.removeAllViews()
        val gridContent = LinearLayout(context).apply { orientation = VERTICAL }
        category.emojis
            .filter(::emojiStartsWithGlyph)
            .chunked(KeyboardEmoji.COLUMNS)
            .forEachIndexed { rowIndex, rowEmojis ->
                val row = LinearLayout(context).apply { orientation = HORIZONTAL }
                KeyboardEmoji.gridRow(rowEmojis).forEach { emoji ->
                    val cell = if (emoji.isEmpty()) {
                        View(context)
                    } else {
                        TextView(context).apply {
                            text = emoji
                            textSize = 23f
                            gravity = Gravity.CENTER
                            includeFontPadding = false
                            setBackgroundResource(R.drawable.emoji_cell_background)
                            isClickable = true
                            contentDescription = emoji
                            setOnClickListener {
                                tapFeedback()
                                listener?.onText(emoji)
                            }
                        }
                    }
                    row.addView(
                        cell,
                        LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f),
                    )
                }
                gridContent.addView(
                    row,
                    LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        emojiCellHeight,
                    ).apply {
                        if (rowIndex > 0) topMargin = dp(4)
                    },
                )
            }
        emojiGrid.addView(
            ScrollView(context).apply {
                isVerticalScrollBarEnabled = false
                overScrollMode = View.OVER_SCROLL_NEVER
                addView(gridContent)
            },
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        for (position in 0 until emojiCategoryBar.childCount) {
            emojiCategoryBar.getChildAt(position).setBackgroundResource(
                if (position == emojiCategoryIndex) {
                    R.drawable.segment_active_background
                } else {
                    R.drawable.emoji_category_background
                },
            )
        }
        emojiCategoryScroll.post {
            val chip = emojiCategoryBar.getChildAt(emojiCategoryIndex) ?: return@post
            val centered = chip.left + chip.width / 2 - emojiCategoryScroll.width / 2
            emojiCategoryScroll.smoothScrollTo(centered.coerceAtLeast(0), 0)
        }
    }

    private fun emojiStartsWithGlyph(emoji: String): Boolean =
        emojiGlyphSupport.getOrPut(emoji) {
            try {
                val paint = android.text.TextPaint().apply {
                    typeface = regularTypeface
                    textSize = 64f
                }
                paint.hasGlyph(emoji)
            } catch (_: Exception) {
                false
            }
        }

    private fun buildBackKey(): View {
        val key = FrameLayout(context).apply {
            setBackgroundResource(R.drawable.key_white_background)
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(R.string.kb_panel_voice)
            setOnClickListener {
                tapFeedback()
                showPanel(Panel.VOICE)
            }
        }
        key.addView(
            ImageView(context).apply {
                setImageResource(R.drawable.ic_back)
                imageTintList = ColorStateList.valueOf(color(R.color.key_white_text))
            },
            FrameLayout.LayoutParams(dp(22), dp(22), Gravity.CENTER),
        )
        return key
    }

    private fun symbolIconKey(iconRes: Int, descriptionRes: Int, action: () -> Unit): FrameLayout {
        val key = FrameLayout(context).apply {
            setBackgroundResource(R.drawable.key_background)
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(descriptionRes)
            setOnClickListener {
                tapFeedback()
                action()
            }
        }
        key.addView(
            ImageView(context).apply {
                setImageResource(iconRes)
                imageTintList = ColorStateList.valueOf(color(R.color.key_text))
            },
            FrameLayout.LayoutParams(dp(26), dp(26), Gravity.CENTER),
        )
        return key
    }

    private fun symbolTextKey(label: String, textSize: Float): TextView =
        TextView(context).apply {
            text = label
            this.textSize = textSize
            typeface = regularTypeface
            letterSpacing = 0.01f
            gravity = Gravity.CENTER
            includeFontPadding = false
            setTextColor(color(R.color.key_text))
            setBackgroundResource(R.drawable.key_background)
            isClickable = true
            isFocusable = true
            contentDescription = label
        }

    private fun buildSpaceKey(): CenterGlyphTextView {
        val key = CenterGlyphTextView(context).apply {
            text = context.getString(R.string.key_space)
            textSize = 13f
            typeface = regularTypeface
            gravity = Gravity.CENTER
            includeFontPadding = false
            setTextColor(color(R.color.ink_secondary))
            setBackgroundResource(R.drawable.key_background)
            isClickable = true
            isFocusable = true
            contentDescription = context.getString(R.string.key_space_trackpad)
        }
        val touch = SpaceKeyTouch(key)
        symbolSpaceTouch = touch
        key.setOnTouchListener(touch)
        return key
    }

    private fun symbolKeyParams(weight: Float): LinearLayout.LayoutParams =
        LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, weight).apply {
            marginStart = dp(3)
            marginEnd = dp(3)
        }

    private fun rowParams(top: Boolean): LinearLayout.LayoutParams =
        LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f).apply {
            if (top) topMargin = dp(7)
        }

    // MARK: - Mode menu

    private fun handleBrandTouch(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                if (modeMenuLayer != null) {
                    dismissModeMenu()
                    brandTouchActive = false
                    brandLongPressTriggered = false
                    brandTouchCancelled = true
                    return true
                }
                brandTouchActive = true
                brandLongPressTriggered = false
                brandTouchCancelled = false
                brandDownX = event.rawX
                brandDownY = event.rawY
                brandButton.isPressed = true
                repeatHandler.postDelayed(brandLongPress, BRAND_LONG_PRESS_MS)
                return true
            }

            MotionEvent.ACTION_MOVE -> {
                if (brandLongPressTriggered) {
                    highlightModeAt(event.rawX, event.rawY)
                    return true
                }
                if (!brandTouchActive) return true
                if (kotlin.math.abs(event.rawX - brandDownX) > dp(10) ||
                    kotlin.math.abs(event.rawY - brandDownY) > dp(10)
                ) {
                    brandTouchCancelled = true
                    brandTouchActive = false
                    brandButton.isPressed = false
                    repeatHandler.removeCallbacks(brandLongPress)
                }
                return true
            }

            MotionEvent.ACTION_UP -> {
                repeatHandler.removeCallbacks(brandLongPress)
                brandButton.isPressed = false
                val longPressed = brandLongPressTriggered
                val cancelled = brandTouchCancelled
                if (longPressed) {
                    val selected = highlightedModeIndex
                    if (selected >= 0) {
                        activateModeRow(selected)
                    } else {
                        setModeMenuHighlight(-1)
                    }
                } else if (!cancelled) {
                    tapFeedback()
                    showModeMenu()
                }
                resetBrandTouch()
                return true
            }

            MotionEvent.ACTION_CANCEL -> {
                repeatHandler.removeCallbacks(brandLongPress)
                brandButton.isPressed = false
                resetBrandTouch()
                return true
            }
        }
        return false
    }

    private fun resetBrandTouch() {
        brandTouchActive = false
        brandLongPressTriggered = false
        brandTouchCancelled = false
    }

    private fun updateBrandLabel() {
        if (!::brandModeLabel.isInitialized) return
        val label = selectedMode.label(context)
        brandModeLabel.text = label
        brandButton.contentDescription =
            context.getString(R.string.kb_mode_menu) + " · " + label
    }

    private fun showModeMenu() {
        if (recording || processing || modeMenuLayer != null) return
        if (!::panelHost.isInitialized) return

        val layer = FrameLayout(context).apply {
            clipChildren = false
            clipToPadding = false
        }
        val outsideTapCatcher = View(context).apply {
            isClickable = true
            setOnClickListener { dismissModeMenu() }
        }
        layer.addView(
            outsideTapCatcher,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )

        val content = LinearLayout(context).apply {
            orientation = VERTICAL
        }
        availableModes.forEachIndexed { index, mode ->
            content.addView(buildModeRow(mode, index))
        }
        content.addView(
            View(context).apply { setBackgroundColor(color(R.color.keyboard_divider)) },
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(1)).apply {
                topMargin = dp(4)
                bottomMargin = dp(4)
            },
        )
        content.addView(
            buildMenuActionRow(R.drawable.ic_gear, context.getString(R.string.settings)) {
                dismissModeMenu()
                listener?.onSettings()
            },
        )
        content.addView(
            buildMenuActionRow(
                R.drawable.ic_keyboard_hide,
                context.getString(R.string.key_hide_keyboard),
            ) {
                dismissModeMenu()
                listener?.onHideKeyboard()
            },
        )

        val menuWidth = dp(236)
        content.measure(
            View.MeasureSpec.makeMeasureSpec(menuWidth - dp(12), View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
        )
        val availableHeight = (panelHost.height.takeIf { it > 0 } ?: dp(300)) - dp(8)
        val menuHeight = (content.measuredHeight + dp(12))
            .coerceAtMost(availableHeight.coerceAtLeast(dp(160)))

        val panel = FrameLayout(context).apply {
            setBackgroundResource(R.drawable.mode_menu_background)
            clipToOutline = true
            elevation = dp(10).toFloat()
            isClickable = true
        }
        val scroller = ScrollView(context).apply {
            isVerticalScrollBarEnabled = true
            overScrollMode = View.OVER_SCROLL_NEVER
            clipToPadding = true
            isFillViewport = true
            setPadding(dp(6), dp(6), dp(6), dp(6))
            addView(
                content,
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.WRAP_CONTENT,
                ),
            )
        }
        panel.addView(
            scroller,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        layer.addView(
            panel,
            FrameLayout.LayoutParams(
                menuWidth,
                menuHeight,
                Gravity.TOP or Gravity.START,
            ).apply {
                marginStart = dp(2)
                topMargin = dp(4)
            },
        )
        modeMenuPanel = panel
        modeMenuLayer = layer
        panelHost.addView(
            layer,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
    }

    private fun dismissModeMenu() {
        repeatHandler.removeCallbacks(brandLongPress)
        val layer = modeMenuLayer ?: return
        modeMenuLayer = null
        modeMenuPanel = null
        modeMenuRows.clear()
        highlightedModeIndex = -1
        (layer.parent as? android.view.ViewGroup)?.removeView(layer)
    }

    private fun buildModeRow(mode: ModeDefinition, index: Int): View {
        val row = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(12), 0, dp(12), 0)
            setBackgroundResource(R.drawable.mode_menu_item_background)
            isClickable = true
            isFocusable = true
        }
        val label = TextView(context).apply {
            text = mode.label(context)
            textSize = 15f
            typeface = regularTypeface
            includeFontPadding = false
            setTextColor(color(R.color.ink))
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        row.addView(
            label,
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f),
        )
        val check = ImageView(context).apply {
            setImageResource(R.drawable.ic_check)
            imageTintList = ColorStateList.valueOf(color(R.color.accent_blue))
            visibility = if (mode.id == selectedMode.id) View.VISIBLE else View.INVISIBLE
        }
        row.addView(check, LinearLayout.LayoutParams(dp(17), dp(17)))
        row.alpha = if (!mode.usesTextModel || hasLlm) 1f else 0.4f
        row.setOnClickListener { activateModeRow(index) }
        row.layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            dp(40),
        )
        modeMenuRows += ModeMenuRow(mode, row)
        return row
    }

    private fun activateModeRow(index: Int) {
        val item = modeMenuRows.getOrNull(index) ?: return
        if (item.mode.usesTextModel && !hasLlm) {
            Toast.makeText(context, R.string.mode_needs_text_model, Toast.LENGTH_SHORT).show()
            return
        }
        setModeMenuHighlight(-1)
        selectMode(item.mode)
        dismissModeMenu()
    }

    private fun highlightModeAt(rawX: Float, rawY: Float) {
        val panel = modeMenuPanel ?: return
        val panelLocation = IntArray(2)
        panel.getLocationOnScreen(panelLocation)
        val insidePanel =
            rawX >= panelLocation[0] &&
                rawX <= panelLocation[0] + panel.width &&
                rawY >= panelLocation[1] &&
                rawY <= panelLocation[1] + panel.height
        var found = -1
        if (insidePanel) {
            modeMenuRows.forEachIndexed { index, item ->
                val location = IntArray(2)
                item.view.getLocationOnScreen(location)
                val top = location[1]
                val bottom = top + item.view.height
                if (rawY >= top && rawY <= bottom) found = index
            }
        }
        setModeMenuHighlight(found)
    }

    private fun setModeMenuHighlight(index: Int) {
        if (index == highlightedModeIndex) return
        highlightedModeIndex = index
        modeMenuRows.forEachIndexed { rowIndex, item ->
            item.view.setBackgroundResource(
                if (rowIndex == index) {
                    R.drawable.mode_menu_item_highlight
                } else {
                    R.drawable.mode_menu_item_background
                },
            )
        }
    }

    private fun buildMenuActionRow(iconRes: Int, label: String, action: () -> Unit): View {
        val row = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(12), 0, dp(12), 0)
            setBackgroundResource(R.drawable.mode_menu_item_background)
            isClickable = true
            isFocusable = true
            setOnClickListener {
                tapFeedback()
                action()
            }
        }
        row.addView(
            ImageView(context).apply {
                setImageResource(iconRes)
                imageTintList = ColorStateList.valueOf(color(R.color.ink_secondary))
            },
            LinearLayout.LayoutParams(dp(18), dp(18)).apply { marginEnd = dp(10) },
        )
        row.addView(
            TextView(context).apply {
                text = label
                textSize = 15f
                typeface = regularTypeface
                includeFontPadding = false
                setTextColor(color(R.color.ink))
            },
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f),
        )
        row.layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            dp(40),
        )
        return row
    }

    // MARK: - Touch keys

    private inner class DeleteKeyTouch(
        private val allowClear: Boolean,
        private val onArmedChanged: (Boolean) -> Unit = {},
    ) : View.OnTouchListener {
        private var active = false
        private var armed = false
        private var repeated = false
        private var downY = 0f
        private var startedAt = 0L
        private var pressedView: View? = null

        private val start = object : Runnable {
            override fun run() {
                if (!active || armed) return
                repeated = true
                startedAt = SystemClock.uptimeMillis()
                listener?.onDelete()
                repeatHandler.postDelayed(repeat, repeatInterval(startedAt))
            }
        }

        private val repeat = object : Runnable {
            override fun run() {
                if (!active || armed) return
                listener?.onDelete()
                repeatHandler.postDelayed(this, repeatInterval(startedAt))
            }
        }

        override fun onTouch(view: View, event: MotionEvent): Boolean {
            if (recording || processing) return false
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    active = true
                    armed = false
                    repeated = false
                    downY = event.rawY
                    pressedView = view
                    view.isPressed = true
                    tapFeedback()
                    listener?.onDelete()
                    repeatHandler.postDelayed(start, KEY_REPEAT_DELAY_MS)
                }

                MotionEvent.ACTION_MOVE -> {
                    if (allowClear && !armed && event.rawY - downY < -dp(36)) {
                        armed = true
                        active = false
                        repeatHandler.removeCallbacks(start)
                        repeatHandler.removeCallbacks(repeat)
                        onArmedChanged(true)
                    }
                }

                MotionEvent.ACTION_UP -> {
                    val wasArmed = armed
                    cancel()
                    if (wasArmed) listener?.onClear()
                }

                MotionEvent.ACTION_CANCEL -> cancel()
            }
            return true
        }

        fun cancel() {
            active = false
            armed = false
            repeated = false
            pressedView?.isPressed = false
            pressedView = null
            repeatHandler.removeCallbacks(start)
            repeatHandler.removeCallbacks(repeat)
            onArmedChanged(false)
        }
    }

    private inner class SpaceKeyTouch(
        private val key: CenterGlyphTextView,
    ) : View.OnTouchListener {
        private var pressed = false
        private var tracking = false
        private var repeated = false
        private var downX = 0f
        private var lastX = 0f
        private var pendingTravel = 0f
        private var startedAt = 0L

        private val start = object : Runnable {
            override fun run() {
                if (!pressed || tracking) return
                repeated = true
                startedAt = SystemClock.uptimeMillis()
                listener?.onSpace()
                repeatHandler.postDelayed(repeat, repeatInterval(startedAt))
            }
        }

        private val repeat = object : Runnable {
            override fun run() {
                if (!pressed || tracking) return
                listener?.onSpace()
                repeatHandler.postDelayed(this, repeatInterval(startedAt))
            }
        }

        override fun onTouch(view: View, event: MotionEvent): Boolean {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    pressed = true
                    tracking = false
                    repeated = false
                    downX = event.rawX
                    lastX = downX
                    pendingTravel = 0f
                    repeatHandler.postDelayed(start, KEY_REPEAT_DELAY_MS)
                    tapFeedback()
                }

                MotionEvent.ACTION_MOVE -> {
                    if (!pressed) return true
                    if (!tracking && kotlin.math.abs(event.rawX - downX) > dp(12)) {
                        tracking = true
                        lastX = event.rawX
                        pendingTravel = 0f
                        repeatHandler.removeCallbacks(start)
                        repeatHandler.removeCallbacks(repeat)
                        key.text = null
                        key.showGlyph(
                            R.drawable.ic_cursor_move,
                            dp(22),
                            color(R.color.key_text),
                        )
                    }
                    if (tracking) {
                        val step = dp(CURSOR_STEP_DP).toFloat()
                        pendingTravel += event.rawX - lastX
                        lastX = event.rawX
                        val steps = (pendingTravel / step).toInt().coerceIn(
                            -MAX_CURSOR_STEPS_PER_EVENT,
                            MAX_CURSOR_STEPS_PER_EVENT,
                        )
                        if (steps != 0) {
                            listener?.onCursorMove(steps)
                            pendingTravel = (pendingTravel - steps * step)
                                .coerceIn(-step, step)
                            detentFeedback()
                        }
                    }
                }

                MotionEvent.ACTION_UP -> {
                    val wasTracking = tracking
                    val wasRepeated = repeated
                    cancel()
                    if (!wasTracking && !wasRepeated) listener?.onSpace()
                }

                MotionEvent.ACTION_CANCEL -> cancel()
            }
            return true
        }

        fun cancel() {
            pressed = false
            tracking = false
            repeated = false
            repeatHandler.removeCallbacks(start)
            repeatHandler.removeCallbacks(repeat)
            key.clearGlyph()
            key.text = context.getString(R.string.key_space)
        }
    }

    private fun cancelDeleteRepeat() {
        voiceDeleteTouch?.cancel()
        emojiDeleteTouch?.cancel()
    }

    private fun cancelSpaceRepeat() {
        symbolSpaceTouch?.cancel()
    }

    private fun repeatInterval(startedAt: Long): Long =
        KeyRepeatTiming.interval(SystemClock.uptimeMillis() - startedAt)

    // MARK: - State helpers

    private fun finishState() {
        recording = false
        processing = false
        locked = false
        cancelArmed = false
        lockArmed = false
        sendArmed = false
        cancelDeleteRepeat()
        restoreMic()
        voiceActionOverlay.visibility = View.VISIBLE
        setPartial("")
        placeholderText.visibility = View.GONE
        correctionAvailable = false
        leftKey.visibility = View.GONE
        rightKey.visibility = View.GONE
        applyIdleChrome()
        updateTranscript()
        updateChrome()
        updateMicDescription()
    }

    private fun applyIdleChrome() {
        if (::brandButton.isInitialized) {
            brandButton.alpha = 1f
        }
    }

    private fun updateTranscript() {
        val hasText = partialText.text.isNotBlank()
        partialText.visibility = if (hasText) View.VISIBLE else View.GONE
        placeholderText.visibility =
            if (!hasText && processing) View.VISIBLE else View.GONE
        val showCorrection = !recording && !processing && correctionAvailable
        transcriptScroll.visibility =
            if ((hasText || recording || processing) && !showCorrection) View.VISIBLE else View.GONE
    }

    private fun updateMicDescription() {
        if (!::micFrame.isInitialized) return
        micFrame.contentDescription = context.getString(
            when {
                processing -> R.string.kb_processing
                recording && locked -> R.string.kb_locked
                recording -> R.string.kb_recording
                else -> R.string.kb_idle_ready
            },
        )
    }

    private fun restoreMic() {
        if (::micGlyph.isInitialized) {
            micGlyph.visibility = View.VISIBLE
            micGlyph.iconTint = color(R.color.mic_icon)
            micGlyph.stop()
        }
        if (::micProgress.isInitialized) micProgress.visibility = View.GONE
        if (::sendButton.isInitialized) {
            sendButton.visibility = View.GONE
            sendButton.alpha = 0f
            sendButton.scaleX = 0.82f
            sendButton.scaleY = 0.82f
        }
        if (::micCircle.isInitialized) {
            micCircle.setBackgroundResource(R.drawable.mic_circle)
            micCircle.scaleX = 1f
            micCircle.scaleY = 1f
        }
        if (::micFrame.isInitialized) micFrame.alpha = 1f
        cancelArmed = false
        lockArmed = false
        sendArmed = false
    }

    private fun setMicRecordingAppearance() {
        micCircle.visibility = View.VISIBLE
        micCircle.setBackgroundResource(R.drawable.mic_circle_recording)
        micGlyph.visibility = View.VISIBLE
        micGlyph.iconTint = color(R.color.mic_record_icon)
        micGlyph.start()
        micProgress.visibility = View.GONE
        updateMicLayerOrder()
    }

    private fun setMicProcessingAppearance() {
        micCircle.visibility = View.VISIBLE
        micCircle.setBackgroundResource(R.drawable.mic_circle_processing)
        micGlyph.stop()
        micGlyph.iconTint = color(R.color.mic_processing_icon)
        micGlyph.visibility = View.VISIBLE
        micProgress.indeterminateTintList =
            ColorStateList.valueOf(color(R.color.mic_processing_spinner))
        micProgress.visibility = View.VISIBLE
        updateMicLayerOrder()
    }

    private fun updateMicLayerOrder() {
        if (!::micCircle.isInitialized || !::micGlyph.isInitialized) {
            return
        }
        micCircle.bringToFront()
        if (::micProgress.isInitialized) micProgress.bringToFront()
        micGlyph.bringToFront()
    }

    private fun tapFeedback() {
        if (AppSettings.keyHaptics(context)) {
            performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
        }
        keySoundFeedback()
    }

    private fun detentFeedback() {
        if (AppSettings.keyHaptics(context)) {
            performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
        }
    }

    private fun keySoundFeedback() {
        if (AppSettings.keySounds(context)) {
            audioManager?.playSoundEffect(AudioManager.FX_KEYPRESS_STANDARD)
        }
    }

    // MARK: - Mic

    private fun buildMic(): View {
        micFrame = FrameLayout(context).apply {
            isClickable = true
            isFocusable = true
            clipChildren = false
            contentDescription = context.getString(R.string.kb_idle_ready)
            setOnClickListener {
                listener?.onMicDown()
                listener?.onMicUp(false, false, false, true)
            }
        }
        micCircle = View(context).apply {
            setBackgroundResource(R.drawable.mic_circle)
            elevation = dp(5).toFloat()
        }
        micFrame.addView(
            micCircle,
            FrameLayout.LayoutParams(micCircleSize, micCircleSize, Gravity.CENTER),
        )

        micGlyph = RecordingMicView(context).apply {
            idleTint = color(R.color.mic_icon)
            activeTint = color(R.color.mic_record_icon)
            capsuleSurfaceColor = color(R.color.mic_record_surface)
            levelFillColor = color(R.color.mic_record_fill)
            elevation = dp(6).toFloat()
        }
        micFrame.addView(
            micGlyph,
            FrameLayout.LayoutParams(micIconSize, micIconSize, Gravity.CENTER),
        )

        micProgress = ProgressBar(
            context,
            null,
            android.R.attr.progressBarStyleSmall,
        ).apply {
            indeterminateTintList = ColorStateList.valueOf(color(R.color.mic_icon))
            elevation = dp(6).toFloat()
            visibility = View.GONE
        }
        micFrame.addView(
            micProgress,
            FrameLayout.LayoutParams(dp(44), dp(44), Gravity.CENTER),
        )

        micFrame.setOnTouchListener { _, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = event.rawX
                    downY = event.rawY
                    downAt = SystemClock.elapsedRealtime()
                    setHoldZones(false, false, false)
                    listener?.onMicDown()
                    true
                }

                MotionEvent.ACTION_MOVE -> {
                    if (!recording) return@setOnTouchListener true
                    val dx = event.rawX - downX
                    val dy = downY - event.rawY
                    val send =
                        sendSupported && dy > dp(56) && dy > kotlin.math.abs(dx)
                    val cancel = !send && dx < -dp(56)
                    val lock = !send && !locked && dx > dp(56)
                    if (cancel != cancelArmed || lock != lockArmed || send != sendArmed) {
                        tapFeedback()
                        setHoldZones(cancel, lock, send)
                        listener?.onMicMove(cancel)
                    }
                    true
                }

                MotionEvent.ACTION_UP -> {
                    val quick = SystemClock.elapsedRealtime() - downAt < 250
                    listener?.onMicUp(cancelArmed, lockArmed, sendArmed, quick)
                    setHoldZones(false, false, false)
                    true
                }

                MotionEvent.ACTION_CANCEL -> {
                    listener?.onMicUp(true, false, false, false)
                    setHoldZones(false, false, false)
                    true
                }

                else -> false
            }
        }
        return micFrame
    }

    private fun applyRecordingSideKeys() {
        if (!::leftKey.isInitialized) return
        leftKey.setContent(R.drawable.ic_close, R.string.key_cancel)
        leftKey.setDanger(cancelArmed)
        leftKey.setEnabledState(true)
        leftKey.setOnTouchListener(null)
        leftKey.setOnClickListener {
            tapFeedback()
            listener?.onCancelRecording()
        }

        if (locked) {
            rightKey.setContent(R.drawable.ic_check, R.string.key_done)
            rightKey.setDanger(false)
            rightKey.setOnClickListener {
                tapFeedback()
                listener?.onFinishRecording()
            }
        } else {
            rightKey.setContent(R.drawable.ic_lock, R.string.key_lock)
            rightKey.setDanger(lockArmed)
            rightKey.setOnClickListener {
                tapFeedback()
                listener?.onLockRecording()
            }
        }
        rightKey.setEnabledState(true)
        rightKey.setOnTouchListener(null)
    }

    // MARK: - Metrics

    private val compact: Boolean
        get() = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE

    private val topBarHeight: Int
        get() = dp(if (compact) 40 else 48)

    private val emojiBottomRowHeight: Int
        get() = dp(if (compact) 36 else 46)

    private val emojiCellHeight: Int
        get() = dp(if (compact) 38 else 46)

    private val voiceActionButtonSize: Int
        get() = dp(if (compact) 36 else 44)

    private val voiceActionBandHeight: Int
        get() = dp(if (compact) 44 else 54)

    private val micFrameSize: Int
        get() = dp(if (compact) 68 else 96)

    private val micCircleSize: Int
        get() = dp(if (compact) 58 else 80)

    private val micIconSize: Int
        get() = dp(if (compact) 23 else 31)

    private val sideKeyWidth: Int
        get() = dp(if (compact) 46 else 60)

    private val sideKeyHeight: Int
        get() = dp(if (compact) 42 else 58)

    private fun bodyHeightPx(): Int {
        val config = resources.configuration
        val height = if (compact) {
            (config.screenHeightDp * 0.55f).coerceIn(215f, 290f)
        } else {
            (config.screenHeightDp * 0.39f).coerceIn(280f, 370f)
        }
        return dp(height.toInt())
    }

    private fun applyWindowHeight() {
        val extraNav = (navigationInset - dp(24)).coerceAtLeast(0)
        val params = layoutParams as? FrameLayout.LayoutParams
            ?: FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                bodyHeightPx() + dp(BOTTOM_GAP_DP) + extraNav,
            )
        params.height = bodyHeightPx() + dp(BOTTOM_GAP_DP) + extraNav
        layoutParams = params
    }

    private fun applyInsetPadding() {
        setPadding(
            dp(12),
            dp(2),
            dp(12),
            dp(6) + navigationInset + dp(SYSTEM_TOOLS_ROOM_DP),
        )
    }

    private fun color(id: Int): Int = ContextCompat.getColor(context, id)

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    private companion object {
        /** Free strip under the keys for the system's own keyboard switcher. */
        const val SYSTEM_TOOLS_ROOM_DP = 22

        /** Extra window height that keeps the keys clear of the system switcher. */
        const val BOTTOM_GAP_DP = 12

        /** Hold this long on the mode chip to open the mode menu for dragging. */
        const val BRAND_LONG_PRESS_MS = 320L

        /** Hold this long before delete or space starts repeating. */
        const val KEY_REPEAT_DELAY_MS = 400L

        /** One character per this much sideways travel on the space bar. */
        const val CURSOR_STEP_DP = 18
        const val MAX_CURSOR_STEPS_PER_EVENT = 3
    }
}
