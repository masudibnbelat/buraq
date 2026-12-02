// Location: android/app/src/main/kotlin/com/buraq/app/MainActivity.kt
package com.buraq.app

import android.app.PictureInPictureParams
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Rational
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    // Picture-in-picture (v1.4.13): Dart sets this true only while
    // a VIDEO call is ringing (outgoing) or connected — audio calls
    // never enter PiP, they just keep going on audio. When the user
    // presses Home, onUserLeaveHint enters PiP so they keep SEEING
    // the call in a small floating window; tapping it returns to
    // the full CallScreen. PiP entry/exit is reported back to Dart
    // so CallScreen can render its video-only layout.
    private var pipEnabled = false
    private var pipChannel: MethodChannel? = null

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (!pipEnabled) return
        try {
            val params = PictureInPictureParams.Builder()
                .setAspectRatio(Rational(9, 16))
                .apply {
                    // Android 12+: enter PiP automatically on Home
                    // too, not only via this callback.
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        setAutoEnterEnabled(true)
                    }
                }
                .build()
            enterPictureInPictureMode(params)
        } catch (_: Exception) {
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        pipChannel?.invokeMethod("pipChanged", isInPictureInPictureMode)
    }
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Picture-in-picture (channel "burak/pip", v1.4.13).
        // CallService sets pipEnabled only for a live VIDEO call;
        // MainActivity enters PiP on Home and reports entry/exit
        // back so CallScreen can switch to its video-only layout.
        pipChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "burak/pip",
        ).apply {
            setMethodCallHandler { call, result ->
                if (call.method == "setPipEnabled") {
                    pipEnabled = call.argument<Boolean>("enabled") ?: false
                    result.success(true)
                } else {
                    result.notImplemented()
                }
            }
        }
        // In-app update installer (channel "burak/install"). The
        // open_file_plus plugin cannot be used: it still uses the
        // old v1 embedding (PluginRegistry.Registrar), which Flutter
        // 3.50 removed. This does the same thing with the app's own
        // FileProvider (see AndroidManifest + res/xml/filepaths.xml).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "burak/install")
            .setMethodCallHandler { call, result ->
                if (call.method == "installApk") {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.error("NO_PATH", "No APK path given", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val file = File(path)
                        val uri: Uri = FileProvider.getUriForFile(
                            this,
                            "${applicationContext.packageName}.fileprovider",
                            file,
                        )
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, "application/vnd.android.package-archive")
                            addFlags(
                                Intent.FLAG_ACTIVITY_NEW_TASK or
                                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                            )
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("INSTALL_FAILED", e.message, null)
                    }
                } else {
                    result.notImplemented()
                }
            }
        // Screen Share foreground service (channel "burak/share").
        // MediaProjection on Android 14+ must run from a foreground
        // service of type mediaProjection, and on Android 12/13 the
        // capture dies without one. Dart calls startProjectionService
        // BEFORE getDisplayMedia and stopProjectionService when the
        // share ends. Both calls always answer true/false and never
        // throw to Dart — a missing/failed service must never block
        // the capture itself, which reports its own error.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "burak/share")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startProjectionService" -> {
                        try {
                            val intent = Intent(
                                this,
                                MediaProjectionService::class.java,
                            )
                            ContextCompat.startForegroundService(this, intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "stopProjectionService" -> {
                        try {
                            stopService(
                                Intent(this, MediaProjectionService::class.java),
                            )
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        // Ongoing-call foreground service (channel "burak/call",
        // v1.4.12). CallService starts it when a call's
        // PeerConnection is built and stops it on hangup / remote
        // hangup / error, so leaving the app no longer cuts the
        // call. Both calls always answer and never throw to Dart.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "burak/call")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startCallService" -> {
                        try {
                            val intent = Intent(
                                this,
                                CallForegroundService::class.java,
                            )
                            ContextCompat.startForegroundService(this, intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "stopCallService" -> {
                        try {
                            stopService(
                                Intent(this, CallForegroundService::class.java),
                            )
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        // Notification switch (channel "burak/notifications", v1.1.30).
        // The Flutter plugin cannot read the OS-level switch:
        // areNotificationsEnabled() is false when the user turned
        // Buraq's notifications off in Settings (Android 12) or
        // denied the runtime permission (Android 13+) — either way
        // the system drops every banner silently and Dart never
        // knows. Dart checks this once per launch on Home and, when
        // off, offers to open the notification settings below.
        // Both calls always answer true/false and never throw.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "burak/notifications")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "areNotificationsEnabled" -> {
                        try {
                            result.success(
                                NotificationManagerCompat.from(this).areNotificationsEnabled(),
                            )
                        } catch (e: Exception) {
                            result.success(true)
                        }
                    }
                    "openNotificationSettings" -> {
                        try {
                            val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
