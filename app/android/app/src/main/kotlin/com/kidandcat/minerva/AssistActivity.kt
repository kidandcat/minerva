package com.kidandcat.minerva

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import android.view.RoundedCorner
import android.view.View
import android.view.WindowInsets
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterActivityLaunchConfigs.BackgroundMode
import io.flutter.embedding.engine.FlutterEngine

/**
 * Transparent edge-to-edge Flutter overlay shown over the current app or the lock screen when
 * Minerva is invoked as the Android digital assistant (power/home long press, corner swipe,
 * lock-screen voice assist, or `ACTION_ASSIST`).
 *
 * Uses [BackgroundMode.transparent] (`RenderMode.texture` + `TransparencyMode.transparent`) on the
 * process-wide [MinervaEngine] shared with [MainActivity], so Flutter renders the real
 * `PresenceView` shader (`shaders/presence.frag`) and full-screen perimeter glow directly over the
 * underlying phone screen with zero floating card, box or window frame.
 */
class AssistActivity : FlutterActivity() {
    private var wasAppOwnedBeforeShow = false
    private var expandingToApp = false
    private var keepSessionAliveOnHide = false
    private var awaitingSystemDialog = false
    private var hasResumedOnce = false
    private var evictedFromEngine = false

    override fun getBackgroundMode(): BackgroundMode = BackgroundMode.transparent

