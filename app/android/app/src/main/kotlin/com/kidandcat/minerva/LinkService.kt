package com.kidandcat.minerva

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.os.Build
import android.os.IBinder

/**
 * Keeps the microphone and relay link alive while Minerva is actively listening in the background,
 * and shows a persistent, silent notification so the user always knows when the mic is open.
 *
 * Started as a [ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE] foreground service only while at
 * least one paired Minerva is connected and listening (active or wake-word/blue standby), updated
 * in place when the listening mode or language changes, and stopped immediately when muted,
 * disconnected, or closed.
 */
class LinkService : Service() {
    data class Payload(
        val title: String,
        val text: String,
        val muteLabel: String,
        val wakeMode: Boolean,
    )

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startInFlight = false
        if (intent?.action == ACTION_MUTE) {
            wantedState = null
            isRunning = false
            stopForegroundAndClear()
            MinervaEngine.onNotificationMute(applicationContext)
            stopSelf()
            return START_NOT_STICKY
        }

        if (!MinervaEngine.hasMicPermission(this)) {
            isRunning = false
            stopForegroundAndClear()
            stopSelf()
            return START_NOT_STICKY
        }

        val initial = wantedState ?: payloadFromIntent(this, intent)
        val notification = buildNotification(this, initial)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (_: Exception) {
            // Not allowed now (e.g. background FGS restriction on Android 14+): MinervaEngine will
            // retry automatically as soon as the app returns to the foreground.
            isRunning = false
            stopSelf()
            return START_NOT_STICKY
        }

        isRunning = true

        // If stop() was requested while startForegroundService() was queued by Android, tear down
        // immediately now that startForeground() has satisfied the OS contract.
        val latest = wantedState
        if (latest == null) {
            isRunning = false
            stopForegroundAndClear()
            stopSelf()
            return START_NOT_STICKY
        }
        if (latest != initial) {
            updatePostedNotification(this, latest)
        }
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        wantedState = null
        startInFlight = false
        isRunning = false
        stopForegroundAndClear()
        MinervaEngine.onAppTaskRemoved(applicationContext)
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        isRunning = false
        startInFlight = false
        if (wantedState == null) {
            cancelNotification(this)
        }
        super.onDestroy()
    }

    private fun stopForegroundAndClear() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Exception) {
        }
        cancelNotification(this)
    }

    companion object {
        const val NOTIFICATION_ID = 1
        const val CHANNEL_ID = "minerva_listening"
        private const val LEGACY_CHANNEL_ID = "minerva_link"

        const val ACTION_SHOW = "com.kidandcat.minerva.action.LISTENING_SHOW"
        const val ACTION_MUTE = "com.kidandcat.minerva.action.LISTENING_MUTE"

        private const val EXTRA_TITLE = "title"
        private const val EXTRA_TEXT = "text"
        private const val EXTRA_MUTE_LABEL = "mute_label"
        private const val EXTRA_WAKE_MODE = "wake_mode"

        private const val REQUEST_OPEN = 100
        private const val REQUEST_MUTE = 101

        @Volatile var isRunning: Boolean = false
            private set
        @Volatile private var startInFlight: Boolean = false
        @Volatile private var wantedState: Payload? = null
        @Volatile private var channelReady: Boolean = false

        /** Shows, updates in place, or hides the persistent listening notification. */
        fun sync(context: Context, payload: Payload?) {
            if (payload == null) {
                stop(context)
                return
            }
            wantedState = payload
            if (isRunning) {
                updatePostedNotification(context, payload)
                return
            }
            if (startInFlight) return
            if (!MinervaEngine.hasMicPermission(context)) return

            val intent = Intent(context, LinkService::class.java)
                .setAction(ACTION_SHOW)
                .putExtra(EXTRA_TITLE, payload.title)
                .putExtra(EXTRA_TEXT, payload.text)
                .putExtra(EXTRA_MUTE_LABEL, payload.muteLabel)
                .putExtra(EXTRA_WAKE_MODE, payload.wakeMode)
            try {
                startInFlight = true
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (_: Exception) {
                // Background start refused on Android 12-14+: the next foreground resume will retry.
                startInFlight = false
            }
        }

        /** Immediately removes the persistent listening notification and stops the service. */
        fun stop(context: Context) {
            wantedState = null
            if (isRunning) {
                isRunning = false
                cancelNotification(context)
                try {
                    context.stopService(Intent(context, LinkService::class.java))
                } catch (_: Exception) {
                }
            } else if (!startInFlight) {
                cancelNotification(context)
            }
            // When startInFlight is true, onStartCommand() will run momentarily, satisfy Android's
            // startForeground() requirement, see wantedState == null, and stop itself cleanly.
        }

        private fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            if (!channelReady) {
                // Remove the legacy hardcoded channel from earlier builds so Android uses the new
                // silent low-importance channel cleanly on upgraded installs.
                nm.deleteNotificationChannel(LEGACY_CHANNEL_ID)
                channelReady = true
            }
            val channel = NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.listening_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = context.getString(R.string.listening_channel_description)
                setSound(null, null)
                enableVibration(false)
                enableLights(false)
                setShowBadge(false)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            }
            nm.createNotificationChannel(channel)
        }

        private fun updatePostedNotification(context: Context, payload: Payload) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            try {
                nm.notify(NOTIFICATION_ID, buildNotification(context, payload))
            } catch (_: Exception) {
            }
        }

        private fun cancelNotification(context: Context) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            try {
                nm.cancel(NOTIFICATION_ID)
            } catch (_: Exception) {
            }
        }

        private fun payloadFromIntent(context: Context, intent: Intent?): Payload = Payload(
            title = intent?.getStringExtra(EXTRA_TITLE)?.takeIf { it.isNotBlank() }
                ?: context.getString(R.string.app_name),
            text = intent?.getStringExtra(EXTRA_TEXT)?.takeIf { it.isNotBlank() }
                ?: context.getString(R.string.listening_notification_fallback),
            muteLabel = intent?.getStringExtra(EXTRA_MUTE_LABEL)?.takeIf { it.isNotBlank() }
                ?: context.getString(R.string.listening_notification_mute),
            wakeMode = intent?.getBooleanExtra(EXTRA_WAKE_MODE, false) == true,
        )

        fun buildNotification(context: Context, payload: Payload): Notification {
            ensureChannel(context)
            val openIntent = Intent(context, MainActivity::class.java).addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_REORDER_TO_FRONT,
            )
            val openPendingIntent = PendingIntent.getActivity(
                context,
                REQUEST_OPEN,
                openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val muteIntent = Intent(context, LinkService::class.java).setAction(ACTION_MUTE)
            val mutePendingIntent = PendingIntent.getService(
                context,
                REQUEST_MUTE,
                muteIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
                    .setPriority(Notification.PRIORITY_LOW)
                    .setDefaults(0)
            }

            builder
                .setSmallIcon(R.drawable.ic_stat_mic)
                .setContentTitle(payload.title)
                .setContentText(payload.text)
                .setContentIntent(openPendingIntent)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setCategory(Notification.CATEGORY_SERVICE)
                .setVisibility(Notification.VISIBILITY_PUBLIC)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val muteAction = Notification.Action.Builder(
                    Icon.createWithResource(context, R.drawable.ic_stat_mic_off),
                    payload.muteLabel,
                    mutePendingIntent,
                ).build()
                builder.addAction(muteAction)
            } else {
                @Suppress("DEPRECATION")
                builder.addAction(0, payload.muteLabel, mutePendingIntent)
            }

            return builder.build()
        }
    }
}
