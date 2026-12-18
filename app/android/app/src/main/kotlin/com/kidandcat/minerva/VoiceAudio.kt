package com.kidandcat.minerva

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.EventChannel
import java.util.concurrent.Executor
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.math.max

internal enum class AudioModeState {
    NORMAL,
    IN_COMMUNICATION,
    CALL,
}

internal enum class FocusResult {
    GRANTED,
    DELAYED,
    FAILED,
}

internal enum class FocusEvent {
    GAIN,
    LOSS_TRANSIENT,
    LOSS_TRANSIENT_CAN_DUCK,
    LOSS,
}

internal fun classifyAudioMode(mode: Int, sdkInt: Int = Build.VERSION.SDK_INT): AudioModeState =
    when {
        mode == AudioManager.MODE_RINGTONE || mode == AudioManager.MODE_IN_CALL -> AudioModeState.CALL
        sdkInt >= Build.VERSION_CODES.R && mode == AudioManager.MODE_CALL_SCREENING -> AudioModeState.CALL
        sdkInt >= Build.VERSION_CODES.TIRAMISU &&
            (mode == AudioManager.MODE_CALL_REDIRECT || mode == AudioManager.MODE_COMMUNICATION_REDIRECT) ->
            AudioModeState.CALL
        mode == AudioManager.MODE_IN_COMMUNICATION -> AudioModeState.IN_COMMUNICATION
        else -> AudioModeState.NORMAL
    }

internal fun classifyFocusEvent(focusChange: Int): FocusEvent? =
    when (focusChange) {
        AudioManager.AUDIOFOCUS_GAIN,
        AudioManager.AUDIOFOCUS_GAIN_TRANSIENT,
        AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
        AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE,
        -> FocusEvent.GAIN
        AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> FocusEvent.LOSS_TRANSIENT
        AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> FocusEvent.LOSS_TRANSIENT_CAN_DUCK
        AudioManager.AUDIOFOCUS_LOSS -> FocusEvent.LOSS
        else -> null
    }

internal interface VoiceAudioPlatform {
    fun currentMode(): AudioModeState
    fun registerModeListener(onModeChanged: (AudioModeState) -> Unit)
    fun unregisterModeListener()
    fun requestCommunicationFocus(onFocusChanged: (FocusEvent) -> Unit): FocusResult
    fun requestPlaybackFocus(onFocusChanged: (FocusEvent) -> Unit): FocusResult
    fun abandonFocus()
    fun startDuplex(rate: Int): String
    fun startPlaybackOnly(rate: Int)
    fun stopMicReleaseCommunicationMode()
    fun stopAllHardware(releaseMode: Boolean)
    fun describeCurrent(): String
    fun onInterruptedChanged(active: Boolean, permanent: Boolean)
}

/**
 * Pure state machine governing Android audio focus, telephony/VoIP call yielding, and mic-mute
 * teardown for [VoiceAudio].
 *
 * Keeps `MODE_IN_COMMUNICATION` strictly while Minerva is actively listening (unmuted and not
 * interrupted), yields immediately to `MODE_NORMAL` with hardware released on incoming calls or
 * mute, and resumes cleanly when the call finishes unless the user muted Minerva manually.
 */
internal class VoiceAudioController(private val platform: VoiceAudioPlatform) {
    var started: Boolean = false
        private set
    var playRate: Int = 0
        private set
    var micMuted: Boolean = false
        private set
    var duplexActive: Boolean = false
        private set
    var playbackOnlyActive: Boolean = false
        private set

    private var holdingFocus = false
    private var holdingCommunicationFocus = false
    private var interruptedByFocus = false
    private var permanentFocusLoss = false
    private var focusLostDuringCallMode = false
    private var interruptedByMode = false
    private var reportedInterrupted = false
    private var reportedPermanent = false

    val isInterrupted: Boolean
        get() = interruptedByFocus || interruptedByMode

