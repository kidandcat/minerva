package com.kidandcat.minerva

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.SweepGradient
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.animation.AccelerateInterpolator
import android.view.animation.DecelerateInterpolator
import android.view.animation.LinearInterpolator
import android.view.animation.OvershootInterpolator
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import java.util.Locale

/** Snapshot pushed from Dart (RemoteHome) to render the floating assistant overlay. */
data class AssistOverlayState(
    val paired: Boolean = true,
    val ready: Boolean = false,
    val mode: String = "idle",
    val wake: Boolean = false,
    val foreignVoice: Boolean = false,
    val micMuted: Boolean = false,
    val muted: Boolean = false,
    val activity: String = "",
    val lastHeard: String = "",
    val linkNote: String = "",
    val error: String? = null,
    val assistantName: String = "Minerva",
    val workers: Int = 0,
    val multiHostCount: Int = 1,
    val activeHostName: String? = null,
    val locale: String = Locale.getDefault().language,
    val needsMicPermission: Boolean = false,
) {
    val isSpanish: Boolean get() = locale.lowercase(Locale.ROOT).startsWith("es")

    companion object {
        fun fromMap(map: Map<String, Any?>): AssistOverlayState = AssistOverlayState(
            paired = map["paired"] as? Boolean ?: true,
            ready = map["ready"] as? Boolean ?: false,
            mode = (map["mode"] as? String)?.ifEmpty { "idle" } ?: "idle",
            wake = map["wake"] as? Boolean ?: false,
            foreignVoice = map["foreignVoice"] as? Boolean ?: false,
            micMuted = map["micMuted"] as? Boolean ?: false,
            muted = map["muted"] as? Boolean ?: false,
            activity = (map["activity"] as? String).orEmpty(),
            lastHeard = (map["lastHeard"] as? String).orEmpty(),
            linkNote = (map["linkNote"] as? String).orEmpty(),
            error = map["error"] as? String,
            assistantName = (map["assistantName"] as? String)?.ifBlank { "Minerva" } ?: "Minerva",
            workers = (map["workers"] as? Number)?.toInt() ?: 0,
            multiHostCount = (map["multiHostCount"] as? Number)?.toInt() ?: 1,
            activeHostName = map["activeHostName"] as? String,
            locale = (map["locale"] as? String)?.ifBlank { Locale.getDefault().language } ?: Locale.getDefault().language,
            needsMicPermission = map["needsMicPermission"] as? Boolean ?: false,
        )
    }
}

/**
 * Gemini-style floating bottom overlay rendered inside Android's [VoiceInteractionSession].
 *
 * Floats cleanly at the bottom of the screen over any app or the lock screen without leaving the
 * active app, featuring Minerva's animated audio-reactive orb, live status/transcript line,
 * swipe-down & tap-outside dismissal, mic toggle, expand-to-app, and smart post-speech auto-fade.
 */
