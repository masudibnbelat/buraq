// Location: android/app/src/main/kotlin/com/buraq/app/MediaProjectionService.kt
package com.buraq.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat

/// Foreground service that keeps a Screen/Camera/Microphone Share
/// alive while the capture runs.
///
/// WHY THIS EXISTS: on Android 14+ a MediaProjection capture must
/// run from a foreground service of type mediaProjection (and on
/// Android 12/13 the capture is killed as soon as the app leaves
/// the foreground without one). Camera share needs the camera
/// service type or Android stops the camera when the app is
/// backgrounded; v1.7.9 both shares also capture the mic, so the
/// microphone type is combined in too. flutter_webrtc's capture itself had no service
/// behind it — on the realme 7 Pro the app was simply closed the
/// moment sharing started.
///
/// v1.4.14 — SURVIVAL: the old service returned START_NOT_STICKY
/// and had no onTaskRemoved, so swiping the app from Recents
/// killed the process AND the service — the share froze on the
/// viewer's side at once. It is now START_STICKY with an explicit
/// no-op onTaskRemoved (never stops itself on task removal), so
/// Home / Recents swipe keeps the capture + WebRTC sending alive.
/// Together with MainActivity's cached FlutterEngine (the Dart
/// isolate survives the swipe too), the viewers keep receiving
/// fresh frames. The service only stops when Dart stops it on a
/// real Stop, or when the user taps the Stop action in its own
/// notification — that action stops the service, the process then
/// dies, and the server's 10 s dead-host grace ends the viewers
/// cleanly instead of freezing them. A true Force Stop still kills
/// everything; nothing in the app can survive that.
///
/// The notification is ongoing ("Sharing your screen/camera") with
/// a Stop action — Android requires a visible notification for any
/// foreground service, and the user must be able to see that their
/// screen/camera is being shared and stop it from anywhere.
class MediaProjectionService : Service() {

    companion object {
        const val CHANNEL_ID = "buraq_screen_share"
        const val NOTIFICATION_ID = 2001
        const val ACTION_STOP_SHARE = "com.buraq.app.STOP_SHARE"
        const val EXTRA_SHARE_KIND = "share_kind"

        // v2.6.4: true once startForeground() has actually run,
        // false again in onDestroy / on a failed start. Dart
        // polls this ("burak/share" isShareServiceForeground)
        // before capturing: startForegroundService() only queues
        // the start, so Dart used to call getDisplayMedia while
        // the service was not foreground yet and Android 14+
        // refused the capture outright.
        @Volatile
        var isForeground = false
            private set
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // The notification's Stop action: stop the service. The
        // share itself ends through the server's dead-host grace
        // (the host socket dies with the process) — viewers see
        // "Share ended", never a frozen frame.
        if (intent?.action == ACTION_STOP_SHARE) {
            stopSelf()
            return START_NOT_STICKY
        }
        val kind = intent?.getStringExtra(EXTRA_SHARE_KIND) ?: "screen"
        val notification = buildNotification(kind)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                // v1.7.6: microphone is a third kind — it needs
                // FOREGROUND_SERVICE_TYPE_MICROPHONE (API 30+),
                // NOT mediaProjection: starting a mediaProjection
                // service with no projection token is refused on
                // Android 14, so the old fall-through (anything
                // not "camera" = mediaProjection) would have left
                // a mic share with no service at all, and Android
                // would stop the mic the moment the app
                // backgrounded. The manifest must declare the
                // microphone type too (it does since v1.7.6).
                // v1.7.9: BOTH shares carry a mic track now (off
                // by default), so the service combines the
                // microphone type in: screen = mediaProjection |
                // microphone, camera = camera | microphone. Without
                // the microphone type Android 14 stops the mic the
                // moment the app backgrounds. The "microphone"
                // branch stays for old builds (1.7.6-1.7.8) that
                // still send that kind.
                val type = when (kind) {
                    "camera" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA or
                                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                        } else {
                            0
                        }
                    }
                    "microphone" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                        } else {
                            0
                        }
                    }
                    else -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION or
                                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                        } else {
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
                        }
                    }
                }
                if (type != 0) {
                    startForeground(NOTIFICATION_ID, notification, type)
                } else {
                    @Suppress("DEPRECATION")
                    startForeground(NOTIFICATION_ID, notification)
                }
                // v2.6.4: the service IS foreground now — Dart
                // may start the capture.
                isForeground = true
            } else {
                @Suppress("DEPRECATION")
                startForeground(NOTIFICATION_ID, notification)
                isForeground = true
            }
        } catch (e: Exception) {
            // Could not go foreground (e.g. permission missing on
            // this build) — stop instead of leaving a half-started
            // service behind. The capture itself reports its own
            // error to Dart; this service never throws to Dart.
            isForeground = false
            stopSelf()
            return START_NOT_STICKY
        }
        // v1.4.14: STICKY, not NOT_STICKY. If Android kills the
        // process while a share is live, the service is recreated
        // so the share has a foreground anchor to come back to.
        return START_STICKY
    }

    // v1.4.14: swiping the app away from Recents must NOT end the
    // share. The default onTaskRemoved does nothing — but it is
    // overridden here explicitly so no future edit can
    // accidentally stop the service (and the share) on task removal.
    // The service only stops when Dart stops it on a real Stop, or
    // via the notification's Stop action above.
    override fun onTaskRemoved(rootIntent: Intent?) {
        // Deliberately no stopSelf() and no share teardown here.
    }

    override fun onDestroy() {
        // v2.6.4: no longer foreground — a later share must
        // wait for a fresh startForeground, not a stale true.
        isForeground = false
        try {
            stopForeground(true)
        } catch (_: Exception) {
        }
        super.onDestroy()
    }

    private fun buildNotification(kind: String): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager =
                getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "Screen sharing",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "Shown while your screen, camera or microphone is being shared"
                }
                manager.createNotificationChannel(channel)
            }
        }
        val stopIntent = PendingIntent.getService(
            this,
            0,
            Intent(this, MediaProjectionService::class.java).apply {
                action = ACTION_STOP_SHARE
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setContentTitle(
                when (kind) {
                    "camera" -> "Sharing your camera"
                    "microphone" -> "Sharing your microphone"
                    else -> "Sharing your screen"
                },
            )
            .setContentText(
                when (kind) {
                    "camera" -> "Tabut is sharing your camera — tap Stop to end"
                    "microphone" -> "Tabut is sharing your microphone — tap Stop to end"
                    else -> "Tabut is sharing your screen — tap Stop to end"
                },
            )
            .setContentIntent(openIntent)
            .addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "Stop",
                stopIntent,
            )
            .setOngoing(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }
}