    fun start(rate: Int): String {
        if (started && rate == playRate) {
            if (duplexActive) return platform.describeCurrent()
            if (micMuted) return "android audio muted (idle)"
            if (isInterrupted) return deferredDescription()
            return activateDuplex(throwOnError = true)
        }

        if (started) {
            platform.stopAllHardware(releaseMode = duplexActive)
            duplexActive = false
            playbackOnlyActive = false
            playRate = rate
        } else {
            started = true
            playRate = rate
            interruptedByFocus = false
            permanentFocusLoss = false
            focusLostDuringCallMode = false
            interruptedByMode = false
            platform.registerModeListener(::onModeChanged)
        }

        if (platform.currentMode() == AudioModeState.CALL) {
            interruptedByMode = true
            emitInterrupted(active = true, permanent = false)
            return deferredDescription()
        }

        if (micMuted) {
            releaseFocusIfHeld()
            emitInterrupted(active = false, permanent = false)
            return "android audio muted (idle)"
        }

        return activateDuplex(throwOnError = true)
    }

    fun setMicMuted(muted: Boolean, isPlayingNow: Boolean) {
        if (micMuted == muted && (!started || muted || duplexActive || (isInterrupted && !permanentFocusLoss))) {
            return
        }
        micMuted = muted
        if (!started) return

        if (muted) {
            if (duplexActive) {
                duplexActive = false
                if (isPlayingNow) {
                    platform.stopMicReleaseCommunicationMode()
                    playbackOnlyActive = true
                } else {
                    platform.stopAllHardware(releaseMode = true)
                    releaseFocusIfHeld()
                }
            } else if (!playbackOnlyActive) {
                releaseFocusIfHeld()
                interruptedByFocus = false
                permanentFocusLoss = false
                focusLostDuringCallMode = false
                if (!interruptedByMode) {
                    emitInterrupted(active = false, permanent = false)
                }
            }
            return
        }

        // Unmuting explicitly recovers from a prior permanent focus loss (e.g. after a VoIP call).
        if (permanentFocusLoss) {
            interruptedByFocus = false
            permanentFocusLoss = false
            focusLostDuringCallMode = false
        }

        if (platform.currentMode() == AudioModeState.CALL) {
            interruptedByMode = true
            emitInterrupted(active = true, permanent = false)
            return
        } else if (interruptedByMode) {
            interruptedByMode = false
        }

        if (interruptedByFocus) {
            return
        }

        if (playbackOnlyActive) {
            platform.stopAllHardware(releaseMode = false)
            playbackOnlyActive = false
            releaseFocusIfHeld()
        }

        activateDuplex(throwOnError = false)
    }

    fun onFocusChanged(event: FocusEvent) {
        if (!started) return
        when (event) {
            FocusEvent.LOSS_TRANSIENT_CAN_DUCK -> {
                // Short notification ping or navigation prompt: keep voice session intact.
            }
            FocusEvent.LOSS_TRANSIENT -> {
                interruptedByFocus = true
                permanentFocusLoss = false
                // Keep our focus request registered so Android delivers AUDIOFOCUS_GAIN when the
                // incoming cellular or VoIP call ends.
                platform.stopAllHardware(releaseMode = true)
                duplexActive = false
                playbackOnlyActive = false
                emitInterrupted(active = true, permanent = false)
            }
            FocusEvent.LOSS -> {
                val inCall = interruptedByMode || platform.currentMode() == AudioModeState.CALL
                interruptedByFocus = true
                permanentFocusLoss = true
                if (inCall) {
                    interruptedByMode = true
                    focusLostDuringCallMode = true
                }
                platform.stopAllHardware(releaseMode = true)
                duplexActive = false
                playbackOnlyActive = false
                releaseFocusIfHeld()
                emitInterrupted(active = true, permanent = !inCall)
            }
            FocusEvent.GAIN -> {
                interruptedByFocus = false
                permanentFocusLoss = false
                focusLostDuringCallMode = false
                if (interruptedByMode && platform.currentMode() != AudioModeState.CALL) {
                    interruptedByMode = false
                }
                if (micMuted) {
                    releaseFocusIfHeld()
                    if (!interruptedByMode) {
                        emitInterrupted(active = false, permanent = false)
                    }
                    return
                }
                if (!interruptedByMode) {
                    activateDuplex(throwOnError = false)
                }
            }
        }
    }

