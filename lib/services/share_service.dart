import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/api_config.dart';
import 'auth_service.dart';
import 'chat_service.dart';
import 'turn_credentials.dart';
import 'voice_service.dart';

/// v1.7.9: TWO kinds only — screen and camera. The separate
/// microphone kind (v1.7.6) is REMOVED by the user's call:
/// microphone is now an OPTION inside camera share (camera on/off
/// + mic on/off toggles), not a third menu item. A camera share
/// carries BOTH tracks (video + mic audio) in one share.
/// 'microphone' still parses to camera, so a link/invite sent by
/// an older build (1.7.6–1.7.8) opens as a camera share with
/// audio instead of crashing.
enum ShareKind { screen, camera }

/// Parses a kind name from the server / a signal frame. Unknown
/// names fall back to screen (an old server never sends anything
/// else, so a new kind from a new server still opens as video
/// rather than crashing). Used for BOTH the invite and the join
/// answer.
ShareKind shareKindFromName(String? name) => switch (name) {
  'camera' => ShareKind.camera,
  // v1.7.9: old microphone sessions are camera shares now.
  'microphone' => ShareKind.camera,
  _ => ShareKind.screen,
};

extension ShareKindLabel on ShareKind {
  /// Noun for sentences: "your screen share", "their camera"…
  String get noun => switch (this) {
    ShareKind.screen => 'screen',
    ShareKind.camera => 'camera',
  };
}

enum ShareState { idle, starting, live, ended, error }

/// A short-lived share session created on the server. The password is
/// shown to the host ONCE (inside the share link) and is never stored
/// on the phone. The link dies the moment sharing stops.
class ShareSession {
  ShareSession({
    required this.roomId,
    required this.password,
    required this.expiresAt,
  });
  final String roomId;
  final String password;
  final int expiresAt;

  String get link => ShareService.shareLink(roomId, password);
}

/// An invite that arrived over the live socket while this phone was
/// in a chat with the host. The password is NOT in the invite — the
/// viewer gets it from the link the host sends in chat.
class ShareInvite {
  ShareInvite({
    required this.roomId,
    required this.kind,
    required this.hostUsername,
  });
  final String roomId;
  final ShareKind kind;
  final String hostUsername;
}

class ShareException implements Exception {
  ShareException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Screen Share + Camera Share from inside an inbox, WITHOUT a
/// call.
///
/// v2.0.7 — the engine is LiveKit Cloud (an SFU) now, NOT
/// peer-to-peer WebRTC. The P2P stack was the flaky part: ICE
/// kept failing mobile-data ↔ Wi-Fi (CGNAT needs a working TURN
/// relay), shares stalled, and the phone carried the whole
/// encode/decode + ICE burden. With LiveKit both phones connect
/// to the SFU and LiveKit forwards the media — no direct P2P path
/// is needed, and a network handover is LiveKit's reconnect, not
/// a hand-rolled ICE restart.
///
/// Flow:
///  1. Host creates a server session (POST /share/create) — the
///     server mints a room id + password, valid until the host
///     stops, WHO may join (the chat peer). The host also sends a
///     `share-invite` signal so the peer's app can show a banner.
///  2. Host AND viewer each ask the server for a LiveKit token
///     (POST /livekit/share-token, password in the body). The
///     server checks the password hash + the invited peer, then
///     mints a short-lived LiveKit access token. The app never
///     holds the LiveKit API secret — it lives only in the
///     server's env.
///  3. Both join the same LiveKit room (`share_<roomId>`) with
///     E2EE ON: the shared key is the share password itself
///     (E2EEOptions.sharedKey), so even LiveKit Cloud cannot
///     decrypt the media. The host publishes screen/camera (+
///     mic when toggled on); the viewer subscribes. Two-way:
///     the viewer can publish their own camera/mic back, and
///     the host sees it in a PiP.
///  4. Stop (either side) disconnects from the room and the host
///     revokes the session server-side (POST /share/revoke) —
///     the link dies at once, even if someone saved it. The
///     server also pushes `share-bye` on revoke, so a viewer
///     whose LiveKit disconnect event was missed still ends.
///
/// Calls stay peer-to-peer (CallService) — only the share moved.
/// The browser viewer page moved too (LiveKit JS client, same
/// room, same E2EE key from the link password).
///
/// One share at a time. Singleton, like CallService.
///
/// v1.9.1 — MIC BUG root cause (found by reading, not guessing):
/// the host WAS sending audio, but BOTH viewers started with
/// audio disabled. Fixed then; with LiveKit the shape is the
/// same — the viewer joins hearing (micMuted=false on join)
/// and the host mic is an opt-in toggle (OFF by default).
/// v1.9.1 — TWO-WAY viewer: the watcher can publish their own
/// camera/mic back (Camera/Mic pills on the Join tab, off by
/// default; lazy capture — a watch-only viewer is never asked
/// for camera/mic permission). The host sees the viewer's video
/// in a PiP and hears their mic.
class ShareService {
  ShareService._();
  static final ShareService instance = ShareService._();

  /// Link format (v1.4.13): a plain https link to the server's
  /// browser viewer page — paste it into ANY browser (Chrome on a
  /// phone or desktop) and it plays the live share, no Buraq app
  /// needed. The old `buraq://share/…` link only worked inside the
  /// app. The 8-char password in the URL is the only credential —
  /// and it is also the E2EE shared key (v2.0.7), so the browser
  /// viewer decrypts with the same password.
  static String shareLink(String roomId, String password) =>
      '${ApiConfig.baseUrl}/share/$roomId?p=$password';

  /// Parses a pasted link. Returns (roomId, password), or null when
  /// the text is not a share link. Accepts BOTH formats: the new
  /// https browser link and the old `buraq://share/…` link (old
  /// links already sent in chats must keep working). The link may
  /// be embedded in a longer message — firstMatch, not anchored.
  static (String, String)? parseShareLink(String text) {
    final web = RegExp(
      r'/share/([A-Za-z0-9\-_]+)[^ \n]*?[?&]p(?:wd)?=([A-Za-z0-9]+)',
    ).firstMatch(text);
    if (web != null) return (web.group(1)!, web.group(2)!);
    final m = RegExp(
      r'buraq://share/([A-Za-z0-9\-_]+)\?pwd=([A-Za-z0-9]+)',
    ).firstMatch(text.trim());
    if (m == null) return null;
    return (m.group(1)!, m.group(2)!);
  }

  final ValueNotifier<ShareState> state = ValueNotifier(ShareState.idle);
  final ValueNotifier<Duration> elapsed = ValueNotifier(Duration.zero);

  /// v1.7.6 — host microphone level, 0.0 (silent) … 1.0 (loud),
  /// ~10x/second while a camera share is live. Driven by the
  /// REAL mic amplitude (see [_startMicLevel]). The host screen
  /// draws its level bars from this; nothing else reads it.
  final ValueNotifier<double> micLevel = ValueNotifier(0);

  /// v1.7.8 — microphone MUTE (host + viewer) for camera shares
  /// (v1.7.9: mic lives inside camera share now). The host mutes
  /// what they SEND (their local mic track disabled — the viewer
  /// hears silence, the level meter falls to zero); the viewer
  /// mutes what they HEAR (their remote audio track disabled —
  /// the host keeps sharing, only this phone goes quiet). One
  /// notifier drives both screens' Mute/Unmute button. Toggled
  /// by [toggleMicMute]; cleared in [_cleanup] / [reset].
  final ValueNotifier<bool> micMuted = ValueNotifier(false);

  /// v1.7.9 — CAMERA on/off (host, camera shares only). True =
  /// the camera is sending; false = the host turned the camera
  /// off (video track disabled, audio keeps flowing — the share
  /// becomes audio-only until they turn it back on). Toggled by
  /// [toggleCamera]; cleared in [_cleanup] / [reset]. The
  /// capture watchdog never fires while this is false (see
  /// [_armCaptureWatchdog]).
  final ValueNotifier<bool> cameraEnabled = ValueNotifier(true);

  /// v1.9.1 — the VIEWER's own published camera/mic (two-way):
  /// off by default, like the host mic — the viewer turns them
  /// on when they want to be seen/heard. Toggled by
  /// [toggleJoinCamera] / [toggleJoinMic]; cleared in [_cleanup]
  /// / [reset]. The host learns the state from LiveKit track
  /// events ([viewerVideoOn]/[viewerMicOn]) — no signal needed.
  final ValueNotifier<bool> joinCameraEnabled = ValueNotifier(false);
  final ValueNotifier<bool> joinMicEnabled = ValueNotifier(false);

  /// v1.9.1 — HOST side: what the watching viewer is publishing
  /// right now (from LiveKit TrackSubscribed/TrackMuted events).
  /// The host screen shows the viewer PiP while [viewerVideoOn]
  /// is true and a mic dot while [viewerMicOn] is true. Cleared
  /// when the viewer leaves and in [_cleanup].
  final ValueNotifier<bool> viewerVideoOn = ValueNotifier(false);
  final ValueNotifier<bool> viewerMicOn = ValueNotifier(false);

  /// The remote audio track (viewer side) — kept so
  /// [toggleMicMute] can disable what the viewer hears. LiveKit
  /// plays remote audio automatically, so there is no element to
  /// mute: disabling the track is the mute. Null for the host.
  MediaStreamTrack? _remoteAudioTrack;

