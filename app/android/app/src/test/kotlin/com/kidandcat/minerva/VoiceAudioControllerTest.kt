package com.kidandcat.minerva

import android.media.AudioManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

private class FakeVoiceAudioPlatform(
    var mode: AudioModeState = AudioModeState.NORMAL,
    var nextCommFocusResult: FocusResult = FocusResult.GRANTED,
    var nextPlaybackFocusResult: FocusResult = FocusResult.GRANTED,
    var failDuplexStart: Boolean = false,
) : VoiceAudioPlatform {
    val log = mutableListOf<String>()
    val interruptionEvents = mutableListOf<Pair<Boolean, Boolean>>()

    var modeListenerRegistered = false
    private var modeListener: ((AudioModeState) -> Unit)? = null
    private var focusListener: ((FocusEvent) -> Unit)? = null
    var focusHeld = false
    var inCommunicationMode = false
    var duplexOpen = false
    var playbackOnlyOpen = false

    override fun currentMode(): AudioModeState = mode

    override fun registerModeListener(onModeChanged: (AudioModeState) -> Unit) {
        modeListenerRegistered = true
        modeListener = onModeChanged
        log.add("registerModeListener")
    }

    override fun unregisterModeListener() {
        modeListenerRegistered = false
        modeListener = null
        log.add("unregisterModeListener")
    }

    override fun requestCommunicationFocus(onFocusChanged: (FocusEvent) -> Unit): FocusResult {
        log.add("requestCommFocus:$nextCommFocusResult")
        if (nextCommFocusResult != FocusResult.FAILED) {
            focusListener = onFocusChanged
            focusHeld = true
        }
        return nextCommFocusResult
    }

    override fun requestPlaybackFocus(onFocusChanged: (FocusEvent) -> Unit): FocusResult {
        log.add("requestPlaybackFocus:$nextPlaybackFocusResult")
        if (nextPlaybackFocusResult != FocusResult.FAILED) {
            focusListener = onFocusChanged
            focusHeld = true
        }
        return nextPlaybackFocusResult
    }

    override fun abandonFocus() {
        focusHeld = false
        focusListener = null
        log.add("abandonFocus")
    }

    override fun enterCommunicationMode() {
        inCommunicationMode = true
        mode = AudioModeState.IN_COMMUNICATION
        log.add("enterCommunicationMode")
    }

    override fun startDuplex(rate: Int): String {
        if (failDuplexStart) throw IllegalStateException("mic busy")
        duplexOpen = true
        playbackOnlyOpen = false
        inCommunicationMode = true
        mode = AudioModeState.IN_COMMUNICATION
        log.add("startDuplex:$rate")
        return "duplex:$rate"
    }

    override fun startPlaybackOnly(rate: Int) {
        duplexOpen = false
        playbackOnlyOpen = true
        inCommunicationMode = true
        mode = AudioModeState.IN_COMMUNICATION
        log.add("startPlaybackOnly:$rate")
    }

    override fun stopMicKeepCommunicationMode() {
        duplexOpen = false
        playbackOnlyOpen = true
        log.add("stopMicKeepMode")
    }

    override fun stopAllHardware(releaseMode: Boolean) {
        duplexOpen = false
        playbackOnlyOpen = false
        if (releaseMode) {
            inCommunicationMode = false
            if (mode == AudioModeState.IN_COMMUNICATION) mode = AudioModeState.NORMAL
        }
        log.add("stopAll:releaseMode=$releaseMode")
    }

    override fun describeCurrent(): String = "duplex-current"

    override fun onInterruptedChanged(active: Boolean, permanent: Boolean) {
        interruptionEvents.add(active to permanent)
        log.add("interrupted:$active:perm=$permanent")
    }

    fun dispatchFocus(event: FocusEvent) {
        focusListener?.invoke(event)
    }

    fun dispatchMode(newMode: AudioModeState) {
        mode = newMode
        modeListener?.invoke(newMode)
    }
}

