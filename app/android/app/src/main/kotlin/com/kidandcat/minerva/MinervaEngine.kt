package com.kidandcat.minerva

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Single process-wide FlutterEngine and native channel bridge shared by [MainActivity] and
 * [AssistActivity].
 *
 * Keeping one cached engine prevents duplicate relay WebSockets (which the relay closes with
 * code 4000 "replaced") and lets the transparent assistant overlay open right over any app or
 * over the lock screen using the real Minerva Flutter shader, then expand into [MainActivity]
 * with zero reconnect or display reload.
 */
object MinervaEngine {
    const val ENGINE_ID = "minerva_engine"
    const val MIC_REQUEST = 7
    const val NOTIFICATIONS_REQUEST = 8
    const val CONTACTS_REQUEST = 9

    private data class PendingContactsRequest(
        val query: String,
        val limit: Int,
        val result: MethodChannel.Result,
    )

    private val mainHandler = Handler(Looper.getMainLooper())

    private var appContext: Context? = null
    private var engine: FlutterEngine? = null
    private var audio: VoiceAudio? = null
    private var contacts: PhoneContacts? = null
    private var links: MethodChannel? = null
    private var assist: MethodChannel? = null
    private var listeningNotification: MethodChannel? = null

    private var mainActivity: MainActivity? = null
    private var mainActivityStarted = false
    private var mainActivityResumed = false
    private var activeAssist: AssistActivity? = null
    private var assistActivityStarted = false
    private var pendingStart: Pair<Int, MethodChannel.Result>? = null
    private var pendingContacts: PendingContactsRequest? = null
    private var initialLink: String? = null
    private var initialAssist = false
    private var dartReady = false
    private var activeNotification: LinkService.Payload? = null
    private var askedNotificationPermission = false

    /** True while [MainActivity] owns an active app session (foreground or kept alive in background). */
    @Volatile var appSessionOwned: Boolean = false
        private set

    private var overlayActive = false
    private var overlayFromKeyguard = false
    private var cornerRadii: List<Double> = listOf(0.0, 0.0, 0.0, 0.0)

    private val isInForeground: Boolean
        get() = mainActivityStarted || assistActivityStarted

    private val currentActivity: Activity?
        get() = activeAssist ?: mainActivity

    private val foregroundActivity: Activity?
        get() = activeAssist?.takeIf { !it.isFinishing && !it.isDestroyed }
            ?: mainActivity?.takeIf { mainActivityResumed && !it.isFinishing && !it.isDestroyed }