class AssistOverlayView(
    context: Context,
    private val levelProvider: () -> Pair<Float, Float>,
    private val onToggleMic: () -> Unit,
    private val onConfirmOwner: () -> Unit,
    private val onExpand: () -> Unit,
    private val onDismissRequested: () -> Unit,
) : FrameLayout(context) {

    private val dp = resources.displayMetrics.density
    private val main = Handler(Looper.getMainLooper())

    private val scrimView: View
    private val sheetCard: AssistSheetCard
    private val statusDot: View
    private val titleText: TextView
    private val badgeText: TextView
    private val orbView: AssistOrbView
    private val subtitleText: TextView
    private val actionChip: TextView

    private var state = AssistOverlayState()
    private var bottomInsetPx = 0
    private var dismissing = false
    private var hasSpokenInSession = false
    private var autoDismissScheduled = false

    // Swipe-down-to-dismiss gesture state.
    private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
    private var dragStartY = 0f
    private var dragging = false

    private val autoDismissRunnable = Runnable {
        autoDismissScheduled = false
        if (!dismissing && isAttachedToWindow) {
            // If the user is actively speaking a follow-up right as the timer fires, keep open.
            val (mic, out) = levelProvider()
            if (mic > FOLLOWUP_MIC_THRESHOLD || out > 0.03f || state.mode != "idle") {
                return@Runnable
            }
            animateOut(onDismissRequested)
        }
    }

    private val voiceWatchRunnable = object : Runnable {
        override fun run() {
            if (!autoDismissScheduled || dismissing) return
            val (mic, out) = levelProvider()
            if (mic > FOLLOWUP_MIC_THRESHOLD || out > 0.03f || state.mode != "idle") {
                cancelAutoDismiss()
                return
            }
            main.postDelayed(this, 180L)
        }
    }

    init {
        isClickable = true
        isFocusable = true
        clipChildren = false
        clipToPadding = false

        // Subtle bottom-weighted dark vignette so the underlying app remains clearly visible above.
        scrimView = View(context).apply {
            background = GradientDrawable(
                GradientDrawable.Orientation.BOTTOM_TOP,
                intArrayOf(0xB8050309.toInt(), 0x5206040B.toInt(), Color.TRANSPARENT),
            )
            alpha = 0f
            setOnClickListener { animateOut(onDismissRequested) }
        }
        addView(scrimView, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))

        sheetCard = AssistSheetCard(context).apply {
            isClickable = true
            isFocusable = true
            elevation = 16f * dp
        }
        val cardMarginH = (14 * dp).toInt()
        val cardMarginB = (12 * dp).toInt()
        val cardParams = LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
            gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            setMargins(cardMarginH, 0, cardMarginH, cardMarginB)
        }
        addView(sheetCard, cardParams)

        val content = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding((18 * dp).toInt(), (10 * dp).toInt(), (18 * dp).toInt(), (18 * dp).toInt())
        }
        sheetCard.addView(content, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))

        // Drag handle pill.
        val handle = View(context).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = 3f * dp
                setColor(0x40FFFFFF)
            }
        }
        content.addView(
            handle,
            LinearLayout.LayoutParams((36 * dp).toInt(), (4 * dp).toInt()).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                bottomMargin = (10 * dp).toInt()
            },
        )

        // Header row: status dot + assistant name + mode pill | expand button + close button.
        val header = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        content.addView(header, LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))

        statusDot = View(context).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(AssistOrbView.ACCENT_PRIMARY)
            }
        }
        header.addView(
            statusDot,
            LinearLayout.LayoutParams((8 * dp).toInt(), (8 * dp).toInt()).apply {
                marginEnd = (8 * dp).toInt()
            },
        )

        titleText = TextView(context).apply {
            text = "Minerva"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        }
        header.addView(
            titleText,
            LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
                marginEnd = (8 * dp).toInt()
            },
        )

        badgeText = TextView(context).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding((9 * dp).toInt(), (3 * dp).toInt(), (9 * dp).toInt(), (3 * dp).toInt())
        }
        header.addView(badgeText, LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))

        // Spacer pushing action buttons right.
        header.addView(View(context), LinearLayout.LayoutParams(0, 1, 1f))

        val expandBtn = AssistIconButton(context, AssistIconButton.Kind.EXPAND).apply {
            contentDescription = if (state.isSpanish) "Abrir Minerva" else "Open Minerva"
            setOnClickListener {
                cancelAutoDismiss()
                performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY)
                onExpand()
            }
        }
        header.addView(
            expandBtn,
            LinearLayout.LayoutParams((36 * dp).toInt(), (36 * dp).toInt()).apply {
                marginEnd = (8 * dp).toInt()
            },
        )

        val closeBtn = AssistIconButton(context, AssistIconButton.Kind.CLOSE).apply {
            contentDescription = if (state.isSpanish) "Cerrar" else "Close"
            setOnClickListener {
                cancelAutoDismiss()
                performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY)
                animateOut(onDismissRequested)
            }
        }
        header.addView(closeBtn, LinearLayout.LayoutParams((36 * dp).toInt(), (36 * dp).toInt()))

        // Focal animated Minerva Orb (tap to toggle mic mute).
        orbView = AssistOrbView(context, levelProvider).apply {
            isClickable = true
            isFocusable = true
            setOnClickListener {
                cancelAutoDismiss()
                performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY)
                animate().scaleX(0.92f).scaleY(0.92f).setDuration(80)
                    .withEndAction {
                        animate().scaleX(1f).scaleY(1f).setDuration(180)
                            .setInterpolator(OvershootInterpolator(2.0f)).start()
                    }
                    .start()
                onToggleMic()
            }
        }
        val orbSize = (118 * dp).toInt()
        content.addView(
            orbView,
            LinearLayout.LayoutParams(orbSize, orbSize).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                topMargin = (2 * dp).toInt()
            },
        )

        // Live status / transcript line.
        subtitleText = TextView(context).apply {
            setTextColor(0xD8FFFFFF.toInt())
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            gravity = Gravity.CENTER
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            setLineSpacing(2f * dp, 1f)
        }
        content.addView(
            subtitleText,
            LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
                topMargin = (2 * dp).toInt()
                leftMargin = (8 * dp).toInt()
                rightMargin = (8 * dp).toInt()
            },
        )

        // Conditional action chip ("Soy yo" or "Abrir Minerva" when unpaired/mic permission required).
        actionChip = TextView(context).apply {
            visibility = GONE
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            setTextColor(Color.WHITE)
            setPadding((16 * dp).toInt(), (8 * dp).toInt(), (16 * dp).toInt(), (8 * dp).toInt())
            gravity = Gravity.CENTER
        }
        content.addView(
            actionChip,
            LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                topMargin = (12 * dp).toInt()
            },
        )

        // Swipe-down-to-dismiss on the floating card.
        sheetCard.setOnTouchListener { _, ev -> handleCardTouch(ev) }

        // Keep clear of Android's bottom navigation/gesture bar.
        setOnApplyWindowInsetsListener { _, insets ->
            bottomInsetPx = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                insets.getInsets(WindowInsets.Type.systemBars()).bottom
            } else {
                @Suppress("DEPRECATION")
                insets.systemWindowInsetBottom
            }
            applyCardBottomMargin()
            insets
        }

        renderState(state)
    }

    private fun applyCardBottomMargin() {
        val lp = sheetCard.layoutParams as? LayoutParams ?: return
        val marginB = (12 * dp).toInt() + bottomInsetPx
        if (lp.bottomMargin != marginB) {
            lp.bottomMargin = marginB
            sheetCard.layoutParams = lp
        }
    }

    private fun handleCardTouch(ev: MotionEvent): Boolean {
        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                cancelAutoDismiss()
                dragStartY = ev.rawY
                dragging = false
                return false
            }
            MotionEvent.ACTION_MOVE -> {
                val dy = ev.rawY - dragStartY
                if (!dragging && dy > touchSlop) {
                    dragging = true
                }
                if (dragging) {
                    val clamped = dy.coerceAtLeast(0f)
                    sheetCard.translationY = clamped
                    val progress = (clamped / (180f * dp)).coerceIn(0f, 1f)
                    sheetCard.alpha = 1f - progress * 0.55f
                    scrimView.alpha = 1f - progress * 0.85f
                    return true
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                if (dragging) {
                    val dy = ev.rawY - dragStartY
                    dragging = false
                    if (dy > 72f * dp) {
                        animateOut(onDismissRequested)
                    } else {
                        sheetCard.animate().translationY(0f).alpha(1f).setDuration(180)
                            .setInterpolator(DecelerateInterpolator()).start()
                        scrimView.animate().alpha(1f).setDuration(180).start()
                    }
                    return true
                }
            }
        }
        return false
    }

    fun resetSession(initialState: AssistOverlayState = AssistOverlayState()) {
        dismissing = false
        hasSpokenInSession = false
        cancelAutoDismiss()
        state = initialState
        renderState(state)
    }

    fun updateState(next: AssistOverlayState) {
        val prevMode = state.mode
        state = next
        if (next.mode == "speaking") {
            hasSpokenInSession = true
            cancelAutoDismiss()
        } else if (next.mode == "thinking" || next.mode == "listening") {
            cancelAutoDismiss()
        } else if (hasSpokenInSession && prevMode == "speaking" && next.mode == "idle" && next.ready && !next.micMuted && next.error == null) {
            scheduleAutoDismiss()
        }
        renderState(next)
    }

    private fun scheduleAutoDismiss() {
        cancelAutoDismiss()
        autoDismissScheduled = true
        main.postDelayed(autoDismissRunnable, POST_SPEECH_DISMISS_MS)
        main.postDelayed(voiceWatchRunnable, 220L)
    }

    fun cancelAutoDismiss() {
        autoDismissScheduled = false
        main.removeCallbacks(autoDismissRunnable)
        main.removeCallbacks(voiceWatchRunnable)
    }

    private fun renderState(s: AssistOverlayState) {
        val es = s.isSpanish
        val accent = when {
            s.muted -> AssistOrbView.ACCENT_MUTED
            s.micMuted -> AssistOrbView.ACCENT_MIC_MUTED
            s.wake -> AssistOrbView.ACCENT_WAKE
            !s.ready -> AssistOrbView.ACCENT_PRIMARY
            s.mode == "speaking" -> AssistOrbView.ACCENT_PRIMARY
            s.mode == "thinking" -> AssistOrbView.ACCENT_PRIMARY
            else -> AssistOrbView.ACCENT_SECONDARY
        }

        val dotColor = when {
            s.error != null || s.needsMicPermission -> 0xFFFF5252.toInt()
            !s.paired -> 0xFFFFB74D.toInt()
            s.muted -> AssistOrbView.ACCENT_MUTED
            s.micMuted -> AssistOrbView.ACCENT_MIC_MUTED
            !s.ready -> AssistOrbView.ACCENT_PRIMARY
            s.wake -> AssistOrbView.ACCENT_WAKE_2
            s.mode == "speaking" -> AssistOrbView.ACCENT_PRIMARY
            else -> 0xFF4ADE80.toInt()
        }
        (statusDot.background as? GradientDrawable)?.setColor(dotColor)

        titleText.text = if (s.multiHostCount > 1 && !s.activeHostName.isNullOrBlank()) {
            "${s.assistantName} · ${s.activeHostName}"
        } else {
            s.assistantName
        }

        val badgeLabel = when {
            s.needsMicPermission -> if (es) "Micrófono" else "Microphone"
            !s.paired -> if (es) "Sin vincular" else "Not paired"
            !s.ready -> if (es) "Conectando…" else "Connecting…"
            s.muted -> if (es) "Silenciada" else "Muted"
            s.micMuted -> if (es) "Micro silenciado" else "Mic muted"
            s.mode == "speaking" -> if (es) "Hablando" else "Speaking"
            s.mode == "thinking" -> if (es) "Pensando…" else "Thinking…"
            s.wake -> if (es) "Di «${s.assistantName}»" else "Say “${s.assistantName}”"
            else -> if (es) "Escuchando" else "Listening"
        }
        badgeText.text = badgeLabel
        badgeText.setTextColor(accent)
        badgeText.background = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = 12f * dp
            setColor(AssistOrbView.withAlpha(accent, 0x26))
            setStroke((1 * dp).toInt().coerceAtLeast(1), AssistOrbView.withAlpha(accent, 0x70))
        }

        orbView.updateState(
            mode = s.mode,
            ready = s.ready,
            wake = s.wake,
            micMuted = s.micMuted,
            muted = s.muted,
            workers = s.workers,
        )
        orbView.contentDescription = when {
            s.micMuted -> if (es) "Micro silenciado, toca para activar" else "Mic muted, tap to unmute"
            else -> if (es) "Toca para silenciar el micrófono" else "Tap to mute microphone"
        }

        sheetCard.setPalette(
            primary = when {
                s.muted -> AssistOrbView.ACCENT_MUTED
                s.micMuted -> AssistOrbView.ACCENT_MIC_MUTED
                s.wake -> AssistOrbView.ACCENT_WAKE
                else -> AssistOrbView.ACCENT_PRIMARY
            },
            secondary = when {
                s.muted -> AssistOrbView.ACCENT_MUTED_2
                s.micMuted -> AssistOrbView.ACCENT_MIC_MUTED_2
                s.wake -> AssistOrbView.ACCENT_WAKE_2
                else -> AssistOrbView.ACCENT_SECONDARY
            },
            energetic = s.mode == "thinking" || s.mode == "speaking" || !s.ready,
        )

        val subtitle = when {
            s.needsMicPermission -> if (es) "Minerva necesita permiso de micrófono para escucharte." else "Minerva needs microphone permission to listen."
            !s.paired -> if (es) "Abre Minerva para vincularla con tu ordenador." else "Open Minerva to pair with your computer."
            !s.error.isNullOrBlank() -> s.error
            !s.ready -> s.linkNote.ifBlank { if (es) "Conectando con el ordenador…" else "Connecting to your computer…" }
            s.muted -> if (es) "El sonido del ordenador está silenciado." else "The computer's audio is muted."
            s.micMuted -> if (es) "Toca el orbe para activar el micrófono" else "Tap the orb to unmute the microphone"
            s.activity.isNotBlank() -> s.activity
            s.lastHeard.isNotBlank() -> "“${s.lastHeard}”"
            s.wake -> if (es) "Empieza diciendo «${s.assistantName}»…" else "Start with “${s.assistantName}”…"
            else -> if (es) "Te escucho…" else "Listening…"
        }
        subtitleText.text = subtitle
        subtitleText.setTextColor(
            when {
                s.error != null || s.needsMicPermission -> 0xFFFF8A80.toInt()
                s.activity.isNotBlank() -> AssistOrbView.lerpColor(Color.WHITE, accent, 0.35f)
                s.lastHeard.isNotBlank() -> 0xF0FFFFFF.toInt()
                else -> 0xB8FFFFFF.toInt()
            },
        )

        // Conditional action chip.
        when {
            s.needsMicPermission || !s.paired -> {
                actionChip.visibility = VISIBLE
                actionChip.text = if (es) "Abrir Minerva" else "Open Minerva"
                actionChip.background = pillDrawable(AssistOrbView.ACCENT_PRIMARY, 0x38, 0xA0)
                actionChip.setOnClickListener {
                    cancelAutoDismiss()
                    onExpand()
                }
            }
            s.ready && s.foreignVoice && !s.muted -> {
                actionChip.visibility = VISIBLE
                actionChip.text = if (es) "Soy yo" else "It's me"
                actionChip.background = pillDrawable(0xFF5690FF.toInt(), 0x3A, 0xA8)
                actionChip.setOnClickListener {
                    cancelAutoDismiss()
                    performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY)
                    onConfirmOwner()
                }
            }
            else -> {
                actionChip.visibility = GONE
                actionChip.setOnClickListener(null)
            }
        }
    }

    private fun pillDrawable(color: Int, fillAlpha: Int, strokeAlpha: Int) = GradientDrawable().apply {
        shape = GradientDrawable.RECTANGLE
        cornerRadius = 18f * dp
        setColor(AssistOrbView.withAlpha(color, fillAlpha))
        setStroke((1 * dp).toInt().coerceAtLeast(1), AssistOrbView.withAlpha(color, strokeAlpha))
    }

    fun animateIn() {
        dismissing = false
        sheetCard.animate().setListener(null)
        sheetCard.animate().cancel()
        scrimView.animate().cancel()
        orbView.animate().cancel()

        sheetCard.translationY = 140f * dp
        sheetCard.alpha = 0f
        orbView.scaleX = 0.84f
        orbView.scaleY = 0.84f
        scrimView.alpha = 0f

        orbView.startAnimationLoop()
        sheetCard.startBorderGlow()

        scrimView.animate()
            .alpha(1f)
            .setDuration(220)
            .setInterpolator(DecelerateInterpolator())
            .start()
        sheetCard.animate()
            .translationY(0f)
            .alpha(1f)
            .setDuration(260)
            .setInterpolator(DecelerateInterpolator(1.8f))
            .start()
        orbView.animate()
            .scaleX(1f)
            .scaleY(1f)
            .setDuration(300)
            .setInterpolator(OvershootInterpolator(1.3f))
            .start()
    }

    fun animateOut(onComplete: () -> Unit) {
        if (dismissing) return
        dismissing = true
        cancelAutoDismiss()
        sheetCard.animate().cancel()
        scrimView.animate().cancel()

        scrimView.animate()
            .alpha(0f)
            .setDuration(170)
            .setInterpolator(AccelerateInterpolator())
            .start()
        sheetCard.animate()
            .translationY(120f * dp)
            .alpha(0f)
            .setDuration(180)
            .setInterpolator(AccelerateInterpolator(1.4f))
            .setListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    sheetCard.animate().setListener(null)
                    orbView.stopAnimationLoop()
                    sheetCard.stopBorderGlow()
                    onComplete()
                }
            })
            .start()
    }

    fun stopEffects() {
        cancelAutoDismiss()
        orbView.stopAnimationLoop()
        sheetCard.stopBorderGlow()
    }

    override fun onDetachedFromWindow() {
        stopEffects()
        super.onDetachedFromWindow()
    }

    private companion object {
        const val POST_SPEECH_DISMISS_MS = 5000L
        const val FOLLOWUP_MIC_THRESHOLD = 0.08f
    }
}

