package com.kidandcat.minerva

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/**
 * Minerva on a phone is the remote of a desktop that does all the processing. This activity
 * hosts the full-screen Flutter UI (orb, displays, projects, settings, QR pairing) on the
 * process-wide [MinervaEngine] shared with [AssistActivity].
 *
 * Launching Minerva as the Android digital assistant opens [AssistActivity]'s transparent
 * edge-to-edge overlay; [MainActivity] opens when the user opens the app, taps Expand in the
 * overlay, or Minerva sends a full-screen display view (`show`/`html`/`form`).
 */
class MainActivity : FlutterActivity() {
    private var launchedFromAssist = false
    private var launchedExpanded = false
    private var showingOverLock = false
    private var evictedFromEngine = false
    private var recreatingForEngine = false

    override fun provideFlutterEngine(context: Context): FlutterEngine =
        MinervaEngine.ensureStarted(context.applicationContext)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        val link = intent?.takeIf { it.action == Intent.ACTION_VIEW }?.dataString
        launchedFromAssist = isAssist(intent)
        launchedExpanded = intent?.getBooleanExtra(EXTRA_ASSIST_EXPAND, false) == true
        val km = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        val showOverLock = intent?.getBooleanExtra(EXTRA_SHOW_WHEN_LOCKED, false) == true ||
            (launchedFromAssist && km?.isKeyguardLocked == true)
        super.onCreate(savedInstanceState)
        volumeControlStream = AudioManager.STREAM_VOICE_CALL
        if (showOverLock) applyLockScreenFlags(true)
        MinervaEngine.attachActivity(this, link = link, fromAssist = launchedFromAssist)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        MinervaEngine.onRequestPermissionsResult(requestCode, grantResults)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        // If AssistActivity evicted our FlutterView while we were in the background, onResume()
        // will immediately recreate() this activity with the new intent intact.
        if (evictedFromEngine) return
        if (intent.action == Intent.ACTION_VIEW) {
            intent.dataString?.let { MinervaEngine.onNewLink(it) }
        }
        val assistLaunch = isAssist(intent)
        val expanded = intent.getBooleanExtra(EXTRA_ASSIST_EXPAND, false)
        val km = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        if (intent.getBooleanExtra(EXTRA_SHOW_WHEN_LOCKED, false) || (assistLaunch && km?.isKeyguardLocked == true)) {
            applyLockScreenFlags(true)
        }
        if (assistLaunch || expanded) {
            launchedFromAssist = true
            launchedExpanded = expanded
            MinervaEngine.onMainActivityAssist(expandedFromOverlay = expanded)
        }
    }

    /** Opened by an expand from AssistActivity or a legacy assistant intent. */
    private fun isAssist(intent: Intent?) = intent != null &&
        (intent.getBooleanExtra(EXTRA_ASSIST, false) ||
            intent.action == Intent.ACTION_ASSIST || intent.action == Intent.ACTION_VOICE_COMMAND)

    // A remote on the table: the screen stays on while Minerva is in front, and may sleep again
    // once the user leaves it.
    override fun onStart() {
        super.onStart()
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        MinervaEngine.onMainActivityStarted(this)
    }

    override fun onResume() {
        super.onResume()
        if (evictedFromEngine) {
            evictedFromEngine = false
            recreatingForEngine = true
            recreate()
            return
        }
        MinervaEngine.onMainActivityResumed(
            activity = this,
            fromAssist = launchedFromAssist,
            expandedFromOverlay = launchedExpanded,
        )
        launchedFromAssist = false
        launchedExpanded = false
    }

    override fun onPause() {
        MinervaEngine.onMainActivityPaused(this)
        super.onPause()
    }

    override fun onStop() {
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (showingOverLock) applyLockScreenFlags(false)
        MinervaEngine.onMainActivityStopped(
            this,
            transient = isChangingConfigurations || recreatingForEngine,
        )
        super.onStop()
    }

    override fun detachFromFlutterEngine() {
        evictedFromEngine = true
        super.detachFromFlutterEngine()
    }

    override fun onDestroy() {
        val closing = isFinishing && !isChangingConfigurations && !recreatingForEngine
        MinervaEngine.detachActivity(this, finishing = closing)
        super.onDestroy()
    }

    private fun applyLockScreenFlags(enable: Boolean) {
        showingOverLock = enable
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(enable)
            setTurnScreenOn(enable)
        } else {
            @Suppress("DEPRECATION")
            if (enable) {
                window.addFlags(
                    WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                        WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON,
                )
            } else {
                window.clearFlags(
                    WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                        WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON,
                )
            }
        }
    }

    companion object {
        const val EXTRA_ASSIST = "assist"
        const val EXTRA_ASSIST_EXPAND = "assist_expand"
        const val EXTRA_SHOW_WHEN_LOCKED = "show_when_locked"
    }
}
