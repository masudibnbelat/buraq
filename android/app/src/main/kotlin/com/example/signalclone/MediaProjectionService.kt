// Location: android/app/src/main/kotlin/com/example/signalclone/MediaProjectionService.kt
package com.example.signalclone

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat

/// Foreground service that keeps Screen Share alive while the
/// MediaProjection capture runs.
///
/// WHY THIS EXISTS: on Android 14+ a MediaProjection capture must
/// run from a foreground service of type mediaProjection (and on
/// Android 12/13 the capture is killed as soon as the app leaves
/// the foreground without one). flutter_webrtc's getDisplayMedia
/// shows the system prompt, but the capture itself had no service
/// behind it — on the realme 7 Pro the app was simply closed the
/// moment sharing started. Starting this service BEFORE
/// getDisplayMedia (via the "burak/share" MethodChannel in
/// MainActivity, called from ShareService) gives the capture a
/// service to live in. Camera share does NOT start it.
///
/// The notification is low-importance and ongoing ("Sharing your
/// screen") — Android requires a visible notification for any
/// foreground service, and the user must be able to see that their
/// screen is being shared.
class MediaProjectionService : Service() {

    companion object {
        const val CHANNEL_ID = "buraq_screen_share"
        const val NOTIFICATION_ID = 2001
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = buildNotification()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
                )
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
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        try {
            stopForeground(true)
        } catch (_: Exception) {
        }
        super.onDestroy()
    }

    private fun buildNotification(): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager =
                getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "Screen sharing",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "Shown while your screen is being shared"
                }
                manager.createNotificationChannel(channel)
            }
        }
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setContentTitle("Sharing your screen")
            .setContentText("Buraq is sharing your screen")
            .setOngoing(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }
}
