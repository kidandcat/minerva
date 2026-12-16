package com.kidandcat.minerva

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Single process-wide FlutterEngine and native channel bridge shared by [MainActivity] and
 * [AssistSession].
 *
 * Keeping one cached engine prevents duplicate relay WebSockets (which the relay closes with
 * code 4000 "replaced") and lets the floating assistant overlay open instantly over any app or
 * over the lock screen even on a cold start, then expand into [MainActivity] with zero reconnect
 * or display reload.
 */
object MinervaEngine {
    const val ENGINE_ID = "minerva_engine"
    const val MIC_REQUEST = 7

    private val main = Handler(Looper.getMainLooper())

    private var appContext: Context? = null
    private var engine: FlutterEngine? = null
    private var audio: VoiceAudio? = null
    private var links: MethodChannel? = null
    private var assist: MethodChannel? = null

    private var currentActivity: MainActivity? = null
    private var pendingStart: Pair<Int, MethodChannel.Result>? = null
    private var initialLink: String? = null
    private var initialAssist = false
    private var dartReady = false

    /** True while [MainActivity] owns an active app session (foreground or kept alive in background). */
    @Volatile var appSessionOwned: Boolean = false
        private set

    private var activeSession: AssistSession? = null
    private var overlayActive = false
    private var overlayFromKeyguard = false
    private var lastOverlayState = AssistOverlayState()

    fun liveAudioLevels(): Pair<Float, Float> {
        val v = audio ?: return 0f to 0f
        return v.micLevel to v.outLevel
    }

    fun hasMicPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    fun logicalScreenSize(context: Context): Pair<Double, Double> {
        val (w, h) = PhoneControl.screenSize(context)
        val density = context.resources.displayMetrics.density.toDouble().coerceAtLeast(1.0)
        return (w / density) to (h / density)
    }

