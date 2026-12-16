package com.kidandcat.minerva

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.SweepGradient
import android.view.Choreographer
import android.view.View
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin

/**
 * 60fps custom-Canvas Minerva orb for the floating Android assistant overlay.
 *
 * Mirrors Minerva's presence palette (violet #A87CFF, ice blue #4FD8FF, wake blue #3D7BFF,
 * mic-muted amber #FFC23D, muted red #FF2A2A, worker amber #FFAE42) and reacts directly to
 * live echo-cancelled mic and TTS audio levels from [VoiceAudio].
 */
class AssistOrbView(
    context: Context,
    private val levelProvider: () -> Pair<Float, Float>,
) : View(context), Choreographer.FrameCallback {

    private var mode: String = "idle"
    private var ready: Boolean = false
    private var wake: Boolean = false
    private var micMuted: Boolean = false
    private var muted: Boolean = false
    private var workers: Int = 0

    // Animated state.
    private var running = false
    private var lastFrameNs = 0L
    private var timeSec = 0f
    private var spinDeg = 0f
    private var smoothMic = 0f
    private var smoothOut = 0f
    private var thinkBlend = 0f
    private var speakBlend = 0f
    private var currentPrimary = ACCENT_PRIMARY
    private var currentSecondary = ACCENT_SECONDARY

    private val bloomPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val corePaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val highlightPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
    }
    private val workerOrbitPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        color = withAlpha(ACCENT_WORKER, 0x55)
    }
    private val workerDotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = ACCENT_WORKER
    }
    private val iconPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
        color = Color.WHITE
    }
    private val arcRect = RectF()
    private val workerRect = RectF()

    fun updateState(
        mode: String,
        ready: Boolean,
        wake: Boolean,
        micMuted: Boolean,
        muted: Boolean,
        workers: Int,
    ) {
        this.mode = mode
        this.ready = ready
        this.wake = wake
        this.micMuted = micMuted
        this.muted = muted
        this.workers = workers.coerceIn(0, 4)
        if (!running && isAttachedToWindow && visibility == VISIBLE) startAnimationLoop()
    }

    fun startAnimationLoop() {
        if (running) return
        running = true
        lastFrameNs = 0L
        Choreographer.getInstance().postFrameCallback(this)
    }

    fun stopAnimationLoop() {
        if (!running) return
        running = false
        Choreographer.getInstance().removeFrameCallback(this)
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        if (visibility == VISIBLE) startAnimationLoop()
    }

    override fun onDetachedFromWindow() {
        stopAnimationLoop()
        super.onDetachedFromWindow()
    }

    override fun onVisibilityChanged(changedView: View, visibility: Int) {
        super.onVisibilityChanged(changedView, visibility)
        if (visibility == VISIBLE && isAttachedToWindow) {
            startAnimationLoop()
        } else {
            stopAnimationLoop()
        }
    }

    override fun doFrame(frameTimeNanos: Long) {
        if (!running) return
        val dt = if (lastFrameNs == 0L) 0.016f else ((frameTimeNanos - lastFrameNs) / 1_000_000_000f).coerceIn(0.001f, 0.05f)
        lastFrameNs = frameTimeNanos
        timeSec = (timeSec + dt) % 6283.185f

        val (rawMic, rawOut) = levelProvider()
        val effectiveMic = if (micMuted || muted || !ready) 0f else rawMic
        val effectiveOut = if (muted || !ready) 0f else rawOut

        val micRate = if (effectiveMic > smoothMic) 22f else 6f
        val outRate = if (effectiveOut > smoothOut) 24f else 7f
        smoothMic += (effectiveMic - smoothMic) * (1f - kotlin.math.exp(-dt * micRate))
        smoothOut += (effectiveOut - smoothOut) * (1f - kotlin.math.exp(-dt * outRate))

        val targetThink = if (mode == "thinking" || !ready) 1f else 0f
        val targetSpeak = if (mode == "speaking") 1f else 0f
        val blendStep = (dt * 6f).coerceAtMost(1f)
        thinkBlend += (targetThink - thinkBlend) * blendStep
        speakBlend += (targetSpeak - speakBlend) * blendStep

        val speed = 34f + thinkBlend * 140f + speakBlend * 52f + max(smoothMic, smoothOut) * 65f
        spinDeg = (spinDeg + dt * speed) % 360f

        val (targetP, targetS) = when {
            muted -> ACCENT_MUTED to ACCENT_MUTED_2
            micMuted -> ACCENT_MIC_MUTED to ACCENT_MIC_MUTED_2
            wake -> ACCENT_WAKE to ACCENT_WAKE_2
            else -> ACCENT_PRIMARY to ACCENT_SECONDARY
        }
        val colorStep = (dt * 7f).coerceAtMost(1f)
        currentPrimary = lerpColor(currentPrimary, targetP, colorStep)
        currentSecondary = lerpColor(currentSecondary, targetS, colorStep)

        invalidate()
        Choreographer.getInstance().postFrameCallback(this)
    }

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 0f || h <= 0f) return
        val cx = w * 0.5f
        val cy = h * 0.5f
        val dp = resources.displayMetrics.density
        val minSide = min(w, h)

        val energy = max(smoothMic, smoothOut)
        val breath = 0.5f + 0.5f * sin(timeSec * 2.4f)
        val baseRadius = minSide * 0.275f
        val coreRadius = baseRadius * (0.96f + 0.05f * breath + 0.16f * energy)

        val dominant = if (smoothMic > smoothOut && !wake && !micMuted && !muted) {
            lerpColor(currentPrimary, currentSecondary, (smoothMic * 0.85f).coerceIn(0f, 0.85f))
        } else {
            currentPrimary
        }

        // 1. Soft outer ambient bloom.
        val bloomRadius = coreRadius * (2.05f + 0.35f * energy + 0.15f * breath)
        bloomPaint.shader = RadialGradient(
            cx,
            cy,
            bloomRadius,
            intArrayOf(
                withAlpha(dominant, (0x66 + (0x44 * energy).toInt()).coerceIn(0, 0xCC)),
                withAlpha(currentSecondary, (0x26 + (0x24 * energy).toInt()).coerceIn(0, 0x88)),
                Color.TRANSPARENT,
            ),
            floatArrayOf(0.18f, 0.58f, 1f),
            Shader.TileMode.CLAMP,
        )
        canvas.drawCircle(cx, cy, bloomRadius, bloomPaint)

        // 2. Audio-reactive ripple halo rings.
        if (energy > 0.02f || speakBlend > 0.05f) {
            val rippleStrength = max(energy, speakBlend * 0.35f)
            for (i in 0..1) {
                val phase = (timeSec * 0.85f + i * 0.5f) % 1f
                val r = coreRadius * (1.12f + phase * (0.58f + 0.35f * rippleStrength))
                val alpha = ((1f - phase) * rippleStrength * 145f).toInt().coerceIn(0, 170)
                if (alpha > 4) {
                    ringPaint.shader = null
                    ringPaint.color = withAlpha(if (i == 0) currentSecondary else currentPrimary, alpha)
                    ringPaint.strokeWidth = (1.6f - phase * 0.8f) * dp
                    canvas.drawCircle(cx, cy, r, ringPaint)
                }
            }
        }

        // 3. Luminous counter-rotating orbital arcs (Gemini/Minerva energy shell).
        val shellRadius = coreRadius * (1.20f + 0.06f * breath + 0.08f * thinkBlend)
        arcRect.set(cx - shellRadius, cy - shellRadius, cx + shellRadius, cy + shellRadius)
        ringPaint.strokeWidth = (2.1f + 0.7f * thinkBlend + 0.6f * energy) * dp
        ringPaint.shader = SweepGradient(
            cx,
            cy,
            intArrayOf(
                Color.TRANSPARENT,
                withAlpha(currentSecondary, 0xB8),
                withAlpha(currentPrimary, 0xF0),
                withAlpha(Color.WHITE, 0xCC),
                Color.TRANSPARENT,
            ),
            floatArrayOf(0f, 0.25f, 0.55f, 0.78f, 1f),
        )
        canvas.save()
        canvas.rotate(spinDeg, cx, cy)
        val sweep1 = 155f + 65f * thinkBlend + 40f * energy
        canvas.drawArc(arcRect, 0f, sweep1, false, ringPaint)
        canvas.restore()

        val innerShell = coreRadius * 1.10f
        arcRect.set(cx - innerShell, cy - innerShell, cx + innerShell, cy + innerShell)
        ringPaint.strokeWidth = 1.3f * dp
        canvas.save()
        canvas.rotate(-spinDeg * 0.72f + 120f, cx, cy)
        canvas.drawArc(arcRect, 0f, 115f + 50f * thinkBlend, false, ringPaint)
        canvas.restore()
        ringPaint.shader = null

        // 4. Core plasma sphere with luminous specular heart.
        val driftX = cos(timeSec * 1.7f) * coreRadius * 0.18f
        val driftY = sin(timeSec * 1.3f) * coreRadius * 0.18f
        corePaint.shader = RadialGradient(
            cx + driftX - coreRadius * 0.18f,
            cy + driftY - coreRadius * 0.22f,
            coreRadius * 1.25f,
            intArrayOf(
                withAlpha(Color.WHITE, 0xF5),
                lerpColor(Color.WHITE, currentSecondary, 0.52f),
                currentPrimary,
                withAlpha(darken(currentPrimary, 0.32f), 0xE8),
            ),
            floatArrayOf(0f, 0.24f, 0.66f, 1f),
            Shader.TileMode.CLAMP,
        )
        canvas.drawCircle(cx, cy, coreRadius, corePaint)

        // Secondary opposing plasma lobe for organic depth.
        highlightPaint.shader = RadialGradient(
            cx - driftX + coreRadius * 0.22f,
            cy - driftY + coreRadius * 0.24f,
            coreRadius * 0.85f,
            intArrayOf(
                withAlpha(currentSecondary, (0x80 + (0x55 * energy).toInt()).coerceIn(0, 0xDD)),
                Color.TRANSPARENT,
            ),
            floatArrayOf(0f, 1f),
            Shader.TileMode.CLAMP,
        )
        canvas.drawCircle(cx, cy, coreRadius, highlightPaint)

        // Subtle crisp rim on the sphere.
        ringPaint.color = withAlpha(Color.WHITE, 0x3D)
        ringPaint.strokeWidth = 1f * dp
        canvas.drawCircle(cx, cy, coreRadius, ringPaint)

        // 5. Background worker satellites (amber orbit rings).
        if (workers > 0) {
            workerOrbitPaint.strokeWidth = 1.15f * dp
            for (k in 0 until workers) {
                val orbitRx = coreRadius * (1.42f + k * 0.12f)
                val orbitRy = orbitRx * 0.44f
                val tiltDeg = 22f + k * 42f
                val dir = if (k % 2 == 0) 1f else -1f
                val angle = (timeSec * (1.35f + k * 0.2f) * dir + k * 1.7f).toDouble()
                canvas.save()
                canvas.rotate(tiltDeg, cx, cy)
                workerRect.set(cx - orbitRx, cy - orbitRy, cx + orbitRx, cy + orbitRy)
                canvas.drawOval(workerRect, workerOrbitPaint)
                val sx = cx + (cos(angle) * orbitRx).toFloat()
                val sy = cy + (sin(angle) * orbitRy).toFloat()
                canvas.drawCircle(sx, sy, 2.7f * dp, workerDotPaint)
                canvas.restore()
            }
        }

        // 6. Clean mic-off glyph when mic is muted so tap-to-unmute is unmistakable.
        if (micMuted && !muted) {
            val s = coreRadius * 0.36f
            iconPaint.strokeWidth = 2.0f * dp
            iconPaint.color = withAlpha(Color.BLACK, 0xCC)
            drawMicOffGlyph(canvas, cx, cy, s)
        }
    }

    private fun drawMicOffGlyph(canvas: Canvas, cx: Float, cy: Float, s: Float) {
        // Capsule.
        val cw = s * 0.56f
        val ch = s * 0.95f
        arcRect.set(cx - cw * 0.5f, cy - ch * 0.65f, cx + cw * 0.5f, cy + ch * 0.35f)
        canvas.drawRoundRect(arcRect, cw * 0.5f, cw * 0.5f, iconPaint)
        // Stand arc.
        val aw = s * 1.05f
        arcRect.set(cx - aw * 0.5f, cy - aw * 0.45f, cx + aw * 0.5f, cy + aw * 0.55f)
        canvas.drawArc(arcRect, 12f, 156f, false, iconPaint)
        // Stem.
        canvas.drawLine(cx, cy + aw * 0.55f, cx, cy + aw * 0.88f, iconPaint)
        // Slash.
        canvas.drawLine(cx - s * 0.78f, cy - s * 0.72f, cx + s * 0.78f, cy + s * 0.82f, iconPaint)
    }

    companion object {
        const val ACCENT_PRIMARY = 0xFFA87CFF.toInt()
        const val ACCENT_SECONDARY = 0xFF4FD8FF.toInt()
        const val ACCENT_WAKE = 0xFF3D7BFF.toInt()
        const val ACCENT_WAKE_2 = 0xFF6FA8FF.toInt()
        const val ACCENT_MIC_MUTED = 0xFFFFC23D.toInt()
        const val ACCENT_MIC_MUTED_2 = 0xFF8A6D3B.toInt()
        const val ACCENT_MUTED = 0xFFFF2A2A.toInt()
        const val ACCENT_MUTED_2 = 0xFFFF6A3C.toInt()
        const val ACCENT_WORKER = 0xFFFFAE42.toInt()

        fun withAlpha(color: Int, alpha: Int): Int =
            (color and 0x00FFFFFF) or ((alpha.coerceIn(0, 255)) shl 24)

        fun lerpColor(a: Int, b: Int, t: Float): Int {
            val f = t.coerceIn(0f, 1f)
            val aa = Color.alpha(a) + ((Color.alpha(b) - Color.alpha(a)) * f).toInt()
            val ar = Color.red(a) + ((Color.red(b) - Color.red(a)) * f).toInt()
            val ag = Color.green(a) + ((Color.green(b) - Color.green(a)) * f).toInt()
            val ab = Color.blue(a) + ((Color.blue(b) - Color.blue(a)) * f).toInt()
            return Color.argb(aa, ar, ag, ab)
        }

        fun darken(color: Int, factor: Float): Int = Color.rgb(
            (Color.red(color) * factor).toInt().coerceIn(0, 255),
            (Color.green(color) * factor).toInt().coerceIn(0, 255),
            (Color.blue(color) * factor).toInt().coerceIn(0, 255),
        )
    }
}