/**
 * Floating dark-glass bottom card with an animated Gemini-style luminous gradient rim.
 */
private class AssistSheetCard(context: Context) : FrameLayout(context) {
    private val dp = resources.displayMetrics.density
    private val radius = 28f * dp
    private val rect = RectF()
    private val clipPath = Path()

    private val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.6f * dp
    }
    private val topGlowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 3.2f * dp
    }

    private var primaryColor = AssistOrbView.ACCENT_PRIMARY
    private var secondaryColor = AssistOrbView.ACCENT_SECONDARY
    private var glowAngle = 0f
    private var glowAnimator: ValueAnimator? = null

    init {
        setWillNotDraw(false)
    }

    fun setPalette(primary: Int, secondary: Int, energetic: Boolean) {
        primaryColor = primary
        secondaryColor = secondary
        glowAnimator?.duration = if (energetic) 2600L else 5200L
        invalidate()
    }

    fun startBorderGlow() {
        if (glowAnimator != null) return
        glowAnimator = ValueAnimator.ofFloat(0f, 360f).apply {
            duration = 4600L
            repeatCount = ValueAnimator.INFINITE
            interpolator = LinearInterpolator()
            addUpdateListener {
                glowAngle = it.animatedValue as Float
                invalidate()
            }
            start()
        }
    }

    fun stopBorderGlow() {
        glowAnimator?.cancel()
        glowAnimator = null
    }

    override fun onDetachedFromWindow() {
        stopBorderGlow()
        super.onDetachedFromWindow()
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        bgPaint.shader = LinearGradient(
            0f,
            0f,
            0f,
            h.toFloat(),
            intArrayOf(0xF5150F24.toInt(), 0xFA0A0711.toInt()),
            null,
            Shader.TileMode.CLAMP,
        )
        clipPath.reset()
        rect.set(0f, 0f, w.toFloat(), h.toFloat())
        clipPath.addRoundRect(rect, radius, radius, Path.Direction.CW)
    }

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 0f || h <= 0f) return

        rect.set(0f, 0f, w, h)
        canvas.drawRoundRect(rect, radius, radius, bgPaint)

        // Subtle luminous top aura inside the card.
        val inset = 1f * dp
        rect.set(inset, inset, w - inset, h - inset)
        val cx = w * 0.5f
        val cy = h * 0.5f
        val sweep = SweepGradient(
            cx,
            cy,
            intArrayOf(
                AssistOrbView.withAlpha(primaryColor, 0xCC),
                AssistOrbView.withAlpha(secondaryColor, 0xE6),
                AssistOrbView.withAlpha(primaryColor, 0x45),
                AssistOrbView.withAlpha(secondaryColor, 0x30),
                AssistOrbView.withAlpha(primaryColor, 0xCC),
            ),
            floatArrayOf(0f, 0.25f, 0.52f, 0.78f, 1f),
        )
        val matrix = android.graphics.Matrix().apply { setRotate(glowAngle - 90f, cx, cy) }
        sweep.setLocalMatrix(matrix)
        borderPaint.shader = sweep
        canvas.drawRoundRect(rect, radius - inset, radius - inset, borderPaint)

        // Soft top-edge highlight band (Gemini signature shimmer).
        topGlowPaint.shader = LinearGradient(
            0f,
            0f,
            w,
            0f,
            intArrayOf(
                Color.TRANSPARENT,
                AssistOrbView.withAlpha(secondaryColor, 0x66),
                AssistOrbView.withAlpha(primaryColor, 0x88),
                Color.TRANSPARENT,
            ),
            floatArrayOf(0.08f, 0.36f, 0.68f, 0.92f),
            Shader.TileMode.CLAMP,
        )
        canvas.save()
        canvas.clipPath(clipPath)
        canvas.drawLine(radius * 0.6f, 1.5f * dp, w - radius * 0.6f, 1.5f * dp, topGlowPaint)
        canvas.restore()
    }
}