    fun onModeChanged(mode: AudioModeState) {
        if (!started) return
        when (mode) {
            AudioModeState.CALL -> {
                interruptedByMode = true
                platform.stopAllHardware(releaseMode = true)
                duplexActive = false
                playbackOnlyActive = false
                emitInterrupted(active = true, permanent = false)
            }
            AudioModeState.NORMAL -> {
                if (!interruptedByMode) return
                interruptedByMode = false
                if (focusLostDuringCallMode) {
                    focusLostDuringCallMode = false
                    interruptedByFocus = false
                    permanentFocusLoss = false
                }
                if (micMuted) {
                    releaseFocusIfHeld()
                    emitInterrupted(active = false, permanent = false)
                } else if (!interruptedByFocus) {
                    activateDuplex(throwOnError = false)
                }
            }
            AudioModeState.IN_COMMUNICATION -> {
                // Either our own communication mode or another VoIP app's while we yielded via focus.
            }
        }
    }

    /** Ensures playback hardware is open for an incoming voice frame; returns false to drop it. */
    fun ensurePlaybackReady(): Boolean {
        if (!started || isInterrupted) return false
        if (duplexActive || playbackOnlyActive) return true
        if (platform.currentMode() == AudioModeState.CALL) {
            interruptedByMode = true
            emitInterrupted(active = true, permanent = false)
            return false
        }
        if (micMuted) {
            if (!holdingFocus) {
                val res = platform.requestPlaybackFocus(::onFocusChanged)
                if (res != FocusResult.GRANTED) return false
                holdingFocus = true
                holdingCommunicationFocus = false
            }
            try {
                platform.startPlaybackOnly(playRate)
                playbackOnlyActive = true
                return true
            } catch (_: Exception) {
                platform.stopAllHardware(releaseMode = true)
                releaseFocusIfHeld()
                return false
            }
        }
        activateDuplex(throwOnError = false)
        return duplexActive
    }

    /** Releases playback-only track and audio focus once speech drains while mic is muted. */
    fun onPlaybackDrained() {
        if (!started || !micMuted || !playbackOnlyActive) return
        platform.stopAllHardware(releaseMode = true)
        playbackOnlyActive = false
        releaseFocusIfHeld()
    }

    /** Retries opening full-duplex when returning to the foreground if audio is unmuted and clear. */
    fun onAppResumed() {
        if (!started || micMuted || duplexActive) return
        if (platform.currentMode() == AudioModeState.CALL) {
            interruptedByMode = true
            emitInterrupted(active = true, permanent = false)
            return
        }
        if (interruptedByMode) {
            interruptedByMode = false
            if (focusLostDuringCallMode) {
                focusLostDuringCallMode = false
                interruptedByFocus = false
                permanentFocusLoss = false
            }
        }
        if (!interruptedByFocus) {
            activateDuplex(throwOnError = false)
        }
    }

    fun release() {
        started = false
        platform.unregisterModeListener()
        platform.stopAllHardware(releaseMode = true)
        duplexActive = false
        playbackOnlyActive = false
        releaseFocusIfHeld()
        interruptedByFocus = false
        permanentFocusLoss = false
        focusLostDuringCallMode = false
        interruptedByMode = false
        reportedInterrupted = false
        reportedPermanent = false
    }

    private fun activateDuplex(throwOnError: Boolean): String {
        if (platform.currentMode() == AudioModeState.CALL) {
            interruptedByMode = true
            emitInterrupted(active = true, permanent = false)
            return deferredDescription()
        }
        if (!holdingFocus || !holdingCommunicationFocus) {
            releaseFocusIfHeld()
            when (platform.requestCommunicationFocus(::onFocusChanged)) {
                FocusResult.GRANTED -> {
                    holdingFocus = true
                    holdingCommunicationFocus = true
                    interruptedByFocus = false
                    permanentFocusLoss = false
                    focusLostDuringCallMode = false
                }
                FocusResult.DELAYED -> {
                    holdingFocus = true
                    holdingCommunicationFocus = true
                    interruptedByFocus = true
                    permanentFocusLoss = false
                    emitInterrupted(active = true, permanent = false)
                    return deferredDescription()
                }
                FocusResult.FAILED -> {
                    holdingFocus = false
                    holdingCommunicationFocus = false
                    interruptedByFocus = true
                    permanentFocusLoss = true
                    emitInterrupted(active = true, permanent = true)
                    return deferredDescription()
                }
            }
        }
        if (platform.currentMode() == AudioModeState.CALL) {
            interruptedByMode = true
            emitInterrupted(active = true, permanent = false)
            return deferredDescription()
        }
        return try {
            val desc = platform.startDuplex(playRate)
            duplexActive = true
            playbackOnlyActive = false
            emitInterrupted(active = false, permanent = false)
            desc
        } catch (e: Exception) {
            platform.stopAllHardware(releaseMode = true)
            duplexActive = false
            playbackOnlyActive = false
            releaseFocusIfHeld()
            if (throwOnError) throw e
            interruptedByFocus = true
            permanentFocusLoss = true
            emitInterrupted(active = true, permanent = true)
            deferredDescription()
        }
    }