  /// v1.7.6 — the viewer currently watching (host side, '' =
  /// nobody). Set when a viewer joins the LiveKit room, cleared
  /// when they leave. The host screen animates a "viewer joined
  /// / left" chip from this.
  final ValueNotifier<String> viewerUsername = ValueNotifier('');

  /// Set when a `share-invite` arrives from a peer. Cleared when the
  /// viewer joins, declines, or the share ends. (Home can watch this
  /// to show an incoming-share banner — not wired yet.)
  final ValueNotifier<ShareInvite?> incomingInvite =
      ValueNotifier<ShareInvite?>(null);

  final RTCVideoRenderer localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer remoteRenderer = RTCVideoRenderer();

  /// v1.9.1 — two-way viewer: the HOST shows the watching
  /// viewer's camera here (small PiP), the VIEWER shows their
  /// own camera here (small self preview). Both initialised in
  /// [_ensureRenderers] like the other two.
  final RTCVideoRenderer viewerRenderer = RTCVideoRenderer();
  final RTCVideoRenderer guestRenderer = RTCVideoRenderer();

  ShareSession? session;
  ShareKind? kind;
  String peerUsername = '';
  String peerDisplayName = '';
  bool get isHost => session != null && _roleIsHost;
  bool _roleIsHost = false;
  String lastError = '';

  /// v2.0.7 — the LiveKit room. One room per share, named
  /// `share_<roomId>` by the server. Null when not in a share.
  lk.Room? _room;
  lk.CancelListenFunc? _roomEventsSub;

  /// The host's username in THIS room (from the token answer).
  /// Viewer side: the participant whose tracks go to the main
  /// remote renderer. Host side: my own username.
  String _hostUsername = '';

  /// The local video track I published (screen or camera, host;
  /// camera, viewer two-way). Kept for the capture watchdog +
  /// [switchCamera]. Null when not publishing video.
  lk.LocalVideoTrack? _localVideoTrack;

  /// The viewer's camera track (two-way) on the host side, and
  /// the host's video track on the viewer side — kept so
  /// TrackUnsubscribed can clear exactly the renderer it filled.
  lk.VideoTrack? _remoteVideoTrack;
  lk.VideoTrack? _viewerVideoTrack;

  /// v2.0.7 — LiveKit handles reconnects itself (ICE restart +
  /// re-join inside the SDK). [reconnecting] only drives the
  /// "Reconnecting…" UI, from RoomReconnecting/Reconnected
  /// events — there is no hand-rolled ICE restart any more.
  final ValueNotifier<bool> reconnecting = ValueNotifier(false);

  StreamSubscription<Map<String, dynamic>>? _signalSub;
  Timer? _elapsedTimer;
  bool _renderersReady = false;

  /// v1.7.9: true when this share carries mic audio — BOTH
  /// kinds now (screen + camera), off by default.
  bool get hasAudio => kind == ShareKind.camera || kind == ShareKind.screen;

  /// v1.7.6 — the mic level meter. A second, passive AudioRecord
  /// (the `record` package's `startStream`: PCM only, NO file, NO
  /// encoder running) whose amplitude is the meter. LiveKit owns
  /// the real capture; this one only listens. It is best-effort:
  /// if it cannot start (mic busy, another recorder holding it)
  /// the share still works and the meter just sits at zero.
  /// Started when the host mic actually turns on, stopped when
  /// it turns off; [_cleanup] still stops it as the safety net.
  AudioRecorder? _levelRecorder;
  StreamSubscription<Amplitude>? _levelSub;

  /// v1.7.6 — [stopShare] dedupe: Stop can be tapped twice, and
  /// a LiveKit disconnect + a share-bye can both fire at once.
  /// Without this the session was revoked twice and [_cleanup]
  /// ran concurrently with itself. A second call now just awaits
  /// the first one.
  Future<void>? _stopInFlight;

  /// v1.4.14 — viewer-side watchdog: joining "succeeds" (server
  /// session + LiveKit connect) but no media track ever arrives
  /// = a black LIVE box. After 25 s, say so plainly instead of
  /// leaving it.
  Timer? _remoteTrackTimer;
  bool _remoteTrackSeen = false;

  /// v1.4.14 — host capture watchdog: the local screen/camera
  /// track going muted means the OS killed the capture (the
  /// user stopped it from the system UI, or the activity died).
  /// Polled every 2 s while live; 2 consecutive muted polls
  /// (~4 s) act — camera re-captures silently, screen ends the
  /// share cleanly (viewers see "Share ended" instead of a
  /// frozen frame). Never fires while stopping, and never while
  /// the host turned the camera OFF on purpose (track disabled
  /// by the toggle, not by the OS).
  Timer? _captureWatchdog;
  int _mutedPolls = 0;
  bool _recapturing = false;

  /// v1.4.14 — a live HOST share, persisted so a relaunch can
  /// tell the user their share died with the app (the capture
  /// itself cannot be re-created without the user — screen share
  /// needs the system prompt again). Cleared on every real stop.
  static const _persistedShareKey = 'active_share_v1';

  /// True once both video renderers are initialised. ShareScreen
  /// only builds an RTCVideoView when this is true — showing one
  /// earlier (uninitialised renderer) crashed/closed the app.
  bool get renderersReady => _renderersReady;

  /// v1.7.6: true once a remote track arrived (video or audio).
  /// ShareScreen's "Connecting…" state reads this instead of
  /// guessing from `remoteRenderer.srcObject`.
  bool get remoteTrackSeen => _remoteTrackSeen;

  String get _myUsername => AuthService.instance.username ?? '';
  String? get _token => AuthService.instance.token;

  /// Native share foreground service (MainActivity, channel
  /// "burak/share"). Started BEFORE the capture for BOTH kinds —
  /// screen share needs the mediaProjection service on Android
  /// 14+ (and on 12/13 the capture dies when the app leaves the
  /// foreground), and camera share needs the camera service or
  /// Android stops the camera when the app is backgrounded.
  ///
  /// v1.4.14: the old code only started it for screen share, and
  /// the service was START_NOT_STICKY with no onTaskRemoved —
  /// swiping the app from Recents killed the process AND the
  /// service, so the share froze on the viewer's side at once.
  /// The service is now START_STICKY with an explicit no-op
  /// onTaskRemoved and a Stop action in its notification, so
  /// Home / Recents swipe keeps the capture + LiveKit sending
  /// alive (the Dart isolate itself survives the swipe because
  /// MainActivity now uses a cached FlutterEngine — see
  /// MainActivity.kt). A true Force Stop still kills the process;
  /// then the server's 10 s dead-host grace ends the viewers
  /// cleanly instead of freezing them.
  ///
  /// Both calls are best-effort and never throw: an old build
  /// without the channel must not block the capture, which
  /// reports its own error. Camera share never started the
  /// service before v1.4.14 — that was the camera-survival bug.
  static const _shareChannel = MethodChannel('burak/share');

  /// Native audio/low-RAM channel (v2.6.4, "burak/audio" — the
  /// same channel CallService uses for headset detection).
  /// ShareService only INVOKES it (never sets a handler), so it
  /// cannot steal CallService's headsetChanged handler.
  static const _audioChannel = MethodChannel('burak/audio');

  /// True on low-RAM / Android Go phones (v2.6.4), from
  /// ActivityManager.isLowRamDevice via [_audioChannel].
  /// Detected fresh at every share start/join (cached in this
  /// field for the share's lifetime) — a Go phone caps capture
  /// instead of crashing (see [_connectWithToken] and
  /// [toggleMicMute]). Normal phones are untouched.
  ///
  /// v2.6.6 — FAIL-SAFE IS CAPPED: the old catch set
  /// `_lowRam = false`, so a phone that could not even answer
  /// the channel (the exact phone this crash is about) got
  /// FULL 720p / 1.2–1.5 Mbps capture. An unanswered channel
  /// now means capped mode — full quality is the risky choice,
  /// never the default.
  bool _lowRam = false;

  Future<void> _detectLowRam() async {
    try {
      final low = await _audioChannel.invokeMethod<bool>('isLowRamDevice');
      _lowRam = low == true;
    } catch (_) {
      _lowRam = true;
    }
    if (_lowRam) {
      print('Tabut share: low-RAM device — capped capture');
    }
  }

  /// Android SDK level (v2.6.6, "burak/share" getSdkInt).
  /// Decides whether the CAMERA foreground service must start
  /// BEFORE the capture (Android 14+) or can start right after
  /// the track is published (below 14 — see [_publishLocal]).
  /// Screen shares always start the service first, on every
  /// SDK (v2.6.7 regression fix). Unknown (channel missing)
  /// fails safe to 34, i.e. the strict pre-capture service,
  /// never the deferred one.
  int _sdkInt = 34;

  Future<void> _detectSdkInt() async {
    try {
      final sdk = await _shareChannel.invokeMethod<int>('getSdkInt');
      if (sdk != null && sdk > 0) _sdkInt = sdk;
    } catch (_) {
      _sdkInt = 34;
    }
  }

  /// Camera shares only (v2.6.7): Android 14+ needs the
  /// foreground service BEFORE the capture (getDisplayMedia
  /// refuses without it). Below 14 the camera capture works
  /// from the foreground app, so the service can start
  /// right after the track is published (v2.6.6 — on the Go
  /// phone the pre-capture service start was pure load
  /// inside the window where the app died; camera share
  /// proves it works deferred on both test phones).
  /// SCREEN shares do NOT use this gate any more: 2.6.6
  /// gated the screen pre-capture start the same way and
  /// it broke screen share on the realme 7 Pro (SDK 31) —
  /// getDisplayMedia failed twice with a MediaProjection-
  /// flavoured error. The screen branch always starts the
  /// service before the capture now (see _publishLocal).
  bool get _needsServiceFirst => _sdkInt >= 34;