/** Crisp circular dark-glass icon button (Expand or Close) drawn directly with Canvas strokes. */
private class AssistIconButton(context: Context, private val kind: Kind) : View(context) {
    enum class Kind { EXPAND, CLOSE }

    private val dp = resources.displayMetrics.density
    private val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = 0x1AFFFFFF
    }
    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1f * dp
        color = 0x26FFFFFF
    }
    private val iconPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.75f * dp
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
        color = 0xE6FFFFFF.toInt()
    }

    init {
        isClickable = true
        isFocusable = true
    }

    override fun setPressed(pressed: Boolean) {
        super.setPressed(pressed)
        bgPaint.color = if (pressed) 0x36FFFFFF else 0x1AFFFFFF
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        val cx = width * 0.5f
        val cy = height * 0.5f
        val r = (minOf(width, height) * 0.5f) - 1f * dp
        canvas.drawCircle(cx, cy, r, bgPaint)
        canvas.drawCircle(cx, cy, r, strokePaint)

        val d = 5.4f * dp
        when (kind) {
            Kind.CLOSE -> {
                canvas.drawLine(cx - d, cy - d, cx + d, cy + d, iconPaint)
                canvas.drawLine(cx + d, cy - d, cx - d, cy + d, iconPaint)
            }
            Kind.EXPAND -> {
                // Diagonal open-in-full arrows (top-right and bottom-left).
                val head = 3.6f * dp
                canvas.drawLine(cx - d, cy + d, cx + d, cy - d, iconPaint)
                // Top-right corner arrowhead.
                canvas.drawLine(cx + d - head, cy - d, cx + d, cy - d, iconPaint)
                canvas.drawLine(cx + d, cy - d, cx + d, cy - d + head, iconPaint)
                // Bottom-left corner arrowhead.
                canvas.drawLine(cx - d, cy + d - head, cx - d, cy + d, iconPaint)
                canvas.drawLine(cx - d, cy + d, cx - d + head, cy + d, iconPaint)
            }
        }
    }
}