    private fun releaseFocusIfHeld() {
        if (!holdingFocus) return
        holdingFocus = false
        holdingCommunicationFocus = false
        platform.abandonFocus()
    }

    private fun emitInterrupted(active: Boolean, permanent: Boolean) {
        val perm = active && permanent
        if (reportedInterrupted == active && reportedPermanent == perm) return
        reportedInterrupted = active
        reportedPermanent = perm
        platform.onInterruptedChanged(active, perm)
    }

    private fun deferredDescription(): String = when {
        interruptedByMode -> "android audio deferred (in call)"
        permanentFocusLoss -> "android audio deferred (focus lost)"
        interruptedByFocus -> "android audio deferred (focus delayed)"
        else -> "android audio idle"
    }
}

/**
 * The phone's voice engine, with the same contract as the macOS one (MainFlutterWindow.swift):
 * echo-cancelled 16 kHz mic chunks ("mic"), the samples being played ("out", for the presence
 * animation), "idle" when the playback queue drains or is stopped, and "interrupted" when a
 * cellular/VoIP call or audio focus loss suspends or restores the audio path.
 *
 * Uses `MODE_IN_COMMUNICATION` on the loudspeaker while actively listening so the phone's hardware
 * echo canceller lets the user talk over Minerva, and immediately drops back to `MODE_NORMAL` with
 * all audio hardware released on incoming calls or while the microphone is muted.
 */
class VoiceAudio(context: Context) : EventChannel.StreamHandler {
    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val main = Handler(Looper.getMainLooper())
    private val mainExecutor = Executor { runnable -> main.post(runnable) }
    private val stateLock = Any()
    private var sink: EventChannel.EventSink? = null

    private var record: AudioRecord? = null
    private var track: AudioTrack? = null
    private var aec: AcousticEchoCanceler? = null
    private var ns: NoiseSuppressor? = null
    private var activePlayRate = 0
    private var micThread: Thread? = null
    private var playThread: Thread? = null
    @Volatile private var micRunning = false
    @Volatile private var playRunning = false

    private var focusRequest: AudioFocusRequest? = null
    private var legacyFocusListener: AudioManager.OnAudioFocusChangeListener? = null
    private var modeChangedListener: Any? = null

    private val queue = LinkedBlockingQueue<FloatArray>()
    private val pauseLock = Object()
    @Volatile private var generation = 0
    @Volatile private var playing = false
    @Volatile private var paused = false

    /** When what was written to the track so far will have been heard (elapsedRealtime, ms). */
    @Volatile private var playEndsAt = 0L
    @Volatile private var pausedAt = 0L

    private val platform = object : VoiceAudioPlatform {
        override fun currentMode(): AudioModeState = classifyAudioMode(audioManager.mode)

        override fun registerModeListener(onModeChanged: (AudioModeState) -> Unit) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
            if (modeChangedListener != null) return
            val listener = AudioManager.OnModeChangedListener { mode ->
                synchronized(stateLock) {
                    onModeChanged(classifyAudioMode(mode))
                }
            }
            modeChangedListener = listener
            audioManager.addOnModeChangedListener(mainExecutor, listener)
        }

        override fun unregisterModeListener() {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
            val listener = modeChangedListener as? AudioManager.OnModeChangedListener ?: return
            modeChangedListener = null
            try {
                audioManager.removeOnModeChangedListener(listener)
            } catch (_: Exception) {
            }
        }

        override fun requestCommunicationFocus(onFocusChanged: (FocusEvent) -> Unit): FocusResult {
            val attrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()
            return requestFocusInternal(
                focusGain = AudioManager.AUDIOFOCUS_GAIN,
                attrs = attrs,
                legacyStream = AudioManager.STREAM_VOICE_CALL,
                acceptsDelayed = true,
                onFocusChanged = onFocusChanged,
            )
        }

