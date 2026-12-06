// Location: android/app/src/main/kotlin/com/buraq/app/MainActivity.kt
package com.buraq.app

import android.app.PictureInPictureParams
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.res.AssetFileDescriptor
import android.content.res.Configuration
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.Ringtone
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.util.Rational
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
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
    //
    // v1.6.13, task 6: Dart arms this ONLY while a CallScreen is
    // mounted (CallService._callScreenOpen) — a live video call
    // outlives its screen, so the old call-state-only gate left
    // this true while the user was on chat / home / settings and
    // Home shrank the WHOLE app into a PiP window. And Android
    // 12+ auto-enter (setAutoEnterEnabled(true) in the params
    // below) STICKS once set: the system then auto-enters PiP on
    // Home even after this flag goes false, because auto-enter
    // bypasses onUserLeaveHint. So every disarm below also clears
    // auto-enter (clearAutoEnterPip) — without that, one video
    // call's PiP would make EVERY later Home press PiP the app,
    // call or no call.
    private var pipEnabled = false
    private var pipChannel: MethodChannel? = null

    // v1.4.15: true while a 1-1 call's PeerConnection is live (set
    // from Dart through the "burak/call" channel). onDestroy uses
    // it to tell a real hangup apart from the activity merely
    // dying under a live call (PiP dismissed): in the second case
    // the foreground service must be kept / re-started, never
    // stopped, and Dart must be told the PiP window went away so
    // it can keep the whole PeerConnection alive.
    private var callLive = false

    // Native ringtones (v1.4.14, channel "burak/ringtone"): the
    // device's own ringtone + the caller's ringback, played with
    // android.media.MediaPlayer so they keep ringing when the app
    // is backgrounded and are not subject to the audioplayers
    // audio-focus pausing that silenced the old Dart ringback.
    // One player per sound; stopRingtone releases both.
    private var systemRingtonePlayer: MediaPlayer? = null
    private var ringbackPlayer: MediaPlayer? = null
    private var notificationRingtone: Ringtone? = null

    // CACHED FLUTTER ENGINE (v1.4.14) — the Recents-swipe fix for
    // calls AND share. Root cause of "swipe from Recents cuts the
    // call / freezes the share": a FlutterActivity DESTROYS its
    // engine on destroy by default, so swiping the task away killed
    // the whole Dart isolate — PeerConnection, capture tracks and
    // socket all died in the same instant, even though the
    // foreground service kept the PROCESS alive. The service was
    // never the problem; the engine was. With a cached engine the
    // activity only detaches its view on destroy and Dart keeps
    // running in the background process (anchored by the call /
    // share foreground service), so the media keeps flowing and
    // reopening the app re-attaches to the SAME live call/share
    // screen. When nothing is live there is no foreground service,
    // so Android still kills the idle process normally — no
    // behaviour change when idle. A true Force Stop still kills
    // everything; the rejoin paths are the fallback then.
    override fun provideFlutterEngine(context: Context): FlutterEngine? {
        FlutterEngineCache.getInstance().get(ENGINE_CACHE_ID)?.let { return it }
        val engine = FlutterEngine(context)
        engine.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint.createDefault(),
        )
        FlutterEngineCache.getInstance().put(ENGINE_CACHE_ID, engine)
        return engine
    }

    override fun shouldDestroyEngineWithHost(): Boolean = false

    companion object {
        private const val ENGINE_CACHE_ID = "buraq_engine"
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (!pipEnabled || isFinishing) return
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

    // v1.6.13, task 6: clear Android 12+ auto-enter. The params
    // passed to enterPictureInPictureMode stick on the activity:
    // once a video call set autoEnter=true, the system keeps
    // auto-entering PiP on every Home press — even after Dart
    // sets pipEnabled=false (call ended, call screen gone) —
    // because auto-enter bypasses onUserLeaveHint's gate. That
    // is the second half of "the whole app PiPs on Home": the
    // first PiP'd call poisoned every later Home press, with no
    // call at all. Called on every disarm (setPipEnabled(false)
    // and exitPip). S+ only — auto-enter does not exist below it.
    // Best-effort: never throws.
    private fun clearAutoEnterPip() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        try {
            setPictureInPictureParams(
                PictureInPictureParams.Builder()
                    .setAutoEnterEnabled(false)
                    .build(),
            )
        } catch (_: Exception) {
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        // v1.4.15: PiP CLOSE must never end the call. Closing the
        // PiP window finishes this activity, and until now nothing
        // told Dart that apart from the plain pipChanged(false) —
        // which is ALSO what expanding back to fullscreen sends.
        // The two are told apart here: expanding leaves the
        // activity alive (isFinishing == false), dismissing
        // finishes it. Only the dismiss sends "pipDismissed", and
        // Dart answers by keeping the whole PeerConnection alive
        // (audio sender + video sender), re-starting the foreground
        // service and re-persisting the call — never a hangup.
        if (!isInPictureInPictureMode && isFinishing) {
            try {
                pipChannel?.invokeMethod("pipDismissed", null)
            } catch (_: Exception) {
            }
        }
        pipChannel?.invokeMethod("pipChanged", isInPictureInPictureMode)
    }

    // v1.4.15: backup for the PiP-dismiss signal above — the mode
    // callback may not fire on every device / Android version, but
    // onDestroy with isFinishing always runs when the activity
    // dies. If a call is live, the foreground service is re-started
    // (idempotent — it is already running; this only anchors the
    // process if the system dropped it) and Dart is told the PiP
    // window went away. Nothing here ever stops the service or
    // touches the engine: the cached engine (shouldDestroyEngine-
    // WithHost == false) keeps Dart + the PeerConnection alive.
    // A real hangup stops the service from Dart (_cleanup), never
    // from here. The try/catch matters: starting a foreground
    // service from a dying activity can throw on Android 12+
    // (ForegroundServiceStartNotAllowedException) — the already
    // running service still anchors the process then.
    override fun onDestroy() {
        if (isFinishing && callLive) {
            try {
                pipChannel?.invokeMethod("pipDismissed", null)
            } catch (_: Exception) {
            }
            try {
                ContextCompat.startForegroundService(
                    this,
                    Intent(this, CallForegroundService::class.java),
                )
            } catch (_: Exception) {
            }
        }
        super.onDestroy()
    }
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Picture-in-picture (channel "burak/pip", v1.4.13).
        // CallService sets pipEnabled only for a live VIDEO call
        // WITH ITS CALL SCREEN OPEN (v1.6.13, task 6 — the screen
        // mounts/unmounts arm/disarm it); MainActivity enters PiP
        // on Home and reports entry/exit back so CallScreen can
        // switch to its video-only layout. A disarm also clears
        // Android 12+ auto-enter, or Home would keep auto-PiP'ing
        // the whole app after the call (see clearAutoEnterPip).
        pipChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "burak/pip",
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "setPipEnabled" -> {
                        pipEnabled = call.argument<Boolean>("enabled") ?: false
                        // v1.6.13, task 6: a disarm must also clear
                        // Android 12+ auto-enter (see
                        // clearAutoEnterPip) or the next Home press
                        // auto-PiPs the whole app with no call.
                        if (!pipEnabled) clearAutoEnterPip()
                        result.success(true)
                    }
                    // v1.6.12: enter PiP ON DEMAND — the top-left
                    // back button / Android back during a video
                    // call. Same 9:16 params as onUserLeaveHint.
                    // Refuses when PiP is already on, or when
                    // pipEnabled is off (no live video call —
                    // Dart syncs it first, so this is only a
                    // stale-flag guard). Never ends the call.
                    "enterPip" -> {
                        if (isInPictureInPictureMode || !pipEnabled) {
                            result.success(false)
                        } else {
                            try {
                                val params =
                                    PictureInPictureParams.Builder()
                                        .setAspectRatio(Rational(9, 16))
                                        .apply {
                                            if (Build.VERSION.SDK_INT >=
                                                Build.VERSION_CODES.S
                                            ) {
                                                setAutoEnterEnabled(true)
                                            }
                                        }
                                        .build()
                                result.success(
                                    enterPictureInPictureMode(params),
                                )
                            } catch (_: Exception) {
                                result.success(false)
                            }
                        }
                    }
                    // v1.6.3, bug 1: exit an ACTIVE PiP window after
                    // the call ends. setPipEnabled(false) only
                    // stops FUTURE entry — the window itself stayed
                    // on screen after the call, showing the chat /
                    // home behind it. finish() closes the window;
                    // the cached engine keeps Dart alive, so the
                    // user simply stays on their home screen
                    // (WhatsApp behaviour) — the app is NOT brought
                    // to the front. Only finishes when actually in
                    // PiP; otherwise a no-op answering false.
                    // Dart only calls this after the call service
                    // is stopped, so callLive is false and
                    // onDestroy must not restart the foreground
                    // service. Never finishes when not in PiP.
                    "exitPip" -> {
                        if (isInPictureInPictureMode) {
                            pipEnabled = false
                            // v1.6.13, task 6: same auto-enter
                            // clear as setPipEnabled(false) — the
                            // window is closing, so no later Home
                            // press may auto-PiP the app.
                            clearAutoEnterPip()
                            try {
                                finish()
                            } catch (_: Exception) {
                            }
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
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
        // Screen/Camera/Microphone Share foreground service (channel
        // "burak/share"). v1.4.14: startShareService(kind) starts
        // the service for BOTH kinds (screen = mediaProjection,
        // camera = camera type) — camera share never had a service
        // before, so backgrounding stopped the camera at once.
        // v1.7.9: both kinds also capture the mic (off by
        // default) — the service combines the microphone type
        // in for screen and camera (see MediaProjectionService).
        // The old start/stopProjectionService names still work
        // (screen). Dart calls start BEFORE the capture and stop
        // when the share ends. Both calls always answer true/false
        // and never throw to Dart — a missing/failed service must
        // never block the capture itself, which reports its own
        // error.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "burak/share")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startShareService", "startProjectionService" -> {
                        try {
                            val kind =
                                call.argument<String>("kind") ?: "screen"
                            val intent = Intent(
                                this,
                                MediaProjectionService::class.java,
                            ).apply {
                                putExtra("share_kind", kind)
                            }
                            ContextCompat.startForegroundService(this, intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "stopShareService", "stopProjectionService" -> {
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
        // Native ringtones (channel "burak/ringtone", v1.4.14).
        // playSystemRingtone: the DEVICE's own ringtone (what the
        // user picked in the phone's settings) for incoming calls,
        // looped, loud on the speaker. playAssetRingback: the
        // bundled ringback.wav for outgoing calls, looped, speaker.
        // Both take {'headset': true} (v1.4.21): with a headset
        // connected the speaker stays OFF so the ring is heard in
        // the headphone instead of blasted on the speaker.
        // playNotificationSound: the phone's selected notification
        // tone, once, for an incoming message while the chat is
        // open (no notification is shown then). stopRingtone ends
        // both looped players. Every method answers true/false and
        // never throws to Dart — Dart falls back to its bundled
        // audioplayers sounds when the native player fails.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "burak/ringtone")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "playSystemRingtone" -> result.success(
                        playSystemRingtone(
                            call.argument<Boolean>("headset") ?: false,
                        ),
                    )
                    "playAssetRingback" -> result.success(
                        playAssetRingback(
                            call.argument<Boolean>("headset") ?: false,
                        ),
                    )
                    "playNotificationSound" -> {
                        playNotificationSound()
                        result.success(true)
                    }
                    "stopRingtone" -> {
                        stopRingtonePlayers()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        // Clipboard image read (channel "burak/clipboard",
        // v1.4.26): Flutter's Clipboard API only returns text, so
        // an image copied to the clipboard (or a keyboard insert
        // that arrives as a bare content:// URI with no bytes)
        // is read here through ClipboardManager / ContentResolver.
        // Both calls answer null when there is no image or it
        // cannot be read, and never throw to Dart. Images over
        // 20 MB are refused rather than read into memory.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "burak/clipboard")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getClipboardImage" -> {
                        result.success(readClipboardImage())
                    }
                    "readContentUri" -> {
                        val uri = call.argument<String>("uri")
                        result.success(
                            if (uri == null) null else readContentUriBytes(uri),
                        )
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
                            // v1.4.15: remember the call is live so
                            // onDestroy can tell a PiP dismiss apart
                            // from a real hangup.
                            callLive = true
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
                            callLive = false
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
        // Battery-optimisation exemption (channel "burak/battery",
        // v1.6.0, item 10). A live call's foreground service
        // survives a Recents swipe on stock Android, but on
        // realme/ColorOS Doze + the OEM task killer stop the
        // process and its service anyway once the app is
        // backgrounded — the exemption is what keeps the call
        // going. Dart asks once, when a call first connects
        // (main.dart). Both calls always answer and never throw.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "burak/battery")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isIgnoringBatteryOptimizations" -> {
                        try {
                            val powerManager =
                                getSystemService(Context.POWER_SERVICE) as PowerManager
                            result.success(
                                powerManager.isIgnoringBatteryOptimizations(packageName),
                            )
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    }
                    "requestIgnoreBatteryOptimizations" -> {
                        try {
                            val powerManager =
                                getSystemService(Context.POWER_SERVICE) as PowerManager
                            if (powerManager.isIgnoringBatteryOptimizations(packageName)) {
                                result.success(true)
                            } else {
                                val intent =
                                    Intent(
                                        Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                                    ).apply {
                                        data = Uri.parse("package:$packageName")
                                    }
                                startActivity(intent)
                                result.success(true)
                            }
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        // All-files access (channel "burak/storage", v2.5.10): the
        // document manager needs it to list PDF/DOCX/... in Download
        // and Documents (READ_MEDIA_* only covers photos/videos).
        // hasAllFilesAccess: true on Android 10 and below (the normal
        // storage permission is enough there), else the real flag.
        // requestAllFilesAccess opens the system "All files access"
        // screen for this app (falls back to the general list).
        // Both always answer true/false and never throw.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "burak/storage")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasAllFilesAccess" -> {
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                                result.success(
                                    android.os.Environment.isExternalStorageManager(),
                                )
                            } else {
                                result.success(true)
                            }
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    }
                    "requestAllFilesAccess" -> {
                        try {
                            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
                                result.success(true)
                            } else {
                                try {
                                    val intent = Intent(
                                        Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                                    ).apply {
                                        data = Uri.parse("package:$packageName")
                                    }
                                    startActivity(intent)
                                } catch (_: Exception) {
                                    startActivity(
                                        Intent(
                                            Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION,
                                        ),
                                    )
                                }
                                result.success(true)
                            }
                        } catch (_: Exception) {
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
        // Deep link (channel "burak/deeplink", v1.8.9): the
        // browser group-invite page's "Open in Tabut" button
        // (tabut://group-invite/<code>) delivers the URI here.
        // The link is HELD until Dart reads it — getPendingLink
        // only peeks, clearPendingLink drops it after handling —
        // so a link that arrives while the app is locked or logged
        // out is never lost: Dart checks again after unlock /
        // login (main.dart). onNewIntent catches a link that
        // arrives while the app is already running.
        deeplinkChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "burak/deeplink",
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "getPendingLink" -> result.success(pendingDeepLink)
                    "clearPendingLink" -> {
                        pendingDeepLink = null
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        captureDeepLink(intent)
    }

    // Deep link (v1.8.9): keep a tabut:// / buraq:// link that
    // arrived with the launch or a later intent, for Dart to read
    // through the "burak/deeplink" channel. Only group-invite
    // links are kept — anything else is ignored here and dropped
    // by Dart on its first check.
    private var pendingDeepLink: String? = null
    private var deeplinkChannel: MethodChannel? = null

    private fun captureDeepLink(intent: Intent?) {
        val data = intent?.dataString ?: return
        if (data.startsWith("tabut://") || data.startsWith("buraq://")) {
            pendingDeepLink = data
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureDeepLink(intent)
    }

    // -- Native ringtones (v1.4.14) ----------------------------------
    // The device's selected ringtone, looped, on the speaker —
    // unless [headset] is true (v1.4.21), when the speaker stays
    // OFF so the ring is heard in the headphone. Returns false
    // when there is no ringtone to play (Dart falls back to the
    // bundled asset). The player lives in the app process, not the
    // activity, so it keeps ringing while the app is backgrounded
    // or locked. Silent / DND: the ring stream follows the ringer
    // mode, so a silenced phone stays silent.
    private fun playSystemRingtone(headset: Boolean = false): Boolean {
        stopRingtonePlayers()
        return try {
            val uri: Uri = RingtoneManager.getDefaultUri(
                RingtoneManager.TYPE_RINGTONE,
            ) ?: return false
            val audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
            audioManager.isSpeakerphoneOn = !headset
            val player = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build(),
                )
                setDataSource(applicationContext, uri)
                isLooping = true
                prepare()
            }
            systemRingtonePlayer = player
            player.start()
            true
        } catch (_: Exception) {
            stopRingtonePlayers()
            false
        }
    }

    // The bundled ringback.wav (assets/ringback.wav), looped, on
    // the speaker — the caller hears ringing while the call goes
    // out. Same fallback contract as playSystemRingtone, and the
    // same headset rule (v1.4.21): headset connected = speaker
    // off, ringback in the headphone.
    private fun playAssetRingback(headset: Boolean = false): Boolean {
        stopRingtonePlayers()
        return try {
            val audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
            audioManager.isSpeakerphoneOn = !headset
            val fd: AssetFileDescriptor =
                assets.openFd("flutter_assets/assets/ringback.wav")
            val player = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build(),
                )
                setDataSource(fd.fileDescriptor, fd.startOffset, fd.length)
                isLooping = true
                prepare()
            }
            try {
                fd.close()
            } catch (_: Exception) {
            }
            ringbackPlayer = player
            player.start()
            true
        } catch (_: Exception) {
            stopRingtonePlayers()
            false
        }
    }

    // Clipboard image read (v1.4.26, channel "burak/clipboard").
    // Returns {"mime": ..., "data": bytes} for the first image on
    // the clipboard, or null when there is none / it cannot be
    // read. Gboard puts a copied image (or GIF) on the clipboard
    // as a content:// URI with an image/* mime type; plain text
    // clips and non-image URIs return null so Dart can show the
    // "No image in the clipboard." note instead of sending junk.
    private fun readClipboardImage(): Map<String, Any>? {
        return try {
            val clipboard =
                getSystemService(CLIPBOARD_SERVICE) as ClipboardManager
            val clip = clipboard.primaryClip ?: return null
            if (clip.itemCount == 0) return null
            val desc = clip.description
            val mime = desc.getMimeType(0)
                ?: return null
            if (!mime.startsWith("image/")) return null
            val uri = clip.getItemAt(0).uri ?: return null
            val bytes = readContentUriBytes(uri.toString()) ?: return null
            mapOf("mime" to mime, "data" to bytes)
        } catch (_: Exception) {
            null
        }
    }

    // Read a content:// URI through the ContentResolver (keyboard
    // inserts that arrive without bytes, and clipboard images).
    // Returns null when the URI cannot be opened or is over 20 MB.
    private fun readContentUriBytes(uriString: String): ByteArray? {
        return try {
            val uri = Uri.parse(uriString)
            contentResolver.openInputStream(uri)?.use { stream ->
                val bytes = stream.readBytes()
                if (bytes.size > 20 * 1024 * 1024) null else bytes
            }
        } catch (_: Exception) {
            null
        }
    }

    // The phone's selected notification/message tone, once.
    // Used for a message arriving while its chat is open (no
    // notification is shown then, so nothing would sound).
    // Best-effort: never throws.
    private fun playNotificationSound() {
        try {
            notificationRingtone?.stop()
            val uri: Uri? = RingtoneManager.getDefaultUri(
                RingtoneManager.TYPE_NOTIFICATION,
            ) ?: return
            val ringtone = RingtoneManager.getRingtone(
                applicationContext,
                uri,
            ) ?: return
            notificationRingtone = ringtone
            ringtone.play()
        } catch (_: Exception) {
        }
    }

    private fun stopRingtonePlayers() {
        try {
            systemRingtonePlayer?.stop()
        } catch (_: Exception) {
        }
        try {
            systemRingtonePlayer?.release()
        } catch (_: Exception) {
        }
        systemRingtonePlayer = null
        try {
            ringbackPlayer?.stop()
        } catch (_: Exception) {
        }
        try {
            ringbackPlayer?.release()
        } catch (_: Exception) {
        }
        ringbackPlayer = null
        try {
            notificationRingtone?.stop()
        } catch (_: Exception) {
        }
        notificationRingtone = null
    }
}