  /// The screen-capture grant from [startShare]'s up-front
  /// permission step (v2.6.6). The flutter_webrtc plugin
  /// caches the grant natively (mediaProjectionData), so the
  /// later getDisplayMedia reuses it without a second prompt —
  /// [_publishLocal] skips asking again when this is true.
  /// Reset on every start and in [_cleanup]: a stale grant
  /// must never skip the prompt on a later share.
  bool _captureGranted = false;

  /// CAMERA permission before a camera share (v2.6.6, native
  /// "burak/share" requestCameraPermission). The dialog lands
  /// BEFORE any room, renderer or service work — the Go-phone
  /// crash happened during that heavy start, before any OS
  /// dialog ever appeared. Already granted answers at once.
  /// A channel error proceeds (true): the old flow's
  /// getUserMedia prompt is the fallback, so a missing channel
  /// must never block camera share outright. The 60 s timeout
  /// is only a stuck-dialog guard — a user-paced dialog is
  /// normally answered in seconds, and on timeout the old flow
  /// takes over.
  Future<bool> _requestCameraPermission() async {
    try {
      final ok = await _shareChannel
          .invokeMethod<bool>('requestCameraPermission')
          .timeout(
            const Duration(seconds: 60),
            onTimeout: () => true,
          );
      return ok == true;
    } catch (_) {
      return true;
    }
  }