    fun hasContactsPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.READ_CONTACTS) == PackageManager.PERMISSION_GRANTED

    fun hasMicPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    fun hasNotificationPermission(context: Context): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }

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
        val voice = VoiceAudio(app, initialForeground = isInForeground)
        voice.setForeground(isInForeground)
        audio = voice

        EventChannel(messenger, "minerva/audio_events").setStreamHandler(voice)
        MethodChannel(messenger, "minerva/audio").setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val rate = call.argument<Int>("playRate") ?: 44100
                    if (hasMicPermission(app)) {
                        startAudio(rate, result)
                    } else {
                        val act = currentActivity
                        if (act != null) {
                            pendingStart?.second?.error("superseded", "a newer start call", null)
                            pendingStart = rate to result
                            (act as? AssistActivity)?.markAwaitingSystemDialog()
                            val permissions = mutableListOf(Manifest.permission.RECORD_AUDIO)
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                                !hasNotificationPermission(app) &&
                                !askedNotificationPermission
                            ) {
                                askedNotificationPermission = true
                                permissions.add(Manifest.permission.POST_NOTIFICATIONS)
                            }
                            act.requestPermissions(permissions.toTypedArray(), MIC_REQUEST)
                        } else {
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
                "setMicMuted" -> {
                    val muted = call.arguments as? Boolean ?: false
                    voice.setMicMuted(muted)
                    result.success(null)
                }
                "shutdown" -> {
                    voice.release()
                    activeNotification = null
                    LinkService.stop(app)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        listeningNotification = MethodChannel(messenger, "minerva/listening_notification").also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "show" -> {
                        val payload = LinkService.Payload(
                            title = call.argument<String>("title")?.takeIf { it.isNotBlank() }
                                ?: app.getString(R.string.app_name),
                            text = call.argument<String>("text")?.takeIf { it.isNotBlank() }
                                ?: app.getString(R.string.listening_notification_fallback),
                            muteLabel = call.argument<String>("muteLabel")?.takeIf { it.isNotBlank() }
                                ?: app.getString(R.string.listening_notification_mute),
                            wakeMode = call.argument<Boolean>("wakeMode") == true,
                        )
                        activeNotification = payload
                        maybeRequestNotificationPermission(app)
                        LinkService.sync(app, payload)
                        result.success(null)
                    }
                    "hide" -> {
                        activeNotification = null
                        LinkService.stop(app)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        val phoneContacts = PhoneContacts(app)
        contacts = phoneContacts
        MethodChannel(messenger, "minerva/contacts").setMethodCallHandler { call, result ->
            if (call.method == "search") {
                val query = call.argument<String>("query") ?: ""
                val limit = (call.argument<Number>("limit")?.toInt() ?: 25).coerceIn(1, 100)
                if (hasContactsPermission(app)) {
                    phoneContacts.searchAsync(query, limit, result)
                } else {
                    val act = foregroundActivity
                    if (act != null) {
                        pendingContacts?.result?.error("superseded", "a newer contacts search call", null)
                        pendingContacts = PendingContactsRequest(query, limit, result)
                        (act as? AssistActivity)?.markAwaitingSystemDialog()
                        act.requestPermissions(arrayOf(Manifest.permission.READ_CONTACTS), CONTACTS_REQUEST)
                    } else {
                        result.error(
                            "permission_required",
                            "Contacts permission is not granted on the phone yet and Minerva is in the background. Open Minerva on the phone and try again to allow Contacts access.",
                            null,
                        )
                    }
                }
            } else {
                result.notImplemented()
            }
        }
        MethodChannel(messenger, "minerva/phone").setMethodCallHandler(PhoneControl(app))
        MethodChannel(messenger, "minerva/auth").setMethodCallHandler(Biometrics(app) { currentActivity })
        MethodChannel(messenger, "minerva/webview").setMethodCallHandler { call, result ->
            if (call.method == "snapshot") {
                val act = mainActivity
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
                            "cornerRadii" to cornerRadii,
                        )
                        initialAssist = false
                        result.success(payload)
                    }
                    "expand" -> {
                        val forDisplay = call.argument<Boolean>("forDisplay") ?: false
                        val act = activeAssist
                        if (act != null) {
                            act.expandToApp(forDisplay)
                        } else {
                            launchMainActivityFallback(app, fromAssist = true, expanded = true, showOverLock = false)
                        }
                        result.success(null)
                    }
                    "dismiss", "hide" -> {
                        val keepAlive = call.argument<Boolean>("keepSessionAlive") ?: false
                        activeAssist?.dismissOverlay(keepAlive)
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

    private fun startAudio(rate: Int, result: MethodChannel.Result) {
        try {
            result.success(audio!!.start(rate))
        } catch (e: Exception) {
            result.error("audio", e.message, null)
        }
    }

    private fun maybeRequestNotificationPermission(app: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (hasNotificationPermission(app) || askedNotificationPermission) return
        if (pendingStart != null) return
        val act = mainActivity ?: return
        askedNotificationPermission = true
        act.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATIONS_REQUEST)
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray) {
        val app = appContext ?: return
        when (requestCode) {
            MIC_REQUEST -> {
                val (rate, result) = pendingStart ?: return
                pendingStart = null
                if (hasMicPermission(app)) {
                    startAudio(rate, result)
                } else {
                    result.error("permission", "microphone permission denied", null)
                }
            }
            NOTIFICATIONS_REQUEST -> {
                if (hasNotificationPermission(app)) {
                    activeNotification?.let { LinkService.sync(app, it) }
                }
            }
            CONTACTS_REQUEST -> {
                val req = pendingContacts ?: return
                pendingContacts = null
                if (hasContactsPermission(app)) {
                    contacts?.searchAsync(req.query, req.limit, req.result)
                } else {
                    req.result.error(
                        "permission_denied",
                        "Contacts permission was denied on the phone. Allow Contacts in Android Settings > Apps > Minerva > Permissions and retry.",
                        null,
                    )
                }
            }
        }
    }

    /** Called by [LinkService] when the user taps the notification's Mute quick action. */
    fun onNotificationMute(context: Context) {
        activeNotification = null
        if (dartReady) {
            mainHandler.post { listeningNotification?.invokeMethod("mute", null) }
        } else {
            audio?.release()
            LinkService.stop(context)
        }
    }

    /** Called by [LinkService] when the user swipes Minerva away from Android Recents. */
    fun onAppTaskRemoved(context: Context) {
        activeNotification = null
        appSessionOwned = false
        if (!overlayActive) {
            if (dartReady) {
                mainHandler.post { assist?.invokeMethod("app_closed", null) }
            } else {
                audio?.release()
                LinkService.stop(context)
            }
        }
    }

    // ---------------------------------------------------------------- MainActivity hooks

    fun attachActivity(activity: MainActivity, link: String?, fromAssist: Boolean) {
        mainActivity = activity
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

    fun onMainActivityStarted(activity: MainActivity) {
        mainActivity = activity
        mainActivityStarted = true
        audio?.setForeground(isInForeground)
    }

    fun onMainActivityResumed(activity: MainActivity, fromAssist: Boolean, expandedFromOverlay: Boolean) {
        mainActivity = activity
        mainActivityStarted = true
        mainActivityResumed = true
        appSessionOwned = true
        overlayActive = false
        overlayFromKeyguard = false
        val app = appContext ?: activity.applicationContext
        activeNotification?.let { payload ->
            maybeRequestNotificationPermission(app)
            if (!LinkService.isRunning) LinkService.sync(app, payload)
        }
        audio?.onAppResumed()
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

    fun onMainActivityPaused(activity: MainActivity) {
        if (mainActivity === activity) {
            mainActivityResumed = false
        }
    }

    fun onMainActivityStopped(activity: MainActivity, transient: Boolean) {
        if (mainActivity === activity && !transient) {
            mainActivityStarted = false
            audio?.setForeground(isInForeground)
        }
    }

    fun detachActivity(activity: MainActivity, finishing: Boolean) {
        if (mainActivity !== activity) return
        mainActivity = null
        mainActivityResumed = false
        mainActivityStarted = false
        if (finishing) {
            if (activeAssist == null) {
                pendingContacts?.let { req ->
                    pendingContacts = null
                    req.result.error(
                        "permission_denied",
                        "Contacts permission request was cancelled because Minerva closed.",
                        null,
                    )
                }
            }
            appSessionOwned = false
            if (!overlayActive) {
                if (dartReady) {
                    assist?.invokeMethod("app_closed", null)
                } else {
                    audio?.release()
                    activeNotification = null
                    appContext?.let { LinkService.stop(it) }
                }
            }
        }
    }

    // ---------------------------------------------------------------- AssistActivity hooks

    /** Marks overlay active before `super.onCreate()` so cold starts paint transparent on frame 1. */
    fun prepareAssistLaunch(fromKeyguard: Boolean) {
        overlayActive = true
        overlayFromKeyguard = fromKeyguard
    }

    fun onAssistActivityStarted(activity: AssistActivity) {
        activeAssist = activity
        assistActivityStarted = true
        audio?.setForeground(isInForeground)
    }

    fun onAssistActivityResumed(activity: AssistActivity) {
        if (activeAssist === activity) {
            assistActivityStarted = true
            audio?.onAppResumed()
        }
    }

    fun onAssistActivityStopped(activity: AssistActivity, transient: Boolean) {
        if (activeAssist === activity && !transient) {
            assistActivityStarted = false
            audio?.setForeground(isInForeground)
        }
    }

    /**
     * Called when [AssistActivity] is shown. Returns whether [MainActivity] already owned an
     * active session before the overlay opened.
     */
    fun onAssistShow(activity: AssistActivity, fromKeyguard: Boolean): Boolean {
        val wasAppOwned = appSessionOwned
        activeAssist = activity
        overlayActive = true
        overlayFromKeyguard = fromKeyguard

        val app = activity.applicationContext
        ensureStarted(app)
        activeNotification?.let { payload ->
            if (!LinkService.isRunning) LinkService.sync(app, payload)
        }

        if (dartReady) {
            val (w, h) = logicalScreenSize(app)
            assist?.invokeMethod(
                "assist_show",
                mapOf(
                    "fromKeyguard" to fromKeyguard,
                    "screenWidth" to w,
                    "screenHeight" to h,
                    "cornerRadii" to cornerRadii,
                ),
            )
        }
        return wasAppOwned
    }

    fun updateCornerRadii(radii: List<Double>) {
        if (radii == cornerRadii) return
        cornerRadii = radii
        if (dartReady && overlayActive) {
            assist?.invokeMethod("assist_corners", mapOf("cornerRadii" to radii))
        }
    }

    fun onAssistHide(activity: AssistActivity, suspend: Boolean) {
        if (activeAssist !== activity) return
        activeAssist = null
        assistActivityStarted = false
        overlayActive = false
        overlayFromKeyguard = false
        if (dartReady) {
            assist?.invokeMethod("assist_hide", mapOf("suspend" to suspend))
            if (!suspend) {
                audio?.setForeground(isInForeground)
            }
        } else if (suspend) {
            audio?.release()
            activeNotification = null
            appContext?.let { LinkService.stop(it) }
        } else {
            audio?.setForeground(isInForeground)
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
