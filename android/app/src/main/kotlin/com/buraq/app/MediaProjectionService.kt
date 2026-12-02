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

/// Foreground service that keeps a Screen/Camera Share alive while
/// the capture runs.
///
/// WHY THIS EXISTS: on Android 14+ a MediaProjection capture must
/// run from a foreground service of type mediaProjection (and on
/// Android 12/13 the capture is killed as soon as the app leaves
/// the foreground without one). Camera share needs the camera
/// service type or Android stops the camera when the app is
/// backgrounded. flutter_webrtc's capture itself had no service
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
        val isCamera = kind == "camera"
        val notification = buildNotification(isCamera)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val type = if (isCamera) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
                    } else {
                        0
                    }
                } else {
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
                }
                if (type != 0) {
                    startForeground(NOTIFICATION_ID, notification, type)
                } else {
                    @Suppress("DEPRECATION")
                    startForeground(NOTIFICATION_ID, notification)
                }
            } else {
                @Suppress("DEPRECATION")
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: Exception) {
            // Could not go foreground (e.g. permission missing on
            // this build) — stop instead of leaving a half-started
            // service behind. The capture itself reports its own
            // error to Dart; this service never throws to Dart.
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
        try {
            stopForeground(true)
        } catch (_: Exception) {
        }
        super.onDestroy()
    }

    private fun buildNotification(isCamera: Boolean): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager =
                getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "Screen sharing",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "Shown while your screen or camera is being shared"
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
                if (isCamera) "Sharing your camera" else "Sharing your screen",
            )
            .setContentText(
                if (isCamera) {
                    "Buraq is sharing your camera — tap Stop to end"
                } else {
                    "Buraq is sharing your screen — tap Stop to end"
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