  /// Start the foreground service for [kind] ("screen"/"camera").
  /// v1.7.9: BOTH kinds also capture the mic, so the native
  /// service starts with the microphone type combined in
  /// (screen = mediaProjection|microphone, camera =
  /// camera|microphone — see MediaProjectionService.kt). Android
  /// 14 needs the matching type, and the manifest must declare
  /// it; without it the mic stops the moment the app
  /// backgrounds.
  /// Returns true when the native side accepted the start
  /// (v2.6.4 — the old code ignored the answer, so a failed
  /// start sailed on into the capture and died there).
  Future<bool> _startShareService() async {
    try {
      final ok = await _shareChannel.invokeMethod<bool>(
        'startShareService',
        {'kind': kind?.name ?? 'screen'},
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Has the share service actually reached the foreground
  /// (v2.6.4)? Null = the native method does not exist on this
  /// build — treat as unknown, not as failure, so an old build
  /// keeps the previous behaviour.
  Future<bool?> _isShareServiceForeground() async {
    try {
      return await _shareChannel.invokeMethod<bool>(
        'isShareServiceForeground',
      );
    } catch (_) {
      return null;
    }
  }

  /// Wait (up to ~3 s) for the foreground service to actually
  /// be foreground (v2.6.4). startForegroundService() only
  /// QUEUES the start — on Android 14+ getDisplayMedia throws
  /// "Media projections require a foreground service of type
  /// MEDIA_PROJECTION" when the service is not foreground yet,
  /// which is the exact error in the user's screenshot. The
  /// old code called the capture at once, so whether it worked
  /// depended on how fast the service happened to start.
  /// Returns false when the service is known-not-foreground
  /// after the wait; true when it is foreground (or when the
  /// native check does not exist on this build).
  Future<bool> _waitForShareServiceForeground() async {
    for (var i = 0; i < 12; i++) {
      final foreground = await _isShareServiceForeground();
      if (foreground == null) return true;
      if (foreground) return true;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return false;
  }

  Future<void> _stopShareService() async {
    try {
      await _shareChannel.invokeMethod<bool>('stopShareService');
    } catch (_) {}
  }

  // Back-compat names for the old screen-only calls (v1.1.7).
  Future<void> _startProjectionService() async {
    await _startShareService();
  }

  Future<void> _stopProjectionService() => _stopShareService();

  void ensureListening() {
    _signalSub ??= ChatService.instance.signals.listen(_onSignal);
  }

  // -- host -----------------------------------------------------------

  /// Start sharing my screen / camera.
  ///
  /// With [peerUsername] given (1-1 chat menu): the peer gets a
  /// share-invite signal and only they can join. With it null
  /// (inbox 3-dot menu): LINK MODE — the server creates an open
  /// session (viewer "*") and ANYONE with the link can join, no
  /// chat needed. The link dies on stop — it has no time expiry.
  /// Returns the session (room + password + link) on success, null
  /// when the server session, the LiveKit connect or the media
  /// capture failed.
  ///
  /// Capture happens BEFORE going live (v1.1.7): the renderers are
  /// initialised and the screen/camera is captured + published
  /// first, and only then is state set to live. Previously state
  /// went live with no capture at all, and the screen showed an
  /// uninitialised renderer — which closed the app.
  ///
  /// v1.7.9: camera shares capture video + mic audio together
  /// (both on by default — the host turns either off with the
  /// Camera / Mic toggles). Screen shares stay video-only.
  /// v2.0.7: the mic is NOT published at start (mic off by
  /// default) — [toggleMicMute] publishes it lazily. No
  /// renegotiation is ever needed for that: LiveKit publishes a
  /// new track without touching the video.
  Future<ShareSession?> startShare({
    String? peerUsername,
    required String peerDisplayName,
    required ShareKind kind,
  }) async {
    if (state.value == ShareState.live || state.value == ShareState.starting) {
      return null;
    }
    ensureListening();
    this.peerUsername = peerUsername ?? '';
    this.peerDisplayName = peerDisplayName;
    this.kind = kind;
    _roleIsHost = true;
    lastError = '';
    _captureGranted = false;
    // v1.7.9: a fresh share starts with camera on + MIC OFF
    // (user's call — mic is an opt-in toggle in both shares).
    cameraEnabled.value = true;
    micMuted.value = true;
    state.value = ShareState.starting;
    try {
      // v2.6.4: detect a low-RAM / Go phone BEFORE the room is
      // built, so the capped capture settings apply (see
      // [_connectWithToken]). Best-effort — a failure just
      // means normal settings.
      await _detectLowRam();
      await _detectSdkInt();
      print(
        'Tabut share: starting kind=$kind lowRam=$_lowRam sdk=$_sdkInt',
      );
      // v2.6.6 — PERMISSION FIRST. The Go-phone video proves
      // the old order died BEFORE any OS dialog: "Starting…"
      // for ~2 s, no capture/camera prompt ever appeared, then
      // the app vanished to the launcher. The old order did
      // the heavy native work first (session + LiveKit room
      // connect + 4 renderers + foreground service) and only
      // asked the permission at the end — so a native death
      // anywhere in that pile looked exactly like this. The
      // cheapest step now runs first, while the phone is still
      // idle: a denial is a clean error here, with no session
      // created and no room joined. (Screen: the plugin caches
      // the grant natively, so the later getDisplayMedia
      // reuses it without a second prompt. Camera: the native
      // request, because getUserMedia — the old prompt point —
      // is itself one of the heavy steps.)
      if (kind == ShareKind.screen) {
        print('Tabut share: requesting capture permission first');
        bool granted = false;
        try {
          granted = await Helper.requestCapturePermission();
        } catch (_) {}
        print('Tabut share: capture permission granted=$granted');
        if (!granted) {
          throw ShareException(
            'Screen capture was not allowed. Try Camera Share instead.',
          );
        }
        _captureGranted = true;
      } else {
        final granted = await _requestCameraPermission();
        print('Tabut share: camera permission granted=$granted');
        if (!granted) {
          throw ShareException(
            'Camera permission was not allowed. Allow it in the '
            'app settings and try again.',
          );
        }
      }
      final created = await _createSession(peerUsername ?? '', kind);
      session = created;
      // v2.5.4 — DIAGNOSTICS (print, release-visible): the share
      // failed on the phone with no log line saying which hop —
      // the viewer just waited. Each hop now prints once, so one
      // logcat names the failing step.
      print('Tabut share: session created room=${created.roomId} kind=$kind');
      // Join the LiveKit room FIRST (token + E2EE from the share
      // password), then publish — a viewer joining a second
      // later already finds the host's tracks waiting.
      await _connectRoom(roomId: created.roomId, password: created.password);
      _hostUsername = _myUsername;
      // Capture now — throws ShareException on denial, before any
      // video view is shown.
      await _publishLocal();
      // v1.9.5 — the passive level meter does NOT start here any
      // more: it is a second, live AudioRecord of its own, so
      // starting it on every share lit the mic privacy indicator
      // for the whole share even with the mic OFF (its bars sit
      // at zero while the mic is off anyway). It now starts in
      // [toggleMicMute] when the host mic actually turns on, and
      // stops when it turns off; [_cleanup] still stops it as
      // the safety net.
      if (peerUsername != null && peerUsername.isNotEmpty) {
        // Tell the peer a share is waiting (no password in the signal).
        ChatService.instance.sendSignal(
          toUsername: peerUsername,
          payload: {
            'kind': 'share-invite',
            'room_id': created.roomId,
            'share_kind': kind.name,
            'from': _myUsername,
          },
        );
      }
      state.value = ShareState.live;
      _startElapsedTimer();
      _armCaptureWatchdog();
      unawaited(_persistShareSession());
      return created;
    } catch (e) {
      lastError = e is ShareException ? e.message : e.toString();
      // The server session was already created — revoke it so the
      // link never goes live without a capture behind it.
      if (session != null) {
        await _revokeSession();
        session = null;
      }
      state.value = ShareState.error;
      await _cleanup();
      return null;
    }
  }

  /// Join the LiveKit room for a share session: ask the server
  /// for a token (it checks the share password + who may join),
  /// then connect with E2EE on — the shared key IS the share
  /// password, so both sides derive the same key and LiveKit
  /// itself cannot decrypt the media. Throws ShareException
  /// when the server refuses (wrong password / link dead /
  /// LiveKit not configured) or the connect fails.
  Future<void> _connectRoom({
    required String roomId,
    required String password,
  }) async {
    final data = await _postJson('/livekit/share-token', {
      'room_id': roomId,
      'password': password,
    });
    final url = data['url'] as String? ?? '';
    final token = data['token'] as String? ?? '';
    final host = data['host_username'] as String? ?? '';
    if (url.isEmpty || token.isEmpty) {
      throw ShareException('Share server did not answer. Try again.');
    }
    print('Tabut share: token ok room=${data['room']} url=$url');
    _hostUsername = host;
    await _connectWithToken(url: url, token: token, password: password);
  }

  /// Publish the local screen / camera to the LiveKit room (host
  /// only). Called by [startShare] BEFORE going live, so the
  /// preview renderer is never shown uninitialised. Safe to call
  /// twice — the second call reuses the published track.
  ///
  /// v1.7.9 — BOTH kinds carry a mic track, OFF by default. With
  /// LiveKit the mic is published lazily by [toggleMicMute], so
  /// this only publishes video here.
  /// * Screen: the system capture prompt first
  ///   (Helper.requestCapturePermission — required before the
  ///   SDK starts its MediaProjection foreground service), then
  ///   setScreenShareEnabled. A denial throws ShareException.
  /// * Camera: setCameraEnabled (720p @ 24 fps, RoomOptions
  ///   default). A denial throws ShareException.
  /// The foreground service starts BEFORE the capture in both
  /// cases (see [_startShareService]).
  Future<void> _publishLocal() async {
    // v2.6.6 — RENDERERS AFTER THE CAPTURE, not before.
    // _ensureRenderers() used to run first here: 4 EGL /
    // texture inits back-to-back, before any permission dialog
    // had even appeared — inside the exact window where the
    // Go phone died (video: "Starting…" ~2 s, no dialog, app
    // gone). The host preview only needs localRenderer, and
    // ShareScreen gates it on renderersReady anyway (state
    // goes live only after publish), so the renderers now
    // initialise once the track exists, right before
    // srcObject is set — after the capture, never before it.
    final room = _room;
    final local = room?.localParticipant;
    if (room == null || local == null) {
      throw ShareException('Share room is not connected.');
    }
    if (_localVideoTrack != null) return;
    if (kind == ShareKind.screen) {
      // v2.6.4 — ORDER MATTERS (the screenshot bug): on
      // Android 14+ the foreground service must actually BE
      // foreground before the capture starts. The old code
      // awaited only the MethodChannel invoke, which returns
      // as soon as startForegroundService() is called — the
      // service goes foreground asynchronously afterwards.
      // On Android 14+ getDisplayMedia then threw "Media
      // projections require a foreground service of type
      // MEDIA_PROJECTION" and the share died with that raw
      // exception on screen. Now the start is checked AND
      // waited on; a service that never reaches the
      // foreground fails here with a plain message instead
      // of inside the capture.
      // v2.6.7 — REGRESSION FIX: 2.6.6 gated this start to
      // SDK >= 34, assuming below 14 the capture works from
      // the foreground app with no service behind it. It
      // does NOT on the user's realme 7 Pro (SDK 31): with
      // the service skipped, getDisplayMedia failed TWICE
      // with a MediaProjection-flavoured error (the retry
      // path's message is the proof — it is only reached
      // after a FOREGROUND/MediaProjection/getDisplayMedia
      // first failure). Screen share worked on that phone
      // in <= 2.6.5 with the service running first, so the
      // service starts before the capture on ALL SDKs
      // again. This does NOT reopen the Go crash: the Go
      // death window was the PRE-DIALOG pile-up (session +
      // room + renderers + service before any dialog), and
      // 2.6.6's permission-first order + renderers-after-
      // capture stay in place — the dialog still comes
      // first, renderers still initialise after the track
      // exists. This is one lightweight native step, after
      // the permission, not the old pile-up.
      final serviceStarted = await _startShareService();
      if (!serviceStarted) {
        throw ShareException(
          'Screen share could not start — the system did not '
          'allow it. Please try again.',
        );
      }
      if (!await _waitForShareServiceForeground()) {
        throw ShareException(
          'Screen share could not start — the system did not '
          'allow it. Please try again.',
        );
      }
      // The capture permission was already asked up front in
      // [startShare] (v2.6.6) — the plugin caches the grant
      // natively, so this only runs when the share started
      // another way. Without a grant setScreenShareEnabled
      // fails with no prompt and no usable error.
      if (!_captureGranted) {
        bool granted = false;
        try {
          granted = await Helper.requestCapturePermission();
        } catch (_) {}
        if (!granted) {
          throw ShareException(
            'Screen capture was not allowed. Try Camera Share instead.',
          );
        }
        _captureGranted = true;
      }
      print('Tabut share: capture starting kind=screen');
      lk.LocalTrackPublication? pub;
      try {
        pub = await local.setScreenShareEnabled(true);
      } catch (e) {
        // v2.6.4 — RETRY ONCE: if the capture still failed
        // with the foreground-service error (the service was
        // foreground when checked but dropped, or the check
        // raced it), restart the service, wait again, and try
        // once more before giving up. Any other error (user
        // revoked the capture, no MediaProjection) is not
        // retryable — it becomes the friendly message below.
        // v2.6.7 — the service restart runs on ALL SDKs
        // again (2.6.6 gated it to SDK >= 34; the 7 Pro
        // regression above is exactly a below-34 capture
        // failing for want of the service).
        final msg = e.toString();
        final isForegroundError =
            msg.contains('FOREGROUND') ||
            msg.contains('MediaProjection') ||
            msg.contains('getDisplayMedia');
        if (!isForegroundError) {
          throw ShareException(
            'Screen capture did not start. Please try again.',
          );
        }
        print('Tabut share: screen capture failed ($msg) — retrying once');
        await _stopShareService();
        await _startProjectionService();
        await _waitForShareServiceForeground();
        try {
          pub = await local.setScreenShareEnabled(true);
        } catch (_) {
          throw ShareException(
            'Screen share could not start — the system did not '
            'allow screen capture on this phone. Please try '
            'again, and allow the screen-capture prompt.',
          );
        }
      }
      final track = pub?.track;
      if (track is! lk.LocalVideoTrack) {
        throw ShareException('Screen capture did not start. Try again.');
      }
      print(
        'Tabut share: published screen track '
        'muted=${track.mediaStreamTrack.muted}',
      );
      _localVideoTrack = track;
      await _ensureRenderers();
      print('Tabut share: renderers initialised');
      localRenderer.srcObject = track.mediaStream;
      _watchLocalVideoEnded(track);
      // v2.6.7 — no deferred service start here any more:
      // the service already started (and was waited on)
      // before the capture, on every SDK, so a second
      // fire-and-forget start after publish is redundant.
    } else {
      // v2.6.4: camera shares wait for the foreground service
      // too (camera|microphone type) — on Go / low-RAM phones
      // the old fire-and-forget start could leave the capture
      // with no service behind it, and the app died on the
      // spot instead of failing cleanly. A service that never
      // reaches the foreground is a clean error now, not a
      // crash. The capture itself is wrapped so a camera
      // failure (denied permission, camera busy, Go-device
      // OOM) ends the share with a message, never a crash.
      // v2.6.6: that wait only runs where the service is
      // required first (SDK 14+). Below 14 the service
      // starts after the track is published instead — same
      // deferral as the screen branch above.
      if (_needsServiceFirst) {
        final serviceStarted = await _startShareService();
        if (!serviceStarted) {
          throw ShareException(
            'Camera share could not start — the system did not '
            'allow it. Please try again.',
          );
        }
        if (!await _waitForShareServiceForeground()) {
          throw ShareException(
            'Camera share could not start — the system did not '
            'allow it. Please try again.',
          );
        }
      }
      print('Tabut share: capture starting kind=camera');
      lk.LocalTrackPublication? pub;
      try {
        pub = await local.setCameraEnabled(true);
      } catch (e) {
        print('Tabut share: camera capture failed: $e');
        throw ShareException(
          'Could not open the camera. Check the camera '
          'permission and try again.',
        );
      }
      final track = pub?.track;
      if (track is! lk.LocalVideoTrack) {
        throw ShareException(
          'Could not open the camera. Check the camera permission.',
        );
      }
      print(
        'Tabut share: published camera track '
        'muted=${track.mediaStreamTrack.muted}',
      );
      _localVideoTrack = track;
      await _ensureRenderers();
      print('Tabut share: renderers initialised');
      localRenderer.srcObject = track.mediaStream;
      _watchLocalVideoEnded(track);
      if (!_needsServiceFirst) {
        // v2.6.6 — deferred service (SDK < 14), same as the
        // screen branch: fire-and-forget after publish.
        unawaited(_startShareService());
      }
    }
  }

  /// The OS ended the local capture out from under us (user
  /// stopped it from the system UI): screen ends the share
  /// cleanly, camera re-captures (see [_armCaptureWatchdog] —
  /// this is the immediate trigger, the watchdog is the backup).
  void _watchLocalVideoEnded(lk.LocalVideoTrack track) {
    try {
      track.mediaStreamTrack.onEnded = () {
        print('Tabut share: local video track ended by OS');
        if (!_roleIsHost || state.value != ShareState.live) return;
        if (kind == ShareKind.screen) {
          unawaited(stopShare());
        } else {
          unawaited(_recaptureCamera());
        }
      };
    } catch (_) {}
  }

  /// v1.7.6 — host mic level meter (see [_levelRecorder]).
  /// The LiveKit capture already owns the mic; this second,
  /// passive AudioRecord only feeds the level bars. PCM stream,
  /// no file, no encoder — the PCM bytes themselves are never
  /// read, only the amplitude. Any failure here is swallowed:
  /// the meter falls back to zero and the share is unaffected.
  ///
  /// v1.9.5 — runs ONLY while the host mic is on (started from
  /// [toggleMicMute], stopped there and in [_cleanup]): a live
  /// AudioRecord of its own, it must never hold the mic open
  /// during a mic-off share.
  Future<void> _startMicLevel() async {
    try {
      await _stopMicLevel();
      final recorder = _levelRecorder ??= AudioRecorder();
      // The returned PCM stream is intentionally never listened
      // to — the mixin drops the bytes when there is no listener,
      // so this costs one AudioRecord and nothing else.
      await recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: 16000,
          numChannels: 1,
          autoGain: false,
          echoCancel: false,
          noiseSuppress: false,
        ),
      );
      micLevel.value = 0;
      _levelSub = recorder
          .onAmplitudeChanged(const Duration(milliseconds: 100))
          .listen(
            (a) => micLevel.value = VoiceService.normaliseLevel(a.current),
            onError: (_) => micLevel.value = 0,
          );
    } catch (_) {
      micLevel.value = 0;
    }
  }

  Future<void> _stopMicLevel() async {
    await _levelSub?.cancel();
    _levelSub = null;
    micLevel.value = 0;
    final recorder = _levelRecorder;
    if (recorder != null) {
      try {
        await recorder.cancel();
      } catch (_) {}
    }
  }

  // -- viewer -----------------------------------------------------------

  /// Join a share from a pasted link (or a room id + password).
  /// Returns true once the LiveKit room is joined — the host's
  /// video arrives via TrackSubscribedEvent right after.
  ///
  /// [hostUsername] may be empty: the token answer carries
  /// `host_username`, and that is whose tracks go to the main
  /// remote renderer — so a link works for ANYONE who has it,
  /// even a stranger with no chat to the host.
  Future<bool> joinShare({
    required String roomId,
    required String password,
    String hostUsername = '',
  }) async {
    if (state.value == ShareState.live || state.value == ShareState.starting) {
      // v2.0.6: already joined to THIS room — nothing to do.
      if (session?.roomId == roomId) return true;
      // Joined to a DIFFERENT (possibly stuck, never-connected)
      // share: leave it first. The old code returned false here,
      // so tapping a second share link showed the misleading
      // "Could not join. The link may have been stopped." while
      // the old share's timer kept running on screen.
      await stopShare();
    }
    ensureListening();
    _roleIsHost = false;
    lastError = '';
    // v1.9.1 — FIX (mic bug): the viewer joins HEARING the host.
    // micMuted defaults to true (host mic off) and nothing ever
    // reset it on join, so the arriving remote audio track was
    // disabled and the viewer heard nothing out of the box.
    // The viewer can still tap Mute to silence the host.
    micMuted.value = false;
    joinCameraEnabled.value = false;
    joinMicEnabled.value = false;
    viewerVideoOn.value = false;
    viewerMicOn.value = false;
    state.value = ShareState.starting;
    try {
      // v2.6.4: low-RAM detection before the room is built
      // (capped publish settings), same as the host path.
      await _detectLowRam();
      // The token endpoint validates the password + who may join
      // AND returns the host name + kind — one call instead of
      // /share/join + a token call.
      final data = await _postJson('/livekit/share-token', {
        'room_id': roomId,
        'password': password,
      });
      final host = hostUsername.isNotEmpty
          ? hostUsername
          : (data['host_username'] as String? ?? '');
      if (host.isEmpty) {
        throw ShareException('Could not tell who is sharing. Try again.');
      }
      peerUsername = host;
      peerDisplayName = host;
      kind = shareKindFromName(data['kind'] as String?);
      session = ShareSession(roomId: roomId, password: password, expiresAt: 0);
      // Connect with E2EE (key = the link password). The token
      // call above already validated the password, so a second
      // validation inside _connectRoom would be redundant —
      // connect directly with the token we already hold.
      final url = data['url'] as String? ?? '';
      final token = data['token'] as String? ?? '';
      if (url.isEmpty || token.isEmpty) {
        throw ShareException('Share server did not answer. Try again.');
      }
      // v2.6.4 — THE VIEWER-STUCK-ON-CONNECTING BUG: the host
      // name used to be assigned AFTER _connectWithToken, but
      // _connectWithToken ends with _attachExistingTracks(),
      // whose _onTrackSubscribed only attaches tracks from
      // _hostUsername — still '' (or stale from a previous
      // share) at that point. Tracks the host had ALREADY
      // published were therefore dropped by the sweep, and if
      // the live TrackSubscribed events fired during connect
      // they were dropped the same way: the viewer sat on
      // "Connecting…" with a spinning "Watching <host>" line
      // (the 00:10 / 00:24 screenshots) and no video ever
      // arrived, until the 25 s watchdog gave up. The host is
      // now set BEFORE connecting, and the sweep runs once
      // more after the connect, so already-published tracks
      // attach on both paths.
      // v2.6.6 — RENDERERS BEFORE THE SWEEP: _connectWithToken
      // ends with _attachExistingTracks(), which sets
      // remoteRenderer.srcObject — and that setter throws
      // ('Call initialize before setting the stream') when the
      // renderer was never initialised. The viewer path never
      // called _ensureRenderers (only the host publish did),
      // so a fresh process that only ever JOINED as viewer
      // failed the join outright (or lost the track in the
      // event listener) — it only worked in testing because
      // the phone had hosted before in the same run, leaving
      // the renderers warm. Initialise here, before connecting.
      await _ensureRenderers();
      _hostUsername = host;
      await _connectWithToken(url: url, token: token, password: password);
      _attachExistingTracks();
      state.value = ShareState.live;
      _startElapsedTimer();
      // No video in 25 s = a real error, not a black LIVE box.
      _armRemoteTrackWatchdog();
      return true;
    } catch (e) {
      lastError = e is ShareException ? e.message : e.toString();
      state.value = ShareState.error;
      await _cleanup();
      return false;
    }
  }

  /// Connect to the LiveKit room with a token already in hand
  /// (see [_connectRoom] for the token-fetching variant used by
  /// the host). Shared by [joinShare].
  Future<void> _connectWithToken({
    required String url,
    required String token,
    required String password,
  }) async {
    final e2ee = await lk.E2EEOptions.sharedKey(password);
    // v2.6.4 — LOW-RAM CAP (Android Go, e.g. realme C11 2021,
    // 4 GB): the normal 720p/24fps + 1.2–1.5 Mbps encode plus
    // LiveKit + E2EE frame encryption is enough to kill the app
    // on a Go phone (Loading… then a full crash, every time —
    // no Dart exception, so no catch could save it). On such
    // phones the room is built capped: 360p camera @ 15 fps /
    // 450 kbps, screen 800 kbps @ 10 fps, simulcast still off.
    // (Presets verified in livekit_client 2.15.0:
    // VideoParametersPresets.h360_169 exists; there is no
    // h480_169 in 16:9.) Normal phones keep the exact previous
    // values — nothing changes for them.
    final roomOptions = lk.RoomOptions(
      adaptiveStream: true,
      dynacast: true,
      encryption: e2ee,
      defaultVideoPublishOptions: _lowRam
          ? const lk.VideoPublishOptions(
              videoEncoding: lk.VideoEncoding(
                maxBitrate: 450000,
                maxFramerate: 15,
              ),
              screenShareEncoding: lk.VideoEncoding(
                maxBitrate: 800000,
                maxFramerate: 10,
              ),
              simulcast: false,
            )
          : const lk.VideoPublishOptions(
              videoEncoding: lk.VideoEncoding(
                maxBitrate: 1200000,
                maxFramerate: 24,
              ),
              screenShareEncoding: lk.VideoEncoding(
                maxBitrate: 1500000,
                maxFramerate: 24,
              ),
              simulcast: false,
            ),
      defaultCameraCaptureOptions: _lowRam
          ? const lk.CameraCaptureOptions(
              maxFrameRate: 15,
              params: lk.VideoParametersPresets.h360_169,
            )
          : const lk.CameraCaptureOptions(
              maxFrameRate: 24,
              params: lk.VideoParametersPresets.h720_169,
            ),
    );
    // v2.7.5 — MOBILE-DATA FIX: screen/camera share worked on
    // Wi-Fi / PC but failed on mobile data — the viewer joined
    // Asif's share, LiveKit connected, the timer ran, but no
    // video track ever arrived (38 s, then 24 s+, ending in the
    // 25 s watchdog "Connected, but no video arrived"). Both
    // phones were on 4G. Signalling (wss) worked; media did
    // not. Cause: room.connect() was called with no
    // ConnectOptions, so the SDK used only LiveKit Cloud's
    // server-provided ICE (UDP), which mobile carriers block /
    // shape. Calls survive mobile data because they pass the
    // Metered TURN list (TCP/TLS on 443, which looks like web
    // traffic) — the share now uses that same list.
    //
    // SDK finding (livekit_client 2.15.0, checked in the pub
    // cache before writing this — the brief's "RoomOptions.
    // rtcConfiguration" does not exist): rtcConfiguration lives
    // on ConnectOptions, NOT RoomOptions (options.dart:
    // ConnectOptions.rtcConfiguration; RoomOptions has no such
    // field), and it is passed to room.connect(url, token,
    // connectOptions: ...). Engine._buildRtcConfiguration
    // (engine.dart) uses the server-provided ICE servers ONLY
    // when the client's iceServers is null — setting ours
    // REPLACES LiveKit Cloud's servers, it does NOT merge them.
    // That is fine here because this list is self-sufficient:
    // STUN + Metered TURN (turns:443?transport=tcp and
    // turn:443/80?transport=tcp first) + static-auth / freeturn
    // / legacy fallbacks — the same list verified for calls on
    // mobile data. iceTransportPolicy is deliberately left
    // unset (default: all, NOT relay-only), so Wi-Fi UDP still
    // works fast. This is the ONLY lk.Room( creation in the
    // file — host [_connectRoom] and viewer [joinShare] both go
    // through [_connectWithToken] — so both sides get the relay.
    final connectOptions = lk.ConnectOptions(
      rtcConfiguration: lk.RTCConfiguration(
        iceServers: TurnCredentials.iceServers()
            .map(
              (server) => lk.RTCIceServer(
                urls: [server['urls'] as String],
                username: server['username'] as String?,
                credential: server['credential'] as String?,
              ),
            )
            .toList(),
      ),
    );
    final room = lk.Room(roomOptions: roomOptions);
    _room = room;
    _roomEventsSub = room.events.listen(_onRoomEvent);
    try {
      // v2.6.6 — DIAGNOSTIC: the Go-phone death sits somewhere
      // between "token ok" and "LiveKit connected" (or later).
      // This line names the hop in logcat — if it is the last
      // share line before the process dies, the room connect
      // is the killing hop.
      print('Tabut share: LiveKit connecting…');
      await room.connect(url, token, connectOptions: connectOptions);
      print('Tabut share: LiveKit connected');
    } catch (e) {
      print('Tabut share: LiveKit connect failed: $e');
      await _roomEventsSub?.call();
      _roomEventsSub = null;
      _room = null;
      if (e is lk.LiveKitE2EEException) {
        throw ShareException(
          'End-to-end encryption is not supported on this phone.',
        );
      }
      throw ShareException('Could not connect to the share ($e).');
    }
    _attachExistingTracks();
  }

  /// Stop sharing (host revokes the server session so the link dies)
  /// or leave a share (viewer). Safe to call when idle.
  ///
  /// v1.7.6: idempotent — a second call while a stop is already
  /// running just awaits the first one instead of revoking twice
  /// and cleaning up concurrently.
  ///
  /// v1.7.8 — STOP MUST BE INSTANT (the reported "Stop button
  /// doesn't work"). The old code AWAITED the /share/revoke
  /// POST (60 s timeout, Render free tier often asleep) AND a
  /// delay BEFORE cleaning up or setting state=ended — so the
  /// Stop button sat disabled for up to a minute and looked dead.
  /// Now: the revoke is fire-and-forget (unawaited — it reads
  /// session?.roomId synchronously on entry, before session is
  /// cleared below), and the local cleanup + ended state happen
  /// at once. The LiveKit disconnect tells the viewer at once,
  /// and the server pushes share-bye on revoke too.
  Future<void> stopShare() async {
    final inFlight = _stopInFlight;
    if (inFlight != null) return inFlight;
    final future = _stopShareNow();
    _stopInFlight = future;
    try {
      await future;
    } finally {
      _stopInFlight = null;
    }
  }

  Future<void> _stopShareNow() async {
    final roomId = session?.roomId;
    final wasHost = _roleIsHost;
    if (wasHost && roomId != null) {
      unawaited(_revokeSession());
    }
    await _cleanup();
    // The foreground service goes away with the share — _cleanup
    // already stops it; this is the same call again for the stop
    // path, and it is idempotent.
    await _stopShareService();
    state.value = ShareState.ended;
    session = null;
    peerUsername = '';
    peerDisplayName = '';
    viewerUsername.value = '';
    incomingInvite.value = null;
    micMuted.value = true;
    cameraEnabled.value = true;
    unawaited(_clearPersistedShare());
  }

  /// Back to idle after the ended screen has been shown.
  void reset() {
    if (state.value == ShareState.ended || state.value == ShareState.error) {
      state.value = ShareState.idle;
      lastError = '';
      elapsed.value = Duration.zero;
      micLevel.value = 0;
      micMuted.value = true;
      cameraEnabled.value = true;
      viewerUsername.value = '';
      reconnecting.value = false;
      // v1.9.1 — two-way viewer state (see [_cleanup]).
      joinCameraEnabled.value = false;
      joinMicEnabled.value = false;
      viewerVideoOn.value = false;
      viewerMicOn.value = false;
    }
  }

  // -- toggles ----------------------------------------------------------

  /// v1.7.8/1.7.9 — mic on/off, BOTH shares, BOTH sides.
  /// Host: publishes/unpublishes the local mic track (LiveKit
  /// mute/unmute — no renegotiation, the video never glitches).
  /// The mic starts OFF — the first "on" publishes it (the
  /// permission prompt lands here, not at share start). Viewer:
  /// disables the remote audio track (hearing stops, the host
  /// is unaffected).
  ///
  /// Returns true when the requested change took effect, false
  /// when turning on failed (mic denied / no mic). Never throws.
  /// The old P2P version needed an enable-first-then-re-offer
  /// dance (v1.9.6) because a disabled track froze its audio
  /// m-line as a=inactive — LiveKit has no such trap: muting is
  /// a server signal, not SDP.
  Future<bool> toggleMicMute() async {
    if (state.value != ShareState.live) return false;
    final turningOn = micMuted.value;
    try {
      if (_roleIsHost) {
        final local = _room?.localParticipant;
        if (local == null) return false;
        if (turningOn) {
          var pub = local.getTrackPublicationBySource(
            lk.TrackSource.microphone,
          );
          pub ??= await local.setMicrophoneEnabled(true);
          if (pub == null) {
            lastError = 'Mic could not be shared. Tap Mic again.';
            return false;
          }
          await pub.unmute();
        } else {
          final pub = local.getTrackPublicationBySource(
            lk.TrackSource.microphone,
          );
          if (pub != null) await pub.mute();
          micLevel.value = 0;
          unawaited(_stopMicLevel());
          micMuted.value = true;
          return true;
        }
      } else {
        _remoteAudioTrack?.enabled = turningOn;
      }
    } catch (_) {
      return false;
    }
    // v1.9.5 — the mic is really on now (host side): start the
    // passive level meter — it only ever runs while the mic is
    // on, never during a mic-off share. Viewer side has no meter.
    // v2.6.4: NOT on low-RAM / Go phones — the meter is a second,
    // live AudioRecord of its own, and on a Go phone that extra
    // recorder plus LiveKit + E2EE is load the phone cannot
    // spare. The mic itself still shares; only the level bars
    // stay at zero.
    if (_roleIsHost && turningOn && !_lowRam) {
      unawaited(_startMicLevel());
    }
    micMuted.value = !turningOn;
    return true;
  }

  /// v1.7.9 — camera on/off (host, camera shares only). Turns
  /// the video track off (audio keeps flowing — the share
  /// becomes audio-only until the camera comes back on). The
  /// capture watchdog never fires while the camera is off (see
  /// [_armCaptureWatchdog]). Never throws.
  Future<void> toggleCamera() async {
    if (kind != ShareKind.camera) return;
    if (state.value != ShareState.live || !_roleIsHost) return;
    final local = _room?.localParticipant;
    if (local == null) return;
    final turningOn = !cameraEnabled.value;
    try {
      final pub = await local.setCameraEnabled(turningOn);
      if (turningOn) {
        final track = pub?.track;
        if (track is lk.LocalVideoTrack) {
          _localVideoTrack = track;
          localRenderer.srcObject = track.mediaStream;
          _watchLocalVideoEnded(track);
        }
      }
      cameraEnabled.value = turningOn;
    } catch (_) {}
  }

  /// v1.9.1 — the VIEWER's own published camera (two-way).
  /// First "on" captures + publishes the camera (permission
  /// prompt then, not at join); later toggles just mute/unmute
  /// the publication. The host learns the state from LiveKit
  /// track events — no signal is sent.
  Future<void> toggleJoinCamera() async {
    if (_roleIsHost || state.value != ShareState.live) return;
    final local = _room?.localParticipant;
    if (local == null) return;
    final turningOn = !joinCameraEnabled.value;
    try {
      final pub = await local.setCameraEnabled(turningOn);
      if (turningOn) {
        final track = pub?.track;
        if (track is! lk.LocalVideoTrack) return;
        _localVideoTrack = track;
        guestRenderer.srcObject = track.mediaStream;
      } else {
        guestRenderer.srcObject = null;
      }
      joinCameraEnabled.value = turningOn;
    } catch (_) {}
  }

  /// v1.9.1 — viewer Mic on/off (two-way). Same shape as
  /// [toggleJoinCamera]: first "on" publishes the mic, later
  /// toggles mute/unmute it.
  Future<void> toggleJoinMic() async {
    if (_roleIsHost || state.value != ShareState.live) return;
    final local = _room?.localParticipant;
    if (local == null) return;
    final turningOn = !joinMicEnabled.value;
    try {
      await local.setMicrophoneEnabled(turningOn);
      joinMicEnabled.value = turningOn;
    } catch (_) {}
  }

  /// The camera device currently in use (front/back), for
  /// [switchCamera]. Null until the first switch — the SDK
  /// starts on the front camera by default.
  String? _cameraDeviceId;

  Future<void> switchCamera() async {
    // Screen has no camera track — nothing to switch.
    if (kind != ShareKind.camera) return;
    final track = _localVideoTrack;
    if (track == null || state.value != ShareState.live) return;
    try {
      final devices = await lk.Hardware.instance.enumerateDevices();
      final cameras = devices.where((d) => d.kind == 'videoinput').toList();
      if (cameras.length < 2) return;
      final front = cameras.firstWhere(
        (d) => d.label.toLowerCase().contains('front'),
        orElse: () => cameras.first,
      );
      final back = cameras.firstWhere(
        (d) => d.deviceId != front.deviceId,
        orElse: () => cameras.first,
      );
      final target = _cameraDeviceId == front.deviceId ? back : front;
      await track.switchCamera(target.deviceId);
      _cameraDeviceId = target.deviceId;
    } catch (_) {}
  }

  /// Re-capture the host camera after the OS killed it (capture
  /// watchdog / onEnded). Stops the dead publication, then
  /// publishes a fresh capture and re-attaches the preview. A
  /// failure ends the share cleanly instead of streaming a dead
  /// track.
  Future<void> _recaptureCamera() async {
    if (!_roleIsHost || state.value != ShareState.live || _recapturing) {
      return;
    }
    _recapturing = true;
    try {
      final local = _room?.localParticipant;
      if (local == null) return;
      await local.setCameraEnabled(false);
      final pub = await local.setCameraEnabled(true);
      final track = pub?.track;
      if (track is lk.LocalVideoTrack) {
        _localVideoTrack = track;
        localRenderer.srcObject = track.mediaStream;
        _watchLocalVideoEnded(track);
      }
    } catch (_) {
      unawaited(stopShare());
    } finally {
      _recapturing = false;
    }
  }

  // -- LiveKit room events ----------------------------------------------

  void _onRoomEvent(lk.RoomEvent event) {
    if (event is lk.TrackSubscribedEvent) {
      _onTrackSubscribed(event.participant, event.publication, event.track);
    } else if (event is lk.TrackUnsubscribedEvent) {
      _onTrackUnsubscribed(event.participant, event.publication, event.track);
    } else if (event is lk.TrackMutedEvent) {
      _onTrackMuted(event.participant, event.publication);
    } else if (event is lk.ParticipantConnectedEvent) {
      // Host side: a viewer just joined — the "viewer joined"
      // chip + who the (now unneeded) bye would go to.
      if (_roleIsHost) {
        peerUsername = event.participant.identity;
        viewerUsername.value = event.participant.identity;
      }
    } else if (event is lk.ParticipantDisconnectedEvent) {
      _onParticipantLeft(event.participant);
    } else if (event is lk.RoomDisconnectedEvent) {
      print('Tabut share: LiveKit room disconnected');
      if (state.value == ShareState.live ||
          state.value == ShareState.starting) {
        unawaited(_endFromRoom());
      }
    } else if (event is lk.RoomReconnectingEvent) {
      print('Tabut share: LiveKit reconnecting…');
      reconnecting.value = true;
    } else if (event is lk.RoomReconnectedEvent) {
      print('Tabut share: LiveKit reconnected');
      reconnecting.value = false;
    }
  }

  /// A participant left the room. Viewer side + the leaver is the
  /// host = the share is over. Host side = a viewer left: clear
  /// their PiP + mic dot + the joined chip. (Web viewers leave
  /// the same way — their identity starts with `web-`.)
  void _onParticipantLeft(lk.RemoteParticipant participant) {
    if (!_roleIsHost && participant.identity == _hostUsername) {
      unawaited(_endFromRoom());
      return;
    }
    if (_roleIsHost) {
      if (participant.identity == peerUsername) {
        peerUsername = '';
        viewerUsername.value = '';
      }
      viewerRenderer.srcObject = null;
      _viewerVideoTrack = null;
      viewerVideoOn.value = false;
      viewerMicOn.value = false;
    }
  }

  /// The room went away under us (host stopped, network gave up
  /// after reconnects). Viewer: end quietly. Host: the share is
  /// dead — end with an error and revoke the link.
  Future<void> _endFromRoom() async {
    print('Tabut share: ending from room (host=$_roleIsHost state=${state.value})');
    if (_roleIsHost) {
      lastError = 'Connection lost. Check your connection and try again.';
      state.value = ShareState.error;
      await stopShare();
      return;
    }
    await _cleanup();
    state.value = ShareState.ended;
    session = null;
    incomingInvite.value = null;
  }

  /// A track was subscribed (auto-subscribe is on): attach it to
  /// the right renderer. Viewer side: the HOST's tracks go to the
  /// main remote renderer. Host side: the VIEWER's camera goes to
  /// the PiP, their mic sets the mic dot.
  void _onTrackSubscribed(
    lk.RemoteParticipant participant,
    lk.RemoteTrackPublication publication,
    lk.Track track,
  ) {
    if (state.value != ShareState.live && state.value != ShareState.starting) {
      return;
    }
    if (track is lk.VideoTrack) {
      // v2.6.4: viewer side accepts the host's tracks when the
      // host is known — and, as a safety net, the FIRST remote
      // video track when the host name is somehow still empty
      // (an event that fired before joinShare set it). A
      // viewer-joined share has exactly one remote publisher,
      // so "first remote video" can only be the host.
      final isHostTrack =
          !_roleIsHost &&
          (participant.identity == _hostUsername || _hostUsername.isEmpty);
      if (isHostTrack) {
        if (_hostUsername.isEmpty) _hostUsername = participant.identity;
        _remoteVideoTrack = track;
        _remoteTrackSeen = true;
        _remoteTrackTimer?.cancel();
        remoteRenderer.srcObject = track.mediaStream;
      } else if (_roleIsHost && participant.identity != _myUsername) {
        if (track.source == lk.TrackSource.camera) {
          _viewerVideoTrack = track;
          viewerRenderer.srcObject = track.mediaStream;
          viewerVideoOn.value = true;
        }
      }
    } else if (track is lk.AudioTrack) {
      // v2.6.4: same host fallback as the video branch above —
      // audio can arrive before any video track, while the host
      // name is still empty.
      final isHostTrack =
          !_roleIsHost &&
          (participant.identity == _hostUsername || _hostUsername.isEmpty);
      if (isHostTrack) {
        if (_hostUsername.isEmpty) _hostUsername = participant.identity;
        _remoteAudioTrack = track.mediaStreamTrack;
        _remoteAudioTrack?.enabled = !micMuted.value;
        _remoteTrackSeen = true;
        _remoteTrackTimer?.cancel();
      } else if (_roleIsHost && participant.identity != _myUsername) {
        if (track.source == lk.TrackSource.microphone) {
          viewerMicOn.value = !publication.muted;
        }
      }
    }
  }

  void _onTrackUnsubscribed(
    lk.RemoteParticipant participant,
    lk.RemoteTrackPublication publication,
    lk.Track track,
  ) {
    if (track is lk.VideoTrack) {
      if (track == _remoteVideoTrack) {
        _remoteVideoTrack = null;
        remoteRenderer.srcObject = null;
      }
      if (track == _viewerVideoTrack) {
        _viewerVideoTrack = null;
        viewerRenderer.srcObject = null;
        viewerVideoOn.value = false;
      }
    } else if (track is lk.AudioTrack) {
      if (track.mediaStreamTrack == _remoteAudioTrack) {
        _remoteAudioTrack = null;
      }
      if (_roleIsHost && participant.identity != _myUsername) {
        viewerMicOn.value = false;
      }
    }
  }

  /// A remote track was muted/unmuted. Host side only: the
  /// viewer's camera/mic pills follow it. (Viewer side needs
  /// nothing — the host muting their mic just means silence.)
  void _onTrackMuted(
    lk.Participant participant,
    lk.TrackPublication publication,
  ) {
    if (!_roleIsHost || participant.identity == _myUsername) return;
    if (publication.source == lk.TrackSource.camera) {
      viewerVideoOn.value = !publication.muted;
    } else if (publication.source == lk.TrackSource.microphone) {
      viewerMicOn.value = !publication.muted;
    }
  }

  /// Attach tracks that are already published in the room (host
  /// publishing before the viewer connected). The SDK also fires
  /// TrackSubscribed for them, but the sweep covers the race
  /// where the event fired before our listener attached.
  void _attachExistingTracks() {
    final room = _room;
    if (room == null) return;
    for (final participant in room.remoteParticipants.values) {
      for (final pub in participant.videoTrackPublications) {
        final track = pub.track;
        if (track != null) _onTrackSubscribed(participant, pub, track);
      }
      for (final pub in participant.audioTrackPublications) {
        final track = pub.track;
        if (track != null) _onTrackSubscribed(participant, pub, track);
      }
    }
  }

  /// Viewer-side watchdog: joining "succeeds" (server session +
  /// LiveKit connect) but no media track ever arrives = a black
  /// LIVE box. After 25 s, say so plainly instead of leaving it.
  void _armRemoteTrackWatchdog() {
    _remoteTrackTimer?.cancel();
    _remoteTrackSeen = false;
    _remoteTrackTimer = Timer(const Duration(seconds: 25), () async {
      if (_remoteTrackSeen || state.value != ShareState.live) return;
      lastError =
          'Connected, but no video arrived. The sharer may have stopped, '
          'or the connection is blocked — try again on Wi-Fi.';
      await stopShare();
      state.value = ShareState.error;
    });
  }

  /// Host capture watchdog (see [_captureWatchdog]). A muted local
  /// video track means the OS ended the capture. Camera: silently
  /// re-capture and swap the track. Screen: the capture cannot
  /// come back without the system prompt, so end the share
  /// cleanly (viewers see "Share ended" instead of a frozen
  /// frame).
  ///
  /// v1.7.9: the watchdog never fires while the host turned the
  /// camera OFF on purpose (track muted by the toggle, not by
  /// the OS) — otherwise a deliberate camera-off would look like
  /// a dead capture and re-capture/end the share.
  void _armCaptureWatchdog() {
    _captureWatchdog?.cancel();
    _mutedPolls = 0;
    _captureWatchdog = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!_roleIsHost || state.value != ShareState.live || _recapturing) {
        return;
      }
      // Host turned the camera off on purpose — not a dead
      // capture, leave it alone.
      if (kind == ShareKind.camera && !cameraEnabled.value) return;
      final track = _localVideoTrack?.mediaStreamTrack;
      if (track == null) return;
      final muted = track.muted == true;
      if (!muted) {
        if (_mutedPolls > 0) {
          print(
            'Tabut share: watchdog — track unmuted after '
            '$_mutedPolls muted polls',
          );
        }
        _mutedPolls = 0;
        return;
      }
      _mutedPolls++;
      if (_mutedPolls == 1) {
        print('Tabut share: watchdog — track muted (poll 1/2)');
      }
      if (_mutedPolls < 2) return;
      print(
        'Tabut share: watchdog — track muted twice, '
        '${kind == ShareKind.camera ? 're-capturing camera' : 'stopping screen share'}',
      );
      _mutedPolls = 0;
      if (kind == ShareKind.camera) {
        await _recaptureCamera();
      } else {
        // Screen capture is gone and cannot return without the
        // system prompt — end it for everyone, cleanly.
        unawaited(stopShare());
      }
    });
  }