    /** Returns the single cached [FlutterEngine], creating and starting Dart if needed. */
    fun ensureStarted(context: Context): FlutterEngine {
        engine?.let { return it }
        val app = context.applicationContext
        appContext = app

        val eng = FlutterEngine(app)
        val messenger = eng.dartExecutor.binaryMessenger
        val voice = VoiceAudio(app)
        audio = voice

        EventChannel(messenger, "minerva/audio_events").setStreamHandler(voice)
        MethodChannel(messenger, "minerva/audio").setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val rate = call.argument<Int>("playRate") ?: 44100
                    if (hasMicPermission(app)) {
                        startAudio(app, rate, result)
                    } else {
                        val act = currentActivity
                        if (act != null) {
                            pendingStart?.second?.error("superseded", "a newer start call", null)
                            pendingStart = rate to result
                            act.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), MIC_REQUEST)
                        } else {
                            // Headless assist overlay without microphone permission yet: guide the user to grant it.
                            lastOverlayState = lastOverlayState.copy(needsMicPermission = true)
                            activeSession?.updateState(lastOverlayState)
                            result.error("permission", "microphone permission required", null)
                        }
                    }
                }
                "play" -> {
                    val samples = call.arguments as? FloatArray
                    if (samples != null) voice.play(samples)
                    result.success(null)
                }
                "pause" -> {
                    voice.pause()
                    result.success(null)
                }
                "resume" -> {
                    voice.resume()
                    result.success(null)
                }
                "stop" -> {
                    voice.stop()
                    result.success(null)
                }
                "shutdown" -> {
                    voice.release()
                    LinkService.stop(app)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(messenger, "minerva/phone").setMethodCallHandler(PhoneControl(app))
        MethodChannel(messenger, "minerva/auth").setMethodCallHandler(Biometrics(app) { currentActivity })
        MethodChannel(messenger, "minerva/webview").setMethodCallHandler { call, result ->
            if (call.method == "snapshot") {
                val act = currentActivity
                if (act != null) {
                    PageSnapshots.capture(act) { pages -> result.success(pages) }
                } else {
                    result.success(emptyList<Map<String, Any>>())
                }
            } else {
                result.notImplemented()
            }
        }

        links = MethodChannel(messenger, "minerva/link").also { ch ->
            ch.setMethodCallHandler { call, result ->
                if (call.method == "initial") {
                    result.success(initialLink)
                    initialLink = null
                } else {
                    result.notImplemented()
                }
            }
        }

        assist = MethodChannel(messenger, "minerva/assist").also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "initial" -> {
                        dartReady = true
                        val (w, h) = logicalScreenSize(app)
                        val payload = mapOf(
                            "assist" to (initialAssist || overlayActive),
                            "overlayActive" to overlayActive,
                            "fromKeyguard" to overlayFromKeyguard,
                            "screenWidth" to w,
                            "screenHeight" to h,
                        )
                        initialAssist = false
                        result.success(payload)
                    }
                    "state" -> {
                        @Suppress("UNCHECKED_CAST")
                        val raw = call.arguments as? Map<String, Any?> ?: emptyMap()
                        val micMissing = !hasMicPermission(app)
                        val parsed = AssistOverlayState.fromMap(raw).let {
                            if (micMissing) it.copy(needsMicPermission = true) else it
                        }
                        lastOverlayState = parsed
                        activeSession?.updateState(parsed)
                        result.success(null)
                    }
                    "expand" -> {
                        val forDisplay = call.argument<Boolean>("forDisplay") ?: false
                        val session = activeSession
                        if (session != null) {
                            session.expandToApp(forDisplay)
                        } else {
                            launchMainActivityFallback(app, fromAssist = true, expanded = true, showOverLock = false)
                        }
                        result.success(null)
                    }
                    "hide" -> {
                        val keepAlive = call.argument<Boolean>("keepSessionAlive") ?: true
                        activeSession?.hideForPhoneControl(keepAlive)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        eng.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ENGINE_ID, eng)
        engine = eng
        return eng
    }

    private fun startAudio(app: Context, rate: Int, result: MethodChannel.Result) {
        try {
            result.success(audio!!.start(rate))
            LinkService.start(app)
        } catch (e: Exception) {
            result.error("audio", e.message, null)
        }
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != MIC_REQUEST) return
        val (rate, result) = pendingStart ?: return
        pendingStart = null
        val app = appContext ?: return
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            startAudio(app, rate, result)
        } else {
            result.error("permission", "microphone permission denied", null)
        }
    }

    // ---------------------------------------------------------------- MainActivity hooks

    fun attachActivity(activity: MainActivity, link: String?, fromAssist: Boolean) {
        currentActivity = activity
        appSessionOwned = true
        if (link != null) {
            if (dartReady) links?.invokeMethod("link", link) else initialLink = link
        }
        if (fromAssist && !dartReady) {
            initialAssist = true
        }
    }

    fun onNewLink(link: String) {
        if (dartReady) links?.invokeMethod("link", link) else initialLink = link
    }

    fun onMainActivityResumed(activity: MainActivity, fromAssist: Boolean, expandedFromOverlay: Boolean) {
        currentActivity = activity
        appSessionOwned = true
        if (dartReady) {
            assist?.invokeMethod(
                "app_resumed",
                mapOf("fromAssist" to fromAssist, "expand" to expandedFromOverlay),
            )
        }
    }

    fun onMainActivityAssist(expandedFromOverlay: Boolean) {
        if (dartReady) {
            assist?.invokeMethod(
                "app_resumed",
                mapOf("fromAssist" to true, "expand" to expandedFromOverlay),
            )
        } else {
            initialAssist = true
        }
    }

    fun detachActivity(activity: MainActivity, finishing: Boolean) {
        if (currentActivity !== activity) return
        currentActivity = null
        if (finishing) {
            appSessionOwned = false
            if (!overlayActive) {
                if (dartReady) {
                    assist?.invokeMethod("app_closed", null)
                } else {
                    audio?.release()
                    appContext?.let { LinkService.stop(it) }
                }
            }
        }
    }

    // ---------------------------------------------------------------- AssistSession hooks

    /**
     * Called when [AssistSession] shows the floating overlay. Returns whether [MainActivity]
     * already owned an active session before the overlay opened.
     */
    fun onAssistShow(session: AssistSession, fromKeyguard: Boolean): Boolean {
        val wasAppOwned = appSessionOwned
        activeSession = session
        overlayActive = true
        overlayFromKeyguard = fromKeyguard

        val app = session.context.applicationContext
        ensureStarted(app)

        if (!hasMicPermission(app)) {
            lastOverlayState = lastOverlayState.copy(needsMicPermission = true)
            session.updateState(lastOverlayState)
        } else if (lastOverlayState.needsMicPermission) {
            lastOverlayState = lastOverlayState.copy(needsMicPermission = false)
            session.updateState(lastOverlayState)
        }

        if (dartReady) {
            val (w, h) = logicalScreenSize(app)
            assist?.invokeMethod(
                "assist_show",
                mapOf(
                    "fromKeyguard" to fromKeyguard,
                    "screenWidth" to w,
                    "screenHeight" to h,
                ),
            )
        }
        return wasAppOwned
    }

    fun onAssistHide(session: AssistSession, suspend: Boolean) {
        if (activeSession === session) {
            activeSession = null
            overlayActive = false
            overlayFromKeyguard = false
        }
        if (dartReady) {
            assist?.invokeMethod("assist_hide", mapOf("suspend" to suspend))
        } else if (suspend) {
            audio?.release()
            appContext?.let { LinkService.stop(it) }
        }
    }

    fun toggleMicFromOverlay() {
        main.post {
            if (dartReady) assist?.invokeMethod("assist_toggle_mic", null)
        }
    }

    fun confirmOwnerFromOverlay() {
        main.post {
            if (dartReady) assist?.invokeMethod("assist_confirm_owner", null)
        }
    }

    private fun launchMainActivityFallback(
        context: Context,
        fromAssist: Boolean,
        expanded: Boolean,
        showOverLock: Boolean,
    ) {
        val from: Context = PhoneControlService.instance ?: context
        val intent = Intent(from, MainActivity::class.java)
            .putExtra(MainActivity.EXTRA_ASSIST, fromAssist)
            .putExtra(MainActivity.EXTRA_ASSIST_EXPAND, expanded)
            .putExtra(MainActivity.EXTRA_SHOW_WHEN_LOCKED, showOverLock)
            .addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_REORDER_TO_FRONT,
            )
        try {
            from.startActivity(intent)
        } catch (_: Exception) {
        }
    }
}
