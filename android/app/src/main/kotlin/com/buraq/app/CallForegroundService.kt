// Location: android/app/src/main/kotlin/com/buraq/app/CallForegroundService.kt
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

/// Foreground service that keeps a 1-1 call alive when the user
/// leaves the app (v1.4.12).
///
/// WHY THIS EXISTS: "App theke ber hole call kete jay" — leaving the
/// app cut the call. The WebRTC audio had NO foreground service
/// behind it (FOREGROUND_SERVICE_PHONE_CALL was declared in the
/// manifest but never used), so Android stopped the audio / killed
/// the process once the app was backgrounded. Starting this service
/// when the call's PeerConnection is built (CallService, channel
/// "burak/call") shows an ongoing "On a call" notification and keeps
/// the call alive until hangup / remote hangup / error stops it.
/// The service never ends a call itself — it only keeps the audio
/// running; CallService still owns hangup.
class CallForegroundService : Service() {

    companion object {
        const val CHANNEL_ID = "buraq_ongoing_call"
        const val NOTIFICATION_ID = 2002
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = buildNotification()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                // v1.4.15: phoneCall | camera | microphone. phoneCall
                // alone covers the mic for a call, but NOT the camera:
                // once the activity is gone (PiP dismissed) the
                // process is backgrounded, and on Android 12+ a
                // backgrounded process needs the matching FGS type
                // to keep using the camera. Without the camera type
                // the video sender could lose camera access when
                // PiP closed, so the peer saw a frozen / black frame
                // while the audio kept going. v2.6.8: CAMERA and
                // MICROPHONE types BOTH appeared in API 30 (R) — the
                // old code OR'd CAMERA in unguarded inside this
                // API 29+ branch while the comment claimed both
                // were guarded. On API 29 only phoneCall exists, so
                // both bits are added only on R+ (camera/mic
                // access is not FGS-type-gated on Q, so dropping
                // them there loses nothing). The manifest declares
                // phoneCall|camera|microphone plus the
                // FOREGROUND_SERVICE_MICROPHONE permission.
                var type = ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA or
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                }
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    type,
                )
            } else {
                @Suppress("DEPRECATION")
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: Exception) {
            // Could not go foreground — stop instead of leaving a
            // half-started service behind. The call itself reports
            // its own state to Dart; this service never throws.
            stopSelf()
        }
        // v1.4.13: STICKY, not NOT_STICKY. If Android kills the
        // process while a call is live (Recents swipe / memory
        // pressure), the service is recreated so the call has a
        // foreground anchor to come back to; the Dart side then
        // rejoins the same call from the persisted session.
        // NOT_STICKY used to let the service die with the task and
        // the call with it.
        return START_STICKY
    }

    // v1.4.13: swiping the app away from Recents must NOT end the
    // call. The default onTaskRemoved does nothing — but it is
    // overridden here explicitly so no future edit can
    // accidentally stop the service (and the call) on task removal.
    // The service only stops when Dart stops it on a real hangup /
    // remote hangup / error (CallService._cleanup).
    override fun onTaskRemoved(rootIntent: Intent?) {
        // Deliberately no stopSelf() and no call teardown here.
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
                    "Ongoing call",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "Shown while you are on a Tabut call"
                }
                manager.createNotificationChannel(channel)
            }
        }
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_menu_call)
            .setContentTitle("On a call")
            .setContentText("Tabut call in progress — tap to return")
            .setContentIntent(
                PendingIntent.getActivity(
                    this,
                    0,
                    Intent(this, MainActivity::class.java).apply {
                        flags =
                            Intent.FLAG_ACTIVITY_SINGLE_TOP or
                            Intent.FLAG_ACTIVITY_CLEAR_TOP
                    },
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                ),
            )
            .setOngoing(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }
}
