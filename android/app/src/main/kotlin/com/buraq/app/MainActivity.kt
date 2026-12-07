// Location: android/app/src/main/kotlin/com/buraq/app/MainActivity.kt
package com.buraq.app

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.PictureInPictureParams
import android.bluetooth.BluetoothHeadset
import android.content.BroadcastReceiver
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.res.AssetFileDescriptor
import android.content.res.Configuration
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.Ringtone
import android.media.RingtoneManager
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.util.Rational
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.EventChannel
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

    // v2.6.4 — headset / low-RAM channel ("burak/audio"): Dart
    // asks the OS (AudioManager.getDevices) whether a wired or
    // Bluetooth headset is REALLY connected, instead of trusting
    // flutter_webrtc's enumerateDevices list (which often only
    // lists the active output — a plugged headset the speaker
    // stole the route from never appears there, so the call kept
    // blasting on the loudspeaker). A BroadcastReceiver pushes
    // "headsetChanged" to Dart on every plug/unplug.
    private var audioChannel: MethodChannel? = null
    private var headsetReceiver: BroadcastReceiver? = null

    // v2.6.6 — one-shot CAMERA permission request for camera
    // share ("burak/share" requestCameraPermission): holds the
    // MethodChannel result until onRequestPermissionsResult
    // answers it. Only consumed for our own request code —
    // every other result goes to super (and so to
    // flutter_webrtc's own permission flow) untouched.
    private var pendingCameraPermissionResult: MethodChannel.Result? = null
    private val cameraPermissionRequestCode = 9001

    // v2.6.8 — BLUETOOTH_CONNECT request (API 31+): the runtime
    // permission the headset receiver and AudioManager.getDevices
    // need before a Bluetooth headset is visible at all (see
    // requestBluetoothConnect below). Asked at most once per run
    // so a denial is never nagged; the request code is consumed
    // in onRequestPermissionsResult and needs no pending result
    // (a grant takes effect for future getDevices calls and for
    // the receiver on its own).
    private val bluetoothPermissionRequestCode = 9002
    private var bluetoothPermissionAsked = false

    // Relay share (channels "tabut/relay" + "tabut/relay_frames"):
    // the CalNyx-style JPEG/PCM capture that replaces LiveKit
    // share capture. Dart owns the relay WebSocket and the E2E
    // encryption; Kotlin (RelayCaptureService) only captures raw
    // frames and plays raw PCM (RelayAudioPlayer).
    // startScreen runs the MediaProjection consent dialog here:
    // the pending MethodChannel result is held until
    // onActivityResult hands the consent token to the service,
    // and completed only when the service reports capture
    // actually started (or failed / timed out). startCamera
    // completes the same way from the camera-session callback.
    private val relayProjectionRequestCode = 9101
    private var pendingVideoStartResult: MethodChannel.Result? = null

    // @Volatile: read from the service's capture thread in
    // relayFrameListener.onVideoStarted, written on main.
    @Volatile
    private var pendingVideoStartKind: String? = null
    private var pendingScreenQuality: String = "720"
    private var pendingVideoTimeout: Runnable? = null
    private var relayEventSink: EventChannel.EventSink? = null
    private val relayMainHandler = Handler(Looper.getMainLooper())

    // Service -> Dart frame bridge. Capture callbacks arrive on
    // the service's capture/mic threads; every EventChannel
    // success is posted to the main thread (the sink requires
    // it). Maps match the Dart contract exactly:
    // video {kind,data,width,height}, audio {kind,data},
    // micLevel {kind,level}, error {kind,message}.
    private val relayFrameListener = object : RelayFrameListener {
        override fun onVideo(jpeg: ByteArray, width: Int, height: Int) {
            relayMainHandler.post {
                try {
                    relayEventSink?.success(
                        hashMapOf<String, Any>(
                            "kind" to "video",
                            "data" to jpeg,
                            "width" to width,
                            "height" to height,
                        ),
                    )
                } catch (_: Exception) {
                }
            }
        }

        override fun onAudio(pcm: ByteArray) {
            relayMainHandler.post {
                try {
                    relayEventSink?.success(
                        hashMapOf<String, Any>(
                            "kind" to "audio",
                            "data" to pcm,
                        ),
                    )
                } catch (_: Exception) {
                }
            }
        }

        override fun onMicLevel(level: Double) {
            relayMainHandler.post {
                try {
                    relayEventSink?.success(
                        hashMapOf<String, Any>(
                            "kind" to "micLevel",
                            "level" to level,
                        ),
                    )
                } catch (_: Exception) {
                }
            }
        }

        override fun onError(message: String) {
            relayMainHandler.post {
                try {
                    relayEventSink?.success(
                        hashMapOf<String, Any>(
                            "kind" to "error",
                            "message" to message,
                        ),
                    )
                } catch (_: Exception) {
                }
            }
        }

        override fun onVideoStarted(kind: String) {
            if (pendingVideoStartKind == kind) {
                completePendingVideoStart(true)
            }
        }

        override fun onVideoStartFailed(kind: String, message: String) {
            onError(message)
            if (pendingVideoStartKind == kind) {
                completePendingVideoStart(false)
            }
        }
    }

    // v2.6.4: true when a ring/ringback forced MODE_IN_COMMUNI-
    // CATION for a headset (see playSystemRingtone). Restored
    // to MODE_NORMAL in stopRingtonePlayers — but only when no
    // call is live (callLive), because a live call's WebRTC
    // AudioSwitch owns the mode then and its dispose restores it.
    private var ringForcedCommunicationMode = false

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

    // v2.6.6 — CAMERA permission before a camera share (see
    // "burak/share" requestCameraPermission above). RECORD_AUDIO
    // is NOT asked here: the mic is off by default at share
    // start, and its prompt lands on the first Mic-on toggle
    // instead. A request already in flight answers false for
    // the second caller rather than stacking a second dialog —
    // the first answer settles the share.
    private fun requestCameraPermission(result: MethodChannel.Result) {
        try {
            if (ContextCompat.checkSelfPermission(
                    this,
                    Manifest.permission.CAMERA,
                ) == PackageManager.PERMISSION_GRANTED
            ) {
                result.success(true)
                return
            }
            if (pendingCameraPermissionResult != null) {
                result.success(false)
                return
            }
            pendingCameraPermissionResult = result
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.CAMERA),
                cameraPermissionRequestCode,
            )
        } catch (_: Exception) {
            pendingCameraPermissionResult = null
            try {
                result.success(false)
            } catch (_: Exception) {
            }
        }
    }

    // v2.6.8 — ask for BLUETOOTH_CONNECT at call start
    // (channel "burak/audio", called from Dart's
    // _setupPeerConnection). Below API 31 the permission does not
    // exist (legacy BLUETOOTH is install-time), and once granted
    // — or once asked this run — this is a no-op. Without the
    // grant, AudioManager.getDevices() omits Bluetooth devices
    // and the BluetoothHeadset broadcast never arrives, so the
    // headset-wins routing could never see a Bluetooth headset
    // on API 31+ (the manifest declaration alone only makes a
    // grant possible). Fire-and-forget: the result answers
    // nothing to Dart — a grant takes effect for the next
    // getDevices poll and for the receiver by itself.
    private fun requestBluetoothConnect(result: MethodChannel.Result) {
        try {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
                ContextCompat.checkSelfPermission(
                    this,
                    Manifest.permission.BLUETOOTH_CONNECT,
                ) == PackageManager.PERMISSION_GRANTED ||
                bluetoothPermissionAsked
            ) {
                result.success(true)
                return
            }
            bluetoothPermissionAsked = true
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.BLUETOOTH_CONNECT),
                bluetoothPermissionRequestCode,
            )
            result.success(true)
        } catch (_: Exception) {
            try {
                result.success(false)
            } catch (_: Exception) {
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        // super FIRST: FlutterActivity forwards results to the
        // engine's plugins — flutter_webrtc's own camera/mic
        // prompts depend on it, so our override must never
        // swallow them.
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        // v2.6.8: our own BLUETOOTH_CONNECT request has no pending
        // result to settle — consume it here so it never falls
        // through to the camera branch below.
        if (requestCode == bluetoothPermissionRequestCode) return
        if (requestCode != cameraPermissionRequestCode) return
        val pending = pendingCameraPermissionResult
        pendingCameraPermissionResult = null
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        try {
            pending?.success(granted)
        } catch (_: Exception) {
        }
    }

    // Relay share: settle a pending startScreen/startCamera
    // result exactly once, on the main thread. The 15 s timeout
    // is armed only after consent / service start (never while
    // the consent dialog is up — the user may take their time
    // reading it), so a service that dies silently can never
    // leave Dart hanging forever.
    private fun completePendingVideoStart(success: Boolean) {
        relayMainHandler.post {
            pendingVideoTimeout?.let { relayMainHandler.removeCallbacks(it) }
            pendingVideoTimeout = null
            val pending = pendingVideoStartResult
            pendingVideoStartResult = null
            pendingVideoStartKind = null
            try {
                pending?.success(success)
            } catch (_: Exception) {
            }
        }
    }

    private fun armPendingVideoTimeout() {
        pendingVideoTimeout?.let { relayMainHandler.removeCallbacks(it) }
        val runnable = Runnable { completePendingVideoStart(false) }
        pendingVideoTimeout = runnable
        relayMainHandler.postDelayed(runnable, 15000)
    }

    // Relay share: MediaProjection consent result. super FIRST
    // so Flutter plugins keep receiving their activity results
    // (image_picker and friends depend on it) — only our own
    // request code is handled here. On consent, the token goes
    // to RelayCaptureService (which goes foreground before
    // getMediaProjection) and the pending Dart result completes
    // from the service's started/failed callback; on denial it
    // completes false at once.
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != relayProjectionRequestCode) return
        if (resultCode == Activity.RESULT_OK && data != null) {
            armPendingVideoTimeout()
            val started = RelayCaptureService.startScreen(
                this,
                resultCode,
                data,
                pendingScreenQuality,
            )
            if (!started) completePendingVideoStart(false)
        } else {
            completePendingVideoStart(false)
        }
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
        // FileProvider (see AndroidManifest + res/xml/filepaths_app.xml).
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
                    // v2.6.4: has the share service actually
                    // reached the foreground (startForeground
                    // done)? startForegroundService() only
                    // QUEUES the start — Dart used to call
                    // getDisplayMedia at once, and on Android
                    // 14+ the capture then failed with "Media
                    // projections require a foreground service
                    // of type MEDIA_PROJECTION" because the
                    // service was not foreground yet (or the
                    // start had failed and nobody noticed).
                    // Dart polls this before capturing and
                    // retries the service when it stays false.
                    "isShareServiceForeground" -> {
                        result.success(MediaProjectionService.isForeground)
                    }
                    // v2.6.6: Android SDK level for Dart.
                    // v2.6.7 (v2.6.8 audit: still the rule): the
                    // foreground service is started BEFORE the
                    // capture on ALL SDKs — the old 2.6.6 split
                    // (before on 14+, after the track below 14)
                    // is gone; Dart starts the service first and
                    // polls isShareServiceForeground (see
                    // ShareService).
                    "getSdkInt" -> {
                        result.success(Build.VERSION.SDK_INT)
                    }
                    // v2.6.6: CAMERA permission before a camera
                    // share, so the system dialog appears
                    // BEFORE any LiveKit room, renderer or
                    // service work (the Go-phone crash happened
                    // during that heavy start, before any OS
                    // dialog ever showed). Already granted =
                    // answered at once, no dialog. Otherwise
                    // the result is answered in
                    // onRequestPermissionsResult.
                    "requestCameraPermission" -> {
                        requestCameraPermission(result)
                    }
                    else -> result.notImplemented()
                }
            }
        // Relay share capture (channels "tabut/relay" +
        // "tabut/relay_frames"). Dart owns the relay WebSocket
        // and E2E encryption; this side only captures raw
        // JPEG/PCM frames (RelayCaptureService) and plays raw
        // PCM (RelayAudioPlayer). startScreen shows the system
        // MediaProjection consent dialog and completes true
        // only when capture actually starts (see
        // onActivityResult + relayFrameListener); denial,
        // failure and timeout all complete false. Every other
        // method answers true/false and never throws to Dart.
        RelayCaptureService.listener = relayFrameListener
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "tabut/relay")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startScreen" -> {
                        val quality = call.argument<String>("quality") ?: "720"
                        when {
                            RelayCaptureService.isScreenRunning -> result.success(true)
                            pendingVideoStartResult != null -> result.success(false)
                            else -> {
                                pendingVideoStartResult = result
                                pendingVideoStartKind = "screen"
                                pendingScreenQuality = quality
                                try {
                                    val projectionManager = getSystemService(
                                        Context.MEDIA_PROJECTION_SERVICE,
                                    ) as MediaProjectionManager
                                    startActivityForResult(
                                        projectionManager.createScreenCaptureIntent(),
                                        relayProjectionRequestCode,
                                    )
                                } catch (_: Exception) {
                                    completePendingVideoStart(false)
                                }
                            }
                        }
                    }
                    "stopScreen" -> {
                        result.success(RelayCaptureService.stopScreen())
                    }
                    "startCamera" -> {
                        val facing = call.argument<String>("facing") ?: "front"
                        val quality = call.argument<String>("quality") ?: "480"
                        when {
                            RelayCaptureService.isCameraRunning -> result.success(true)
                            pendingVideoStartResult != null -> result.success(false)
                            else -> {
                                pendingVideoStartResult = result
                                pendingVideoStartKind = "camera"
                                armPendingVideoTimeout()
                                val started = RelayCaptureService.startCamera(
                                    this,
                                    facing,
                                    quality,
                                )
                                if (!started) completePendingVideoStart(false)
                            }
                        }
                    }
                    "stopCamera" -> {
                        result.success(RelayCaptureService.stopCamera())
                    }
                    "switchCamera" -> {
                        result.success(RelayCaptureService.switchCamera())
                    }
                    "setMicEnabled" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        result.success(
                            RelayCaptureService.setMicEnabled(this, enabled),
                        )
                    }
                    "playAudio" -> {
                        val data = call.argument<ByteArray>("data")
                        result.success(
                            if (data == null) false else RelayAudioPlayer.play(data),
                        )
                    }
                    "stopAudio" -> {
                        result.success(RelayAudioPlayer.stop())
                    }
                    "stopAll" -> {
                        RelayAudioPlayer.stop()
                        result.success(RelayCaptureService.stopAll())
                    }
                    else -> result.notImplemented()
                }
            }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "tabut/relay_frames")
            .setStreamHandler(
                object : EventChannel.StreamHandler {
                    override fun onListen(
                        arguments: Any?,
                        events: EventChannel.EventSink?,
                    ) {
                        relayEventSink = events
                    }

                    override fun onCancel(arguments: Any?) {
                        relayEventSink = null
                    }
                },
            )
        // Headset + low-RAM (channel "burak/audio", v2.6.4).
        // isHeadsetConnected: OS-level truth from
        // AudioManager.getDevices(GET_DEVICES_OUTPUTS) — wired
        // headset / wired headphones / USB headset / BT SCO /
        // BT A2DP. flutter_webrtc's enumerateDevices only lists
        // what its AudioSwitch sees (often just the active
        // output), so it missed a plugged headset whenever the
        // speaker had already stolen the route — and it is also
        // empty before the first getUserMedia, i.e. exactly
        // while the phone rings. Answers {"wired": bool,
        // "bluetooth": bool}; never throws (false on error).
        // isLowRamDevice: ActivityManager.isLowRamDevice — the
        // share service caps capture on Go / low-RAM phones.
        // The receiver pushes "headsetChanged" to Dart on every
        // plug/unplug (wired + Bluetooth + becoming-noisy), so
        // Dart does not have to poll; it is registered on the
        // application context so it survives the activity being
        // torn down for PiP.
        // v2.6.5 — NATIVE ROUTE ENFORCEMENT (channel "burak/audio"):
        // applyCallRoute({'headset', 'bluetooth', 'isVideo',
        // 'speaker'}): applies the call route with AudioManager
        // DIRECTLY, synchronously on the main thread (MethodChannel
        // handlers already run there), and answers with the
        // readback map from getAudioState. MODE_IN_COMMUNICATION
        // always; headset = speaker off (+ BT SCO for Bluetooth);
        // speaker == true, or speaker null + video call = speaker
        // on; otherwise speaker off (earpiece). getAudioState
        // answers {'wired', 'bluetooth', 'speakerphoneOn', 'mode',
        // 'route'} so Dart can verify the route actually took.
        // resetAudioAfterCall (v2.7.3): undoes everything the call
        // forced — MODE_NORMAL, stop SCO, clear the communication
        // device, speakerphone off — and answers true. Guarded by
        // callLive: false while a call is live.
        // WHY NATIVE: flutter_webrtc's AudioSwitchManager posts
        // every routing call to a Handler and silently no-ops
        // before its AudioSwitch has enumerated devices — and its
        // preferred list is Bluetooth, WiredHeadset, SPEAKERPHONE,
        // Earpiece, so a lost select falls back to the speaker.
        // The native call cannot be lost or re-ordered.
        audioChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "burak/audio",
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "isHeadsetConnected" -> {
                        result.success(isHeadsetConnected())
                    }
                    "isLowRamDevice" -> {
                        result.success(isLowRamDevice())
                    }
                    "applyCallRoute" -> {
                        result.success(
                            applyCallRoute(
                                headset = call.argument<Boolean>("headset")
                                    ?: false,
                                bluetooth = call.argument<Boolean>("bluetooth")
                                    ?: false,
                                isVideo = call.argument<Boolean>("isVideo")
                                    ?: false,
                                speaker = call.argument<Boolean>("speaker"),
                            ),
                        )
                    }
                    "getAudioState" -> {
                        result.success(audioStateMap())
                    }
                    "resetAudioAfterCall" -> {
                        result.success(resetAudioAfterCall())
                    }
                    "requestBluetoothConnect" -> {
                        requestBluetoothConnect(result)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        if (headsetReceiver == null) {
            headsetReceiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    try {
                        audioChannel?.invokeMethod("headsetChanged", null)
                    } catch (_: Exception) {
                    }
                }
            }
            val headsetFilter = IntentFilter().apply {
                addAction(Intent.ACTION_HEADSET_PLUG)
                addAction(BluetoothHeadset.ACTION_CONNECTION_STATE_CHANGED)
                addAction(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
            }
            try {
                // v2.6.8: explicit RECEIVER_NOT_EXPORTED — Android
                // 13 (API 33) added the flag, and target 34+ throws
                // SecurityException for a dynamic receiver registered
                // without one (non-system broadcasts). All three
                // actions here are system broadcasts, so
                // not-exported still receives them; ContextCompat
                // backports the flag below API 33.
                ContextCompat.registerReceiver(
                    applicationContext,
                    headsetReceiver,
                    headsetFilter,
                    ContextCompat.RECEIVER_NOT_EXPORTED,
                )
            } catch (_: Exception) {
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
        // Document Manager (channel "burak/storage", v2.6.2): the
        // Dart side (document_picker_screen.dart) has called these
        // two methods since v2.5.9, but no native handler ever
        // existed — every call threw MissingPluginException, Dart
        // caught it as "no access", and the Documents screen sat
        // on its empty state forever ("Allow file access" opened
        // nothing, "Check again" re-checked the same false).
        // hasAllFilesAccess: Android 10 and below need no special
        // access (scoped storage starts at 11), so true there.
        // requestAllFilesAccess: opens the system "All files
        // access" page for Tabut; the Dart lifecycle observer
        // re-checks and scans when the user comes back.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "burak/storage")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasAllFilesAccess" -> {
                        try {
                            val granted = Build.VERSION.SDK_INT < Build.VERSION_CODES.R ||
                                Environment.isExternalStorageManager()
                            result.success(granted)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "requestAllFilesAccess" -> {
                        val intents = listOf(
                            Intent(
                                Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                                Uri.parse("package:$packageName"),
                            ),
                            Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION),
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                data = Uri.parse("package:$packageName")
                            },
                        )
                        var opened = false
                        for (intent in intents) {
                            try {
                                startActivity(intent)
                                opened = true
                                break
                            } catch (e: Exception) {
                                // Try the next fallback.
                            }
                        }
                        result.success(opened)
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

    // v2.6.4 — HEADSET ROUTING FIX. The old code only set
    // audioManager.isSpeakerphoneOn = !headset, but that flag
    // only steers MODE_IN_COMMUNICATION streams — and this
    // player used USAGE_NOTIFICATION_RINGTONE, which Android
    // routes to the loudspeaker regardless of the speakerphone
    // flag. So a plugged-in headphone never heard the ring; the
    // room did. With a headset connected the player now uses
    // USAGE_VOICE_COMMUNICATION with the audio mode forced to
    // MODE_IN_COMMUNICATION and the speakerphone off, so the
    // ring follows the communication route into the headphone
    // — the same route the call itself takes. Without a headset
    // the old behaviour stays: system ringtone, loud, on the
    // speaker. Returns false when there is no ringtone to play
    // (Dart falls back to the bundled asset). The player lives
    // in the app process, not the activity, so it keeps ringing
    // while the app is backgrounded or locked. Silent / DND:
    // the ring stream follows the ringer mode, so a silenced
    // phone stays silent.
    private fun playSystemRingtone(headset: Boolean = false): Boolean {
        stopRingtonePlayers()
        return try {
            val uri: Uri = RingtoneManager.getDefaultUri(
                RingtoneManager.TYPE_RINGTONE,
            ) ?: return false
            val audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
            if (headset) {
                // v2.6.4: force the communication route so the
                // ring goes to the headset, not the speaker.
                // Restored in stopRingtonePlayers (only when no
                // call is live — a live call's WebRTC owns it).
                audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
                audioManager.isSpeakerphoneOn = false
                ringForcedCommunicationMode = true
            } else {
                audioManager.isSpeakerphoneOn = true
            }
            val player = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(
                            if (headset) {
                                AudioAttributes.USAGE_VOICE_COMMUNICATION
                            } else {
                                AudioAttributes.USAGE_NOTIFICATION_RINGTONE
                            },
                        )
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
    // same headset rule (v2.6.4): headset connected = speaker
    // off, ringback in the headphone. The ringback already used
    // USAGE_VOICE_COMMUNICATION, but the mode was NORMAL while
    // ringing (getUserMedia runs after the ring starts for
    // incoming calls, and the speakerphone flag alone does not
    // steer a NORMAL-mode stream) — so it blasted on the speaker
    // anyway. Forcing MODE_IN_COMMUNICATION here is what makes
    // the speakerphone-off flag actually take effect.
    private fun playAssetRingback(headset: Boolean = false): Boolean {
        stopRingtonePlayers()
        return try {
            val audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
            if (headset) {
                audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
                audioManager.isSpeakerphoneOn = false
                ringForcedCommunicationMode = true
            } else {
                audioManager.isSpeakerphoneOn = true
            }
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
        // v2.6.4: undo the MODE_IN_COMMUNICATION forced for a
        // headset ring — but ONLY when no call is live. A live
        // call's WebRTC AudioSwitch owns the mode then (its
        // peerConnection dispose restores MODE_NORMAL, v1.9.5);
        // forcing NORMAL here at answer time would fight it and
        // could drop the call back to the earpiece. When the
        // call never connected (decline / no answer), restoring
        // here is what keeps later media out of call mode.
        if (ringForcedCommunicationMode && !callLive) {
            ringForcedCommunicationMode = false
            try {
                val audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
                audioManager.mode = AudioManager.MODE_NORMAL
            } catch (_: Exception) {
            }
        } else if (!callLive) {
            ringForcedCommunicationMode = false
        }
    }

    // -- Native call-route enforcement (v2.6.5, "burak/audio") ------
    // applyCallRoute is the AUTHORITY for the call route; Dart's
    // flutter_webrtc Helper calls are a best-effort second layer
    // (see the channel comment above). Synchronous: mode +
    // speakerphone flag are set on the calling (main) thread and
    // the readback map is built at once, so Dart knows what the
    // hardware actually did — no Handler queue, no silent no-op.
    // speaker == null means "call-type default": video -> speaker,
    // audio -> earpiece. A headset always wins over speaker.
    private fun applyCallRoute(
        headset: Boolean,
        bluetooth: Boolean,
        isVideo: Boolean,
        speaker: Boolean?,
    ): Map<String, Any> {
        return try {
            val audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
            audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
            if (headset) {
                audioManager.isSpeakerphoneOn = false
                if (bluetooth) {
                    startBluetoothSco(audioManager)
                } else {
                    // Wired took over from a BT device: drop SCO
                    // or the audio can stay on the BT earpiece.
                    try {
                        audioManager.stopBluetoothSco()
                    } catch (_: Exception) {
                    }
                }
            } else {
                try {
                    audioManager.stopBluetoothSco()
                } catch (_: Exception) {
                }
                audioManager.isSpeakerphoneOn =
                    speaker == true || (speaker == null && isVideo)
            }
            audioStateMap()
        } catch (_: Exception) {
            // Never throw to Dart — the plugin layer still tries,
            // and Dart prints the readback either way.
            try {
                audioStateMap()
            } catch (_: Exception) {
                mapOf(
                    "wired" to false,
                    "bluetooth" to false,
                    "speakerphoneOn" to false,
                    "mode" to 0,
                    "route" to "unknown",
                )
            }
        }
    }

    // Read back what the hardware actually did (v2.6.5): which
    // headsets are connected, whether the speakerphone flag is
    // on, the audio mode, and the active communication route.
    // route comes from AudioManager.communicationDevice on API
    // 31+ and falls back to the speakerphone flag + connected
    // headsets below that. Never throws.
    private fun audioStateMap(): Map<String, Any> {
        val audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
        val headsets = isHeadsetConnected()
        var route = "unknown"
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                when (audioManager.communicationDevice?.type) {
                    AudioDeviceInfo.TYPE_WIRED_HEADSET,
                    AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                    AudioDeviceInfo.TYPE_USB_HEADSET -> route = "wired"
                    AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                    AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> route = "bluetooth"
                    AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> route = "speaker"
                    AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> route = "earpiece"
                }
            }
        } catch (_: Exception) {
        }
        if (route == "unknown") {
            route = when {
                audioManager.isSpeakerphoneOn -> "speaker"
                headsets["wired"] == true -> "wired"
                headsets["bluetooth"] == true -> "bluetooth"
                else -> "earpiece"
            }
        }
        return mapOf(
            "wired" to (headsets["wired"] == true),
            "bluetooth" to (headsets["bluetooth"] == true),
            "speakerphoneOn" to audioManager.isSpeakerphoneOn,
            "mode" to audioManager.mode,
            "route" to route,
        )
    }

    // Start Bluetooth SCO for a call (v2.6.5). API 31+:
    // setCommunicationDevice on the SCO device is the supported
    // path; below that (and as the fallback) startBluetoothSco +
    // setBluetoothScoOn. Needs MODIFY_AUDIO_SETTINGS (declared
    // in the manifest); every call is guarded, so a
    // SecurityException on some build leaves the plugin's BT
    // path to try instead of breaking the call. SCO connects
    // asynchronously — Dart's route re-asserts give it time.
    private fun startBluetoothSco(audioManager: AudioManager) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val sco = audioManager.getDevices(
                    AudioManager.GET_DEVICES_OUTPUTS,
                ).firstOrNull {
                    it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
                }
                if (sco != null && audioManager.setCommunicationDevice(sco)) {
                    return
                }
            }
        } catch (_: Exception) {
        }
        try {
            @Suppress("DEPRECATION")
            audioManager.isBluetoothScoOn = true
            audioManager.startBluetoothSco()
        } catch (_: Exception) {
        }
    }

    // Post-call audio reset (v2.7.3, "burak/audio"): undo
    // EVERYTHING the call paths forced, in one place — called
    // from Dart's _cleanup (every answered-call end path) and
    // _resetState (decline / timeout), plus once at app start
    // when no call is live (a call killed mid-call leaves the
    // phone stuck with nothing to clean up).
    // WHY THIS EXISTS: the v1.9.5 restore (flutter_webrtc
    // peer-connection dispose -> AudioSwitch deactivate) cannot
    // undo the native side. The deactivate restores the mode
    // saved at activation — for incoming calls the ring had
    // already forced MODE_IN_COMMUNICATION, so the "restore"
    // can restore call mode — and it is posted to a Handler,
    // so it can land after the dispose returns. Worse, the SCO
    // communication device was set by OUR applyCallRoute
    // (setCommunicationDevice on API 31+), so the plugin never
    // selected it and never clears it. A stuck SCO device
    // suspends A2DP: BT media goes silent while BT calls still
    // work — the exact reported symptom. So the reset stops
    // SCO, clears the communication device, turns the
    // speakerphone off and returns the mode to NORMAL itself.
    // Guarded by callLive: a live call's WebRTC owns the mode
    // then, and this must never fight it.
    private fun resetAudioAfterCall(): Boolean {
        if (callLive) return false
        return try {
            val audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
            try {
                audioManager.stopBluetoothSco()
            } catch (_: Exception) {
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                try {
                    audioManager.clearCommunicationDevice()
                } catch (_: Exception) {
                }
            }
            try {
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = false
            } catch (_: Exception) {
            }
            try {
                audioManager.isSpeakerphoneOn = false
            } catch (_: Exception) {
            }
            try {
                audioManager.mode = AudioManager.MODE_NORMAL
            } catch (_: Exception) {
            }
            // Best-effort focus abandon: the app itself holds no
            // focus-request object (the plugin's AudioSwitch owns
            // the call focus and abandons it on deactivate); a
            // null listener is a no-op at worst, never a crash.
            try {
                @Suppress("DEPRECATION")
                audioManager.abandonAudioFocus(null)
            } catch (_: Exception) {
            }
            ringForcedCommunicationMode = false
            true
        } catch (_: Exception) {
            false
        }
    }

    // -- Headset + low-RAM detection (v2.6.4, "burak/audio") --------
    // OS-level headset truth (see the channel comment above):
    // AudioManager.getDevices lists every CONNECTED output
    // device, whether or not it is the active route — so a wired
    // headset is seen even while the speaker is forced on, and
    // an unplug is seen at once (no sticky flag anywhere).
    // The deprecated isWiredHeadsetOn / isBluetoothScoOn are
    // only the fallback for a getDevices failure.
    private fun isHeadsetConnected(): Map<String, Boolean> {
        var wired = false
        var bluetooth = false
        try {
            val audioManager = getSystemService(AUDIO_SERVICE) as AudioManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                for (device in audioManager.getDevices(
                    AudioManager.GET_DEVICES_OUTPUTS,
                )) {
                    when (device.type) {
                        AudioDeviceInfo.TYPE_WIRED_HEADSET,
                        AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                        AudioDeviceInfo.TYPE_USB_HEADSET -> wired = true
                        AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> bluetooth = true
                    }
                }
            }
            if (!wired && !bluetooth) {
                @Suppress("DEPRECATION")
                wired = audioManager.isWiredHeadsetOn
                @Suppress("DEPRECATION")
                bluetooth = audioManager.isBluetoothScoOn
            }
        } catch (_: Exception) {
        }
        return mapOf("wired" to wired, "bluetooth" to bluetooth)
    }

    // Low-RAM / Android Go detection for the share service
    // (v2.6.4): ActivityManager.isLowRamDevice is true on Go
    // Edition phones (and any other low-memory device) — the
    // share then caps capture instead of crashing the app.
    private fun isLowRamDevice(): Boolean {
        return try {
            val activityManager =
                getSystemService(ACTIVITY_SERVICE) as ActivityManager
            activityManager.isLowRamDevice
        } catch (_: Exception) {
            false
        }
    }
}