    override fun provideFlutterEngine(context: Context): FlutterEngine =
        MinervaEngine.ensureStarted(context.applicationContext)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        val fromKeyguard = isFromKeyguard(intent)
        applyLockScreenFlags()
        // Tell MinervaEngine before super.onCreate() so a cold-started Flutter tree sees
        // overlayActive=true on its very first frame and never flashes an opaque black screen.
        MinervaEngine.prepareAssistLaunch(fromKeyguard)
        super.onCreate(savedInstanceState)
        volumeControlStream = AudioManager.STREAM_VOICE_CALL
        disableTransitionAnimation(open = true)
        configureTransparentEdgeToEdgeWindow()
        observeHardwareCorners()
        wasAppOwnedBeforeShow = MinervaEngine.onAssistShow(this, fromKeyguard)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        expandingToApp = false
        keepSessionAliveOnHide = false
        val fromKeyguard = isFromKeyguard(intent)
        applyLockScreenFlags()
        configureTransparentEdgeToEdgeWindow()
        MinervaEngine.onAssistShow(this, fromKeyguard)
    }

    override fun onStart() {
        super.onStart()
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        MinervaEngine.onAssistActivityStarted(this)
    }

    override fun onResume() {
        super.onResume()
        hasResumedOnce = true
        awaitingSystemDialog = false
        configureTransparentEdgeToEdgeWindow()
        window.decorView.requestApplyInsets()
        MinervaEngine.onAssistActivityResumed(this)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) configureTransparentEdgeToEdgeWindow()
    }

    override fun onStop() {
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        MinervaEngine.onAssistActivityStopped(
            this,
            transient = isChangingConfigurations || expandingToApp,
        )
        super.onStop()
        // Dismiss cleanly if the user pressed Home, switched apps, or locked the screen so the
        // transparent overlay never lingers invisibly or keeps the mic open in the background.
        if (hasResumedOnce && !isFinishing && !isChangingConfigurations && !awaitingSystemDialog && !expandingToApp) {
            finishWithoutAnimation()
        }
    }

    override fun detachFromFlutterEngine() {
        evictedFromEngine = true
        super.detachFromFlutterEngine()
        if (!isFinishing) {
            finishWithoutAnimation()
        }
    }

    override fun onDestroy() {
        val suspend = !wasAppOwnedBeforeShow &&
            !expandingToApp &&
            !keepSessionAliveOnHide &&
            !evictedFromEngine &&
            !isChangingConfigurations
        MinervaEngine.onAssistHide(this, suspend = suspend)
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        awaitingSystemDialog = false
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        MinervaEngine.onRequestPermissionsResult(requestCode, grantResults)
    }

    override fun setRequestedOrientation(requestedOrientation: Int) {
        // Android 8.0 (API 26) throws IllegalStateException when requesting orientation on a
        // translucent Activity; guard so SystemChrome.setPreferredOrientations stays safe there.
        if (Build.VERSION.SDK_INT == Build.VERSION_CODES.O) return
        try {
            super.setRequestedOrientation(requestedOrientation)
        } catch (_: IllegalStateException) {
        }
    }

    fun markAwaitingSystemDialog() {
        awaitingSystemDialog = true
    }

    /** Dismisses the transparent overlay; optionally keeps the voice session alive for `phone_*`. */
    fun dismissOverlay(keepSessionAlive: Boolean) {
        keepSessionAliveOnHide = keepSessionAlive
        finishWithoutAnimation()
    }

    /** Expands seamlessly into full-screen [MainActivity] on the same live [MinervaEngine]. */
    fun expandToApp(forDisplay: Boolean) {
        if (expandingToApp) return
        expandingToApp = true
        val km = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        val onLockScreen = km?.isKeyguardLocked == true
        val target = Intent(this, MainActivity::class.java)
            .putExtra(MainActivity.EXTRA_ASSIST, true)
            .putExtra(MainActivity.EXTRA_ASSIST_EXPAND, true)
            .putExtra(MainActivity.EXTRA_SHOW_WHEN_LOCKED, onLockScreen)
            .addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_REORDER_TO_FRONT,
            )
        try {
            startActivity(target)
        } catch (_: Exception) {
        }
        finishWithoutAnimation()
    }

    private fun finishWithoutAnimation() {
        if (isFinishing) return
        finish()
        disableTransitionAnimation(open = false)
    }

    private fun disableTransitionAnimation(open: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(
                if (open) OVERRIDE_TRANSITION_OPEN else OVERRIDE_TRANSITION_CLOSE,
                0,
                0,
            )
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }
    }

    private fun isFromKeyguard(intent: Intent?): Boolean {
        val km = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        return (intent?.getBooleanExtra(EXTRA_FROM_KEYGUARD, false) == true) ||
            (km?.isKeyguardLocked == true)
    }

    private fun applyLockScreenFlags() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON,
            )
        }
    }

    private fun configureTransparentEdgeToEdgeWindow() {
        val w = window ?: return
        w.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
        w.setDimAmount(0f)
        w.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
        w.addFlags(
            WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS or
                WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON,
        )
        @Suppress("DEPRECATION")
        w.statusBarColor = Color.TRANSPARENT
        @Suppress("DEPRECATION")
        w.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            w.isNavigationBarContrastEnforced = false
            w.isStatusBarContrastEnforced = false
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            w.attributes = w.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            w.setDecorFitsSystemWindows(false)
        } else {
            @Suppress("DEPRECATION")
            w.decorView.systemUiVisibility =
                View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                    View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
                    View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
        }
    }

    /**
     * Reads the phone's physical screen corner radii (API 31+) in logical dp so Flutter's
     * luminous perimeter glow hugs the exact glass bezel curves of the device.
     */
    private fun observeHardwareCorners() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        val density = resources.displayMetrics.density.toDouble().coerceAtLeast(1.0)
        fun extract(insets: WindowInsets?) {
            if (insets == null) return
            val tl = (insets.getRoundedCorner(RoundedCorner.POSITION_TOP_LEFT)?.radius ?: 0) / density
            val tr = (insets.getRoundedCorner(RoundedCorner.POSITION_TOP_RIGHT)?.radius ?: 0) / density
            val br = (insets.getRoundedCorner(RoundedCorner.POSITION_BOTTOM_RIGHT)?.radius ?: 0) / density
            val bl = (insets.getRoundedCorner(RoundedCorner.POSITION_BOTTOM_LEFT)?.radius ?: 0) / density
            MinervaEngine.updateCornerRadii(listOf(tl, tr, br, bl))
        }
        extract(window.decorView.rootWindowInsets)
        window.decorView.setOnApplyWindowInsetsListener { v, insets ->
            extract(insets)
            v.onApplyWindowInsets(insets)
        }
    }

    companion object {
        const val EXTRA_FROM_KEYGUARD = "from_keyguard"
    }
}