class VoiceAudioControllerTest {
    @Test
    fun transientAudioFocusLossYieldsImmediatelyAndResumesOnGain() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        assertEquals("duplex:24000", ctrl.start(24000))
        assertTrue(ctrl.duplexActive)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)
        assertTrue(platform.modeListenerRegistered)

        // Incoming cellular or VoIP call takes transient audio focus.
        platform.dispatchFocus(FocusEvent.LOSS_TRANSIENT)
        assertFalse(ctrl.duplexActive)
        assertFalse(platform.duplexOpen)
        assertFalse(platform.inCommunicationMode)
        assertTrue(ctrl.isInterrupted)
        // Must keep focus request registered so Android delivers AUDIOFOCUS_GAIN when the call ends.
        assertTrue(platform.focusHeld)
        assertEquals(listOf(true to false), platform.interruptionEvents)
        assertFalse(ctrl.ensurePlaybackReady())

        // Call ends -> AUDIOFOCUS_GAIN restores MODE_IN_COMMUNICATION and duplex audio cleanly.
        platform.dispatchFocus(FocusEvent.GAIN)
        assertTrue(ctrl.duplexActive)
        assertTrue(platform.duplexOpen)
        assertTrue(platform.inCommunicationMode)
        assertFalse(ctrl.isInterrupted)
        assertEquals(listOf(true to false, false to false), platform.interruptionEvents)
    }

    @Test
    fun modeChangedToRingtoneAndInCallYieldsImmediatelyAndResumesOnNormal() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        assertTrue(ctrl.duplexActive)
        assertTrue(platform.inCommunicationMode)

        // Android 12+ OnModeChangedListener reports MODE_RINGTONE before/alongside focus loss.
        platform.dispatchMode(AudioModeState.CALL)
        assertFalse(ctrl.duplexActive)
        assertFalse(platform.duplexOpen)
        assertFalse(platform.inCommunicationMode)
        assertTrue(ctrl.isInterrupted)
        assertEquals(listOf(true to false), platform.interruptionEvents)

        // Also receive AUDIOFOCUS_LOSS_TRANSIENT as call rings/connects.
        platform.dispatchFocus(FocusEvent.LOSS_TRANSIENT)
        assertFalse(ctrl.duplexActive)
        assertTrue(ctrl.isInterrupted)

        // Call ends: MODE_NORMAL arrives slightly before AUDIOFOCUS_GAIN -> wait for both.
        platform.dispatchMode(AudioModeState.NORMAL)
        assertFalse(ctrl.duplexActive)

        // AUDIOFOCUS_GAIN arrives -> cleanly re-enters duplex communication mode.
        platform.dispatchFocus(FocusEvent.GAIN)
        assertTrue(ctrl.duplexActive)
        assertTrue(platform.inCommunicationMode)
        assertFalse(ctrl.isInterrupted)
        assertEquals(listOf(true to false, false to false), platform.interruptionEvents)
    }

    @Test
    fun ringtoneDeclinedWithoutFocusLossStillResumesOnNormalMode() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        platform.dispatchMode(AudioModeState.CALL)
        assertFalse(ctrl.duplexActive)
        assertFalse(platform.inCommunicationMode)

        // Missed/declined silent call returns to MODE_NORMAL without ever firing focus loss.
        platform.dispatchMode(AudioModeState.NORMAL)
        assertTrue(ctrl.duplexActive)
        assertTrue(platform.inCommunicationMode)
        assertFalse(ctrl.isInterrupted)
    }

    @Test
    fun permanentFocusLossAbandonsFocusNotifiesPermanentAndRecoversOnUnmute() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        platform.dispatchFocus(FocusEvent.LOSS)

        assertFalse(ctrl.duplexActive)
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)
        assertTrue(ctrl.isInterrupted)
        assertEquals(listOf(true to true), platform.interruptionEvents)

        // Dart mutes Minerva in response to permanent loss: must NOT steal MODE_IN_COMMUNICATION back.
        ctrl.setMicMuted(muted = true, isPlayingNow = false)
        assertFalse(platform.inCommunicationMode)
        assertFalse(ctrl.communicationStandby)

        ctrl.setMicMuted(muted = false, isPlayingNow = false)
        assertTrue(ctrl.duplexActive)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)
        assertFalse(ctrl.isInterrupted)
    }

    @Test
    fun permanentFocusLossDuringCallModeAutoResumesWhenCallEnds() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        platform.dispatchMode(AudioModeState.CALL)
        platform.dispatchFocus(FocusEvent.LOSS)

        assertFalse(ctrl.duplexActive)
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)
        // Because we are in a tracked call mode, do not report permanent mute to Dart.
        assertEquals(listOf(true to false), platform.interruptionEvents)

        // Call ends -> MODE_NORMAL re-requests focus and resumes cleanly.
        platform.dispatchMode(AudioModeState.NORMAL)
        assertTrue(ctrl.duplexActive)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)
        assertFalse(ctrl.isInterrupted)
    }

    @Test
    fun manualMuteDuringCallPreventsAutoResumeWhenCallEndsInBackground() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        platform.dispatchMode(AudioModeState.CALL)
        platform.dispatchFocus(FocusEvent.LOSS_TRANSIENT)

        // Dialer backgrounds Minerva while the user manually mutes Minerva on the call.
        ctrl.setForeground(foreground = false, isPlayingNow = false)
        ctrl.setMicMuted(muted = true, isPlayingNow = false)
        assertFalse(platform.focusHeld)

        // Call ends -> must stay in MODE_NORMAL and NOT reopen duplex/mic.
        platform.dispatchMode(AudioModeState.NORMAL)
        platform.dispatchFocus(FocusEvent.GAIN)
        assertFalse(ctrl.duplexActive)
        assertFalse(ctrl.communicationStandby)
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)
        assertFalse(ctrl.isInterrupted)
    }

    @Test
    fun manualMuteDuringCallEntersCallChannelStandbyWhenForegroundedAfterCall() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        platform.dispatchMode(AudioModeState.CALL)
        platform.dispatchFocus(FocusEvent.LOSS_TRANSIENT)
        ctrl.setMicMuted(muted = true, isPlayingNow = false)
        assertFalse(platform.focusHeld)

        // Call ends while Minerva is visible in the foreground -> keeps call channel without mic.
        platform.dispatchMode(AudioModeState.NORMAL)
        platform.dispatchFocus(FocusEvent.GAIN)
        assertFalse(ctrl.duplexActive)
        assertFalse(platform.duplexOpen)
        assertTrue(ctrl.communicationStandby)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)
        assertFalse(ctrl.isInterrupted)
    }

    @Test
    fun micMuteInForegroundKeepsCallChannelForStandbyAndPlayback() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        assertTrue(ctrl.duplexActive)
        assertTrue(platform.inCommunicationMode)

        // Muting while idle in foreground closes mic/track but keeps MODE_IN_COMMUNICATION and focus.
        ctrl.setMicMuted(muted = true, isPlayingNow = false)
        assertFalse(ctrl.duplexActive)
        assertFalse(ctrl.playbackOnlyActive)
        assertTrue(ctrl.communicationStandby)
        assertFalse(platform.duplexOpen)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)
        assertFalse(platform.log.contains("stopAll:releaseMode=true"))

        // Speaking a reply while muted opens call-channel playback without dropping mode.
        assertTrue(ctrl.ensurePlaybackReady())
        assertTrue(ctrl.playbackOnlyActive)
        assertFalse(ctrl.communicationStandby)
        assertTrue(platform.playbackOnlyOpen)
        assertTrue(platform.inCommunicationMode)
        assertFalse(platform.log.contains("stopAll:releaseMode=true"))

        // Once speech drains in foreground, track closes while MODE_IN_COMMUNICATION standby remains.
        ctrl.onPlaybackDrained()
        assertFalse(ctrl.playbackOnlyActive)
        assertFalse(platform.playbackOnlyOpen)
        assertTrue(ctrl.communicationStandby)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)
        assertFalse(platform.log.contains("stopAll:releaseMode=true"))

        // Unmuting restores full-duplex without ever leaving MODE_IN_COMMUNICATION.
        ctrl.setMicMuted(muted = false, isPlayingNow = false)
        assertTrue(ctrl.duplexActive)
        assertFalse(ctrl.communicationStandby)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)
        assertFalse(platform.log.contains("stopAll:releaseMode=true"))
    }

    @Test
    fun micMuteWhilePlayingKeepsCallChannelAndReleasesOnlyWhenBackgrounded() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        ctrl.setMicMuted(muted = true, isPlayingNow = true)

        assertFalse(ctrl.duplexActive)
        assertTrue(ctrl.playbackOnlyActive)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.log.contains("stopMicKeepMode"))
        assertFalse(platform.log.contains("stopAll:releaseMode=true"))

        // Draining in foreground keeps call-channel standby active.
        ctrl.onPlaybackDrained()
        assertFalse(ctrl.playbackOnlyActive)
        assertTrue(ctrl.communicationStandby)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)

        // Leaving to background while muted and idle releases MODE_IN_COMMUNICATION and focus.
        ctrl.setForeground(foreground = false, isPlayingNow = false)
        assertFalse(ctrl.communicationStandby)
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)

        // Backgrounding mid-speech keeps the call channel until playback drains, then releases.
        ctrl.setForeground(foreground = true, isPlayingNow = false)
        assertTrue(ctrl.communicationStandby)
        assertTrue(platform.inCommunicationMode)
        assertTrue(ctrl.ensurePlaybackReady())
        assertTrue(ctrl.playbackOnlyActive)
        ctrl.setForeground(foreground = false, isPlayingNow = true)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)
        ctrl.onPlaybackDrained()
        assertFalse(ctrl.playbackOnlyActive)
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)
    }

    @Test
    fun backgroundMutedPlaybackUsesCallChannelAndReleasesOnDrain() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform, initialForeground = false)

        ctrl.setMicMuted(muted = true, isPlayingNow = false)
        assertEquals("android audio muted (idle)", ctrl.start(24000))
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)

        assertTrue(ctrl.ensurePlaybackReady())
        assertTrue(ctrl.playbackOnlyActive)
        assertTrue(platform.playbackOnlyOpen)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)
        assertTrue(platform.log.contains("requestPlaybackFocus:GRANTED"))

        ctrl.onPlaybackDrained()
        assertFalse(ctrl.playbackOnlyActive)
        assertFalse(platform.playbackOnlyOpen)
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)
    }

    @Test
    fun backgroundedWhileUnmutedKeepsDuplexAndNotificationMuteReleasesMode() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        assertTrue(ctrl.duplexActive)

        // Unmuted Minerva keeps listening in the background.
        ctrl.setForeground(foreground = false, isPlayingNow = false)
        assertTrue(ctrl.duplexActive)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)

        // Tapping Mute on the notification releases mic, MODE_IN_COMMUNICATION, and focus.
        ctrl.setMicMuted(muted = true, isPlayingNow = false)
        assertFalse(ctrl.duplexActive)
        assertFalse(ctrl.communicationStandby)
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)

        // Returning to the app while muted re-enters call-channel standby without opening the mic.
        ctrl.setForeground(foreground = true, isPlayingNow = false)
        assertFalse(ctrl.duplexActive)
        assertFalse(platform.duplexOpen)
        assertTrue(ctrl.communicationStandby)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)
    }

    @Test
    fun startWhileAlreadyMutedInForegroundEntersCallChannelStandbyAndReleaseCleansUp() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform, initialForeground = true)

        ctrl.setMicMuted(muted = true, isPlayingNow = false)
        assertEquals("android audio muted (call channel)", ctrl.start(24000))
        assertFalse(ctrl.duplexActive)
        assertFalse(platform.duplexOpen)
        assertTrue(ctrl.communicationStandby)
        assertTrue(platform.inCommunicationMode)
        assertTrue(platform.focusHeld)

        ctrl.release()
        assertFalse(ctrl.started)
        assertFalse(ctrl.communicationStandby)
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)
        assertFalse(platform.modeListenerRegistered)
    }

    @Test
    fun startWhileAlreadyInCallDefersWithoutEnteringCommunicationMode() {
        val platform = FakeVoiceAudioPlatform(mode = AudioModeState.CALL)
        val ctrl = VoiceAudioController(platform)

        val desc = ctrl.start(24000)
        assertTrue(desc.contains("deferred"))
        assertFalse(ctrl.duplexActive)
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)
        assertTrue(ctrl.isInterrupted)

        // When call ends, duplex starts cleanly.
        platform.dispatchMode(AudioModeState.NORMAL)
        assertTrue(ctrl.duplexActive)
        assertTrue(platform.inCommunicationMode)
        assertFalse(ctrl.isInterrupted)
    }

    @Test
    fun transientCanDuckDoesNotInterruptVoiceCommunication() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        platform.dispatchFocus(FocusEvent.LOSS_TRANSIENT_CAN_DUCK)

        assertTrue(ctrl.duplexActive)
        assertTrue(platform.inCommunicationMode)
        assertFalse(ctrl.isInterrupted)
        assertTrue(platform.interruptionEvents.isEmpty())
    }

    @Test
    fun failedBackgroundResumeDoesNotCrashOrStickInCommunicationMode() {
        val platform = FakeVoiceAudioPlatform()
        val ctrl = VoiceAudioController(platform)

        ctrl.start(24000)
        platform.dispatchFocus(FocusEvent.LOSS_TRANSIENT)

        // Simulate Android background mic restriction on auto-resume.
        platform.failDuplexStart = true
        platform.dispatchFocus(FocusEvent.GAIN)

        assertFalse(ctrl.duplexActive)
        assertFalse(platform.inCommunicationMode)
        assertFalse(platform.focusHeld)
        assertTrue(ctrl.isInterrupted)
        assertEquals(true to true, platform.interruptionEvents.last())
    }

    @Test
    fun classifyHelpersMapAudioManagerConstantsAccurately() {
        assertEquals(AudioModeState.CALL, classifyAudioMode(AudioManager.MODE_RINGTONE, sdkInt = 31))
        assertEquals(AudioModeState.CALL, classifyAudioMode(AudioManager.MODE_IN_CALL, sdkInt = 31))
        assertEquals(AudioModeState.CALL, classifyAudioMode(AudioManager.MODE_CALL_SCREENING, sdkInt = 31))
        assertEquals(AudioModeState.IN_COMMUNICATION, classifyAudioMode(AudioManager.MODE_IN_COMMUNICATION, sdkInt = 31))
        assertEquals(AudioModeState.NORMAL, classifyAudioMode(AudioManager.MODE_NORMAL, sdkInt = 31))

        assertEquals(FocusEvent.GAIN, classifyFocusEvent(AudioManager.AUDIOFOCUS_GAIN))
        assertEquals(FocusEvent.LOSS_TRANSIENT, classifyFocusEvent(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT))
        assertEquals(FocusEvent.LOSS_TRANSIENT_CAN_DUCK, classifyFocusEvent(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK))
        assertEquals(FocusEvent.LOSS, classifyFocusEvent(AudioManager.AUDIOFOCUS_LOSS))
    }
}