  // -- socket signals (invite + bye only) --------------------------------

  /// v2.0.7: the live socket now carries only TWO share signals.
  /// Everything else (offer/answer/ICE/viewer-media) is LiveKit
  /// now. `share-invite` still tells the peer a share is
  /// waiting; `share-bye` is the server's revoke push (and an old
  /// build's goodbye) — a redundant end path next to the LiveKit
  /// participant-disconnected event.
  Future<void> _onSignal(Map<String, dynamic> frame) async {
    final payload = frame['payload'] as Map<String, dynamic>;
    final signalKind = payload['kind'] as String? ?? '';
    final from = payload['from'] as String? ?? '';
    final roomId = payload['room_id'] as String? ?? '';
    switch (signalKind) {
      case 'share-invite':
        if (from.isEmpty || roomId.isEmpty) return;
        incomingInvite.value = ShareInvite(
          roomId: roomId,
          kind: shareKindFromName(payload['share_kind'] as String?),
          hostUsername: from,
        );
      case 'share-bye':
        if (roomId != session?.roomId) return;
        // A viewer leaving tells the host nothing new — LiveKit
        // already fired ParticipantDisconnected for them.
        if (_roleIsHost) return;
        await _cleanup();
        state.value = ShareState.ended;
        session = null;
        incomingInvite.value = null;
    }
  }