        override fun requestPlaybackFocus(onFocusChanged: (FocusEvent) -> Unit): FocusResult {
            val usage = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                AudioAttributes.USAGE_ASSISTANT
            } else {
                AudioAttributes.USAGE_MEDIA
            }
            val attrs = AudioAttributes.Builder()
                .setUsage(usage)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()
            return requestFocusInternal(
                focusGain = AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
                attrs = attrs,
                legacyStream = AudioManager.STREAM_MUSIC,
                acceptsDelayed = false,
                onFocusChanged = onFocusChanged,
            )
        }

        override fun abandonFocus() {
            abandonFocusInternal()
        }

        override fun startDuplex(rate: Int): String = startDuplexHardwareLocked(rate)

        override fun startPlaybackOnly(rate: Int) = startPlaybackOnlyHardwareLocked(rate)

        override fun stopMicReleaseCommunicationMode() = stopMicAndReleaseModeLocked()

        override fun stopAllHardware(releaseMode: Boolean) = stopAllHardwareLocked(releaseMode)

        override fun describeCurrent(): String = describe()

        override fun onInterruptedChanged(active: Boolean, permanent: Boolean) {
            emit(mapOf("t" to "interrupted", "active" to active, "permanent" to permanent))
        }
    }

    private val controller = VoiceAudioController(platform)

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    private fun emit(event: Map<String, Any>) = main.post {
        sink?.success(event)
    }

    /** Starts (or restarts with a new playback rate) and describes the audio path. */
    fun start(rate: Int): String = synchronized(stateLock) {
        controller.start(rate)
    }

    /** Mutes or unmutes microphone capture, releasing `MODE_IN_COMMUNICATION` whenever muted. */
    fun setMicMuted(muted: Boolean) = synchronized(stateLock) {
        val isPlayingNow = playing || queue.isNotEmpty()
        controller.setMicMuted(muted, isPlayingNow)
    }

    /** Retries audio activation if the app returns to the foreground while unmuted and not in a call. */
    fun onAppResumed() = synchronized(stateLock) {
        controller.onAppResumed()
    }

    private fun requestFocusInternal(
        focusGain: Int,
        attrs: AudioAttributes,
        legacyStream: Int,
        acceptsDelayed: Boolean,
        onFocusChanged: (FocusEvent) -> Unit,
    ): FocusResult {
        abandonFocusInternal()
        val listener = AudioManager.OnAudioFocusChangeListener { change ->
            val event = classifyFocusEvent(change) ?: return@OnAudioFocusChangeListener
            synchronized(stateLock) {
                onFocusChanged(event)
            }
        }
        val result = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val req = AudioFocusRequest.Builder(focusGain)
                .setAudioAttributes(attrs)
                .setAcceptsDelayedFocusGain(acceptsDelayed)
                .setWillPauseWhenDucked(false)
                .setOnAudioFocusChangeListener(listener, main)
                .build()
            focusRequest = req
            audioManager.requestAudioFocus(req)
        } else {
            legacyFocusListener = listener
            @Suppress("DEPRECATION")
            audioManager.requestAudioFocus(listener, legacyStream, focusGain)
        }
        return when (result) {
            AudioManager.AUDIOFOCUS_REQUEST_GRANTED -> FocusResult.GRANTED
            AudioManager.AUDIOFOCUS_REQUEST_DELAYED -> FocusResult.DELAYED
            else -> {
                focusRequest = null
                legacyFocusListener = null
                FocusResult.FAILED
            }
        }
    }

    private fun abandonFocusInternal() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val req = focusRequest ?: return
            focusRequest = null
            try {
                audioManager.abandonAudioFocusRequest(req)
            } catch (_: Exception) {
            }
        } else {
            val listener = legacyFocusListener ?: return
            legacyFocusListener = null
            try {
                @Suppress("DEPRECATION")
                audioManager.abandonAudioFocus(listener)
            } catch (_: Exception) {
            }
        }
    }

    private fun startDuplexHardwareLocked(rate: Int): String {
        stopAllHardwareLocked(releaseMode = false)
        activePlayRate = rate
        audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
        @Suppress("DEPRECATION")
        audioManager.isSpeakerphoneOn = true

        val minRec = AudioRecord.getMinBufferSize(MIC_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_FLOAT)
        val rec = AudioRecord(
            MediaRecorder.AudioSource.VOICE_COMMUNICATION, MIC_RATE, AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_FLOAT, max(minRec, MIC_CHUNK * 4 * 4),
        )
        if (rec.state != AudioRecord.STATE_INITIALIZED) {
            rec.release()
            @Suppress("DEPRECATION")
            audioManager.isSpeakerphoneOn = false
            audioManager.mode = AudioManager.MODE_NORMAL
            throw IllegalStateException("the microphone could not be opened")
        }
        record = rec
        if (AcousticEchoCanceler.isAvailable()) {
            aec = AcousticEchoCanceler.create(rec.audioSessionId)?.also { it.enabled = true }
        }
        if (NoiseSuppressor.isAvailable()) {
            ns = NoiseSuppressor.create(rec.audioSessionId)?.also { it.enabled = true }
        }

        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
            .setSampleRate(rate)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
            .build()
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val minPlay = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_FLOAT)
        track = AudioTrack(attributes, format, max(minPlay, rate / 5 * 4), AudioTrack.MODE_STREAM, rec.audioSessionId)
            .also { it.play() }

        micRunning = true
        playRunning = true
        rec.startRecording()
        micThread = Thread({ micLoop(rec) }, "minerva-mic").also { it.start() }
        playThread = Thread(::playLoop, "minerva-play").also { it.start() }
        return describe()
    }

    private fun startPlaybackOnlyHardwareLocked(rate: Int) {
        stopAllHardwareLocked(releaseMode = false)
        activePlayRate = rate
        val usage = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            AudioAttributes.USAGE_ASSISTANT
        } else {
            AudioAttributes.USAGE_MEDIA
        }
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
            .setSampleRate(rate)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
            .build()
        val attributes = AudioAttributes.Builder()
            .setUsage(usage)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val minPlay = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_FLOAT)
        track = AudioTrack(
            attributes,
            format,
            max(minPlay, rate / 5 * 4),
            AudioTrack.MODE_STREAM,
            AudioManager.AUDIO_SESSION_ID_GENERATE,
        ).also { it.play() }

        playRunning = true
        playThread = Thread(::playLoop, "minerva-play").also { it.start() }
    }

    private fun stopMicAndReleaseModeLocked() {
        micRunning = false
        val rec = record
        record = null
        rec?.let {
            try {
                it.stop()
            } catch (_: IllegalStateException) {
            }
        }
        @Suppress("DEPRECATION")
        audioManager.isSpeakerphoneOn = false
        audioManager.mode = AudioManager.MODE_NORMAL

        val thread = micThread
        micThread = null
        if (thread != null && thread !== Thread.currentThread()) {
            try {
                thread.join(300)
            } catch (_: InterruptedException) {
            }
        }
        rec?.release()
        aec?.release()
        ns?.release()
        aec = null
        ns = null
    }

    private fun stopAllHardwareLocked(releaseMode: Boolean) {
        synchronized(pauseLock) {
            paused = false
            pausedAt = 0L
            pauseLock.notifyAll()
        }
        val wasPlaying = playing
        playing = false
        playEndsAt = 0L
        generation++
        queue.clear()

        micRunning = false
        playRunning = false

        val rec = record
        val trk = track
        record = null
        track = null

        // Stop blocking I/O and release MODE_IN_COMMUNICATION immediately before joining threads so
        // incoming cellular/VoIP ringtones and call audio are never delayed.
        rec?.let {
            try {
                it.stop()
            } catch (_: IllegalStateException) {
            }
        }
        trk?.let {
            try {
                it.pause()
                it.flush()
            } catch (_: IllegalStateException) {
            }
        }
        if (releaseMode) {
            @Suppress("DEPRECATION")
            audioManager.isSpeakerphoneOn = false
            audioManager.mode = AudioManager.MODE_NORMAL
        }

        val mt = micThread
        val pt = playThread
        micThread = null
        playThread = null
        val cur = Thread.currentThread()
        if (mt != null && mt !== cur) {
            try {
                mt.join(300)
            } catch (_: InterruptedException) {
            }
        }
        if (pt != null && pt !== cur) {
            try {
                pt.join(300)
            } catch (_: InterruptedException) {
            }
        }

        rec?.release()
        aec?.release()
        ns?.release()
        aec = null
        ns = null
        trk?.release()

        if (wasPlaying) {
            emit(mapOf("t" to "idle"))
        }
    }

    private fun describe() =
        "android mic ${MIC_RATE}Hz voice-communication aec=${aec?.enabled == true} ns=${ns?.enabled == true}, " +
            "play ${activePlayRate}Hz loudspeaker"

    private fun micLoop(rec: AudioRecord) {
        val buf = FloatArray(MIC_CHUNK)
        while (micRunning) {
            val n = try {
                rec.read(buf, 0, buf.size, AudioRecord.READ_BLOCKING)
            } catch (_: IllegalStateException) {
                break
            }
            if (n <= 0) {
                if (!micRunning) break
                continue
            }
            emit(mapOf("t" to "mic", "d" to buf.copyOf(n)))
        }
    }

    private fun waitWhilePaused() {
        synchronized(pauseLock) {
            while (paused && playRunning) {
                try {
                    pauseLock.wait(50)
                } catch (_: InterruptedException) {
                    break
                }
            }
        }
    }

    private fun playLoop() {
        while (playRunning) {
            waitWhilePaused()
            if (!playRunning) break
            val samples = queue.poll(30, TimeUnit.MILLISECONDS)
            if (samples == null) {
                if (playing && !paused && queue.isEmpty() && SystemClock.elapsedRealtime() >= playEndsAt) {
                    playing = false
                    emit(mapOf("t" to "idle"))
                    main.post { onPlaybackDrained() }
                }
                continue
            }
            val gen = generation
            val t = track ?: continue
            val rate = activePlayRate
            if (rate <= 0) continue
            var offset = 0
            // Small slices, so a stop() or pause() takes effect at once.
            while (offset < samples.size && playRunning && gen == generation) {
                waitWhilePaused()
                if (!playRunning || gen != generation) break
                val n = minOf(PLAY_SLICE, samples.size - offset)
                val slice = samples.copyOfRange(offset, offset + n)
                val written = try {
                    t.write(slice, 0, n, AudioTrack.WRITE_BLOCKING)
                } catch (_: IllegalStateException) {
                    break
                }
                if (written <= 0) break
                offset += written
                if (gen != generation) break
                val now = SystemClock.elapsedRealtime()
                playEndsAt = max(playEndsAt, now) + written * 1000L / rate
                emit(mapOf("t" to "out", "d" to slice, "sr" to rate))
            }
        }
    }

    private fun onPlaybackDrained() {
        synchronized(stateLock) {
            if (!playing && queue.isEmpty()) {
                controller.onPlaybackDrained()
            }
        }
    }

    fun play(samples: FloatArray) {
        if (samples.isEmpty()) return
        val ready = synchronized(stateLock) {
            if (!controller.ensurePlaybackReady()) {
                false
            } else {
                playing = true
                queue.offer(samples)
                true
            }
        }
        if (!ready) {
            emit(mapOf("t" to "idle"))
        }
    }

    /** Pauses playback without discarding queued audio so [resume] continues where it left off. */
    fun pause() {
        synchronized(pauseLock) {
            if (paused || !playing) return
            paused = true
            pausedAt = SystemClock.elapsedRealtime()
            try {
                track?.pause()
            } catch (_: IllegalStateException) {
            }
        }
    }

    /** Resumes playback paused by [pause]. */
    fun resume() {
        synchronized(pauseLock) {
            if (!paused) return
            if (pausedAt > 0L) {
                val delta = SystemClock.elapsedRealtime() - pausedAt
                if (delta > 0L) playEndsAt += delta
                pausedAt = 0L
            }
            paused = false
            try {
                track?.play()
            } catch (_: IllegalStateException) {
            }
            pauseLock.notifyAll()
        }
    }

    /** Drops everything queued or playing (barge-in). */
    fun stop() {
        synchronized(pauseLock) {
            paused = false
            pausedAt = 0L
            pauseLock.notifyAll()
        }
        generation++
        queue.clear()
        track?.let {
            try {
                it.pause()
                it.flush()
                it.play()
            } catch (_: IllegalStateException) {
            }
        }
        playEndsAt = 0
        playing = false
        emit(mapOf("t" to "idle"))
        main.post { onPlaybackDrained() }
    }

    fun release() = synchronized(stateLock) {
        controller.release()
    }

    private companion object {
        const val MIC_RATE = 16000
        const val MIC_CHUNK = 512 // 32 ms
        const val PLAY_SLICE = 2048
    }
}
