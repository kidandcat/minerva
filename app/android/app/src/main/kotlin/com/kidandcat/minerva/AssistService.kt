package com.kidandcat.minerva

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.os.Build
import android.os.Bundle
import android.service.voice.VoiceInteractionService
import android.service.voice.VoiceInteractionSession
import android.service.voice.VoiceInteractionSessionService
import android.speech.RecognitionService
import android.speech.SpeechRecognizer
import android.view.View
import android.view.WindowManager

/**
 * Minerva as the phone's digital assistant (Settings > Default apps > Digital assistant app).
 *
 * A long press on power/home, corner swipe, or lock-screen voice assist launches [AssistSession],
 * which renders a Gemini-style floating bottom overlay ([AssistOverlayView]) right over the
 * current app (or over the lock screen) without leaving the app. Voice-only replies stay in the
 * overlay and dismiss cleanly; tapping Expand or receiving a full-screen display view
 * (`show`/`html`/`graph`/`form`/`video`) opens [MainActivity] on the same shared [MinervaEngine].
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
    private var overlayView: AssistOverlayView? = null
    private var wasAppOwnedBeforeShow = false
    private var expandingToApp = false
    private var keepSessionAliveOnHide = false
    private var showing = false

    override fun onCreate() {
        super.onCreate()
        configureWindow()
    }

    override fun onCreateContentView(): View {
        val view = AssistOverlayView(
            context = context,
            levelProvider = { MinervaEngine.liveAudioLevels() },
            onToggleMic = { MinervaEngine.toggleMicFromOverlay() },
            onConfirmOwner = { MinervaEngine.confirmOwnerFromOverlay() },
            onExpand = { expandToApp(forDisplay = false) },
            onDismissRequested = { hide() },
        )
        overlayView = view
        return view
    }

    override fun onComputeInsets(outInsets: Insets) {
        super.onComputeInsets(outInsets)
        outInsets.contentInsets.set(0, 0, 0, 0)
        // Full-frame touchable region so tapping the transparent area above the card dismisses cleanly.
        outInsets.touchableInsets = Insets.TOUCHABLE_INSETS_FRAME
    }

    override fun onShow(args: Bundle?, showFlags: Int) {
        super.onShow(args, showFlags)
        configureWindow()
        showing = true
        expandingToApp = false
        keepSessionAliveOnHide = false

        val km = context.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        val fromKeyguard = (args?.getBoolean(ARG_FROM_KEYGUARD, false) == true) ||
            (km?.isKeyguardLocked == true)

        overlayView?.resetSession(
            AssistOverlayState(
                needsMicPermission = !MinervaEngine.hasMicPermission(context),
            ),
        )
        wasAppOwnedBeforeShow = MinervaEngine.onAssistShow(this, fromKeyguard)
        overlayView?.animateIn()
    }

    override fun onBackPressed() {
        val view = overlayView
        if (showing && view != null) {
            view.animateOut { hide() }
        } else {
            super.onBackPressed()
        }
    }

    override fun onHide() {
        showing = false
        overlayView?.stopEffects()
        val suspend = !wasAppOwnedBeforeShow && !expandingToApp && !keepSessionAliveOnHide
        MinervaEngine.onAssistHide(this, suspend = suspend)
        super.onHide()
    }

    override fun onDestroy() {
        showing = false
        overlayView?.stopEffects()
        overlayView = null
        super.onDestroy()
    }

    fun updateState(state: AssistOverlayState) {
        overlayView?.post { overlayView?.updateState(state) }
    }

    /**
     * Opens full-screen [MainActivity] (when the user taps Expand or Minerva sends a visual view
     * such as `show`/`html`/`form`) while keeping the shared [MinervaEngine] session alive.
     */
    fun expandToApp(forDisplay: Boolean) {
        if (!showing && expandingToApp) return
        expandingToApp = true
        overlayView?.cancelAutoDismiss()

        val km = context.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        val onLockScreen = km?.isKeyguardLocked == true

        val intent = Intent(context, MainActivity::class.java)
            .putExtra(MainActivity.EXTRA_ASSIST, true)
            .putExtra(MainActivity.EXTRA_ASSIST_EXPAND, true)
            .putExtra(MainActivity.EXTRA_SHOW_WHEN_LOCKED, onLockScreen)
            .addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_REORDER_TO_FRONT,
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

    /**
     * Dismisses the floating overlay while keeping voice/link alive so [PhoneControlService] can
     * read and interact with the underlying app unobstructed.
     */
    fun hideForPhoneControl(keepAlive: Boolean) {
        if (!showing) return
        keepSessionAliveOnHide = keepAlive
        val view = overlayView
        if (view != null) {
            view.post { view.animateOut { hide() } }
        } else {
            hide()
        }
    }

    private fun configureWindow() {
        val w = window?.window ?: return
        w.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
        w.setDimAmount(0f)
        w.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
        @Suppress("DEPRECATION")
        w.addFlags(
            WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS,
        )
        w.statusBarColor = Color.TRANSPARENT
        w.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            w.isNavigationBarContrastEnforced = false
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            w.attributes = w.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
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