  // -- renderers + persistence -------------------------------------------

  /// Both kinds have video now, so the renderers are always
  /// initialised. An uninitialised renderer must never be handed
  /// to RTCVideoView (ShareScreen checks [_renderersReady]).
  Future<void> _ensureRenderers() async {
    if (!_renderersReady) {
      await localRenderer.initialize();
      await remoteRenderer.initialize();
      // v1.9.1 — two-way viewer renderers (host PiP + viewer self
      // preview), initialised with the other two so a viewer
      // track can never land on an uninitialised renderer.
      await viewerRenderer.initialize();
      await guestRenderer.initialize();
      _renderersReady = true;
    }
  }

  /// Persist / clear the live host share (see [_persistedShareKey]).
  Future<void> _persistShareSession() async {
    final s = session;
    if (s == null || !_roleIsHost) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _persistedShareKey,
        jsonEncode({
          'room_id': s.roomId,
          'kind': kind?.name ?? 'screen',
          'saved_at_ms': DateTime.now().millisecondsSinceEpoch,
        }),
      );
    } catch (_) {}
  }

  Future<void> _clearPersistedShare() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_persistedShareKey);
    } catch (_) {}
  }

  /// A host share that was live when the app process died (or was
  /// swiped away and the OS killed it anyway). Returns its kind,
  /// or null when there is none / it is stale (> 2 min — the
  /// server's dead-host grace already ended it for the viewers
  /// by then). The capture cannot be resumed without the user, so
  /// the caller just tells them the share ended. Consumes the
  /// record either way.
  Future<String?> consumeStaleHostShare() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_persistedShareKey);
      await prefs.remove(_persistedShareKey);
      if (raw == null || raw.isEmpty) return null;
      // A live share in THIS run is not stale — the service is
      // still running and the viewers still see it.
      if (state.value == ShareState.live) return null;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final savedAt = (m['saved_at_ms'] as num?)?.toInt() ?? 0;
      if (DateTime.now().millisecondsSinceEpoch - savedAt > 120000) {
        return null;
      }
      return (m['kind'] as String?) ?? 'screen';
    } catch (_) {
      return null;
    }
  }

  void _startElapsedTimer() {
    _elapsedTimer?.cancel();
    elapsed.value = Duration.zero;
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      elapsed.value = elapsed.value + const Duration(seconds: 1);
    });
  }

  Future<void> _cleanup() async {
    _elapsedTimer?.cancel();
    _remoteTrackTimer?.cancel();
    _captureWatchdog?.cancel();
    reconnecting.value = false;
    _remoteTrackSeen = false;
    _remoteVideoTrack = null;
    _viewerVideoTrack = null;
    _localVideoTrack = null;
    _cameraDeviceId = null;
    // v1.7.6: the mic level meter stops with the share — a
    // leaked AudioRecord would keep the mic open (and the
    // privacy dot lit) after the share ended.
    // v1.7.8: bounded — a stuck recorder cancel must never
    // hold Stop up (same instant-stop rule as the revoke).
    try {
      await _stopMicLevel().timeout(const Duration(seconds: 2));
    } catch (_) {}
    _remoteAudioTrack = null;
    // v1.9.1 — two-way: clear both PiP renderers + all viewer state.
    viewerRenderer.srcObject = null;
    guestRenderer.srcObject = null;
    joinCameraEnabled.value = false;
    joinMicEnabled.value = false;
    viewerVideoOn.value = false;
    viewerMicOn.value = false;
    micMuted.value = true;
    cameraEnabled.value = true;
    viewerUsername.value = '';
    // Leave the LiveKit room — disconnect stops the local tracks
    // and unpublishes; the renderers are cleared after it.
    await _roomEventsSub?.call();
    _roomEventsSub = null;
    try {
      await _room?.disconnect();
    } catch (_) {}
    try {
      _room?.dispose();
    } catch (_) {}
    _room = null;
    _hostUsername = '';
    // v2.6.6: a stale capture grant must never skip the
    // prompt on a later share.
    _captureGranted = false;
    localRenderer.srcObject = null;
    remoteRenderer.srcObject = null;
    elapsed.value = Duration.zero;
    // Screen share's foreground service ends with the share (also
    // on capture failure — the service was started before the
    // capture attempt). Best-effort; a viewer never started it.
    await _stopProjectionService();
  }

  // -- server session ---------------------------------------------------

  Future<ShareSession> _createSession(
    String viewerUsername,
    ShareKind kind,
  ) async {
    final data = await _postJson('/share/create', {
      'viewer_username': viewerUsername,
      'kind': kind.name,
    });
    return ShareSession(
      roomId: data['room_id'] as String,
      password: data['password'] as String,
      expiresAt: (data['expires_at'] as num).toInt(),
    );
  }

  Future<void> _revokeSession() async {
    final roomId = session?.roomId;
    if (roomId == null) return;
    try {
      await _postJson('/share/revoke', {'room_id': roomId});
    } catch (_) {}
  }

  /// Minimal POST helper (ApiClient is owned by the coordinator — see
  /// the Phase 3 report for the exact methods to move here).
  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, dynamic> body,
  ) async {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw ShareException('Log in first.');
    }
    http.Response res;
    try {
      res = await http
          .post(
            Uri.parse('${ApiConfig.baseUrl}$path'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode(body),
          )
          .timeout(ApiConfig.longTimeout);
    } on TimeoutException {
      throw ShareException(
        'Server is waking up. Please try again in a moment.',
      );
    } catch (_) {
      throw ShareException('Could not reach the server. Try again.');
    }
    Map<String, dynamic> data = <String, dynamic>{};
    try {
      data = jsonDecode(res.body) as Map<String, dynamic>;
    } catch (_) {}
    if (res.statusCode >= 200 && res.statusCode < 300) return data;
    throw ShareException(
      data['error'] as String? ?? 'Server error (${res.statusCode}).',
    );
  }
}
