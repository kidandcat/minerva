package com.kidandcat.minerva

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.service.voice.VoiceInteractionService
import android.service.voice.VoiceInteractionSession
import android.service.voice.VoiceInteractionSessionService
import android.speech.RecognitionService
import android.speech.SpeechRecognizer

/**
 * Minerva as the phone's digital assistant (Settings > Default apps > Digital assistant app).
 *
 * A long press on power/home, corner swipe, or lock-screen voice assist launches [AssistSession],
 * which immediately hands off UI to [AssistActivity] — a fully transparent, edge-to-edge
 * `FlutterActivity` rendering Minerva's real shader (`shaders/presence.frag`) and luminous
 * screen-perimeter glow directly over the current app or over the lock screen.
 * Config: res/xml/assist_service.xml.
 */
class AssistService : VoiceInteractionService() {
    override fun onLaunchVoiceAssistFromKeyguard() {
        val args = Bundle().apply {
            putBoolean(AssistSession.ARG_FROM_KEYGUARD, true)
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                showSession(args, VoiceInteractionSession.SHOW_WITH_ASSIST)
            }
        } catch (_: Exception) {
        }
    }
}

class AssistSessionService : VoiceInteractionSessionService() {
    override fun onNewSession(args: Bundle?): VoiceInteractionSession = AssistSession(this)
}

class AssistSession(context: Context) : VoiceInteractionSession(context) {
    override fun onPrepareShow(args: Bundle?, showFlags: Int) {
        super.onPrepareShow(args, showFlags)
        // Delegate all UI to AssistActivity so touches, back gestures, rounded-corner insets, and
        // Flutter's transparent texture surface are owned cleanly by a real Activity.
        setUiEnabled(false)
    }

    override fun onShow(args: Bundle?, showFlags: Int) {
        super.onShow(args, showFlags)
        val km = context.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        val fromKeyguard = (args?.getBoolean(ARG_FROM_KEYGUARD, false) == true) ||
            (km?.isKeyguardLocked == true)

        val intent = Intent(context, AssistActivity::class.java)
            .putExtra(AssistActivity.EXTRA_FROM_KEYGUARD, fromKeyguard)
            .addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_NO_ANIMATION,
            )
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startAssistantActivity(intent)
            } else {
                context.startActivity(intent)
            }
        } catch (_: Exception) {
            try {
                context.startActivity(intent)
            } catch (_: Exception) {
            }
        }
        hide()
    }

    companion object {
        const val ARG_FROM_KEYGUARD = "from_keyguard"
    }
}

/**
 * The system only lists a voice interaction service that names a recognition service.
 * Speech recognition runs on the desktop, so this one just declines other apps' requests.
 */
class AssistRecognitionService : RecognitionService() {
    override fun onStartListening(recognizerIntent: Intent?, listener: Callback?) {
        listener?.error(SpeechRecognizer.ERROR_RECOGNIZER_BUSY)
    }

    override fun onStopListening(listener: Callback?) {}

    override fun onCancel(listener: Callback?) {}
}
