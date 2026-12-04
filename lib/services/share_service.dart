import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;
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
/// carries BOTH tracks (video + mic audio) in one PeerConnection.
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
/// Real WebRTC. v1.7.9: BOTH kinds carry a mic audio track as
/// well as video — mic is an opt-in toggle (OFF by default) on
/// both shares, for host and viewer. The old separate
/// Microphone kind (v1.7.6) is gone: it lives inside the two
/// shares now.
/// Signaling rides the existing WebSocket exactly like CallService:
/// the server relays `signal` frames live (SDP/ICE are opaque to it,
/// never stored). Media is peer-to-peer over Google's free STUN with
/// the free OpenRelay TURN as fallback (same as CallService).
///
/// Flow (viewer-initiated, so the host never offers into the void):
///  1. Host creates a server session (POST /share/create) — the
///     server mints a room id + password, valid until the host stops,
///     WHO may join (the chat peer). The host also sends a
///     `share-invite` signal so the peer's app can show a banner.
///  2. Viewer opens the link (or pastes it) and calls POST
///     /share/join with the password. The server checks the password
///     hash, the expiry, the revocation flag, and that the caller is
///     the invited peer.
///  3. Viewer sends `share-join` to the host over the socket. The
///     host builds the PeerConnection, offers; viewer answers; ICE
///     flows both ways (`share-ice`).
///  4. Stop (either side) sends `share-bye` and the host revokes the
///     session server-side (POST /share/revoke) — the link dies at
///     once, even if someone saved it.
///
/// One share at a time. Singleton, like CallService.
///
/// v1.9.1 — MIC BUG root cause (found by reading, not guessing):
/// the host WAS sending audio (the "Mic on" pill only flips
/// after a track exists and is enabled), but BOTH viewers
/// started with audio disabled: the app viewer joins with
/// micMuted=true and onTrack disabled the arriving remote track,
/// and the web viewer's <audio> autoplay was blocked with no
/// visible way to unblock it. Fixed: the viewer joins hearing
/// (micMuted=false on join) and the web page shows a "Tap to
/// listen" button when play() is rejected.
/// v1.9.1 — TWO-WAY viewer: the watcher can publish their own
/// camera/mic back (Camera/Mic pills on the Join tab, off by
/// default; lazy capture + viewer re-offer, answered by the
/// host). The host sees the viewer's video in a PiP and hears
/// their mic. The web viewer gets the same controls in the
/// browser page.
class ShareService {
  ShareService._();
  static final ShareService instance = ShareService._();

  /// ICE servers come from [TurnCredentials] (v1.4.39): Google STUN
  /// + Metered static-auth TURN, built fresh per share so the 24 h
  /// credential is never stale. The old static `openrelayproject`
  /// pair stopped allocating — same failure as 1-1 calls.

  /// Link format (v1.4.13): a plain https link to the server's
  /// browser viewer page — paste it into ANY browser (Chrome on a
  /// phone or desktop) and it plays the live share, no Buraq app
  /// needed. The old `buraq://share/…` link only worked inside the
  /// app. The 8-char password in the URL is the only credential.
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
  /// / [reset]. The host learns the state from the
  /// `share-viewer-media` signal ([viewerVideoOn]/[viewerMicOn]).
  final ValueNotifier<bool> joinCameraEnabled = ValueNotifier(false);
  final ValueNotifier<bool> joinMicEnabled = ValueNotifier(false);

  /// v1.9.1 — HOST side: what the watching viewer is publishing
  /// right now (from their `share-viewer-media` signal). The host
  /// screen shows the viewer PiP while [viewerVideoOn] is true
  /// and a mic dot while [viewerMicOn] is true. Cleared when the
  /// viewer leaves ([_resetViewerConnection]) and in [_cleanup].
  final ValueNotifier<bool> viewerVideoOn = ValueNotifier(false);
  final ValueNotifier<bool> viewerMicOn = ValueNotifier(false);

  /// The remote audio track (viewer side, camera shares) — kept
  /// so [toggleMicMute] can disable what the viewer hears. The
  /// native WebRTC layer plays remote audio automatically, so
  /// there is no element to mute: disabling the track is the
  /// mute. Null for the host, and for screen shares (no audio).
  MediaStreamTrack? _remoteAudioTrack;

  /// v1.7.6 — the viewer currently watching (host side, '' =
  /// nobody). Set on `share-join`, cleared when the viewer leaves
  /// or the PC is reset. The host screen animates a
  /// "viewer joined / left" chip from this instead of rebuilding
  /// on every signal.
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

  RTCPeerConnection? _pc;
  MediaStream? _localStream;

  /// v1.9.1 — the VIEWER's own published camera/mic streams
  /// (two-way). Captured lazily on the first Camera/Mic toggle
  /// ([_captureGuestTrack]) — a watch-only viewer is never asked
  /// for camera/mic permission. Stopped in [_cleanup].
  MediaStream? _guestVideoStream;
  MediaStream? _guestAudioStream;
  StreamSubscription<Map<String, dynamic>>? _signalSub;
  Timer? _elapsedTimer;
  bool _renderersReady = false;

  /// v1.7.6 — the viewer-joined chip, plus the mic level meter,
  /// both live in the service so the screen can listen to them
  /// without rebuilding the whole page every second.
  /// v1.7.9: true when this share carries mic audio — BOTH
  /// kinds now (screen + camera), off by default.
  bool get hasAudio => kind == ShareKind.camera || kind == ShareKind.screen;

  /// v1.7.6 — the mic level meter. A second, passive AudioRecord
  /// (the `record` package's `startStream`: PCM only, NO file, NO
  /// encoder running) whose amplitude is the meter. WebRTC owns
  /// the real capture; this one only listens. It is best-effort:
  /// if it cannot start (mic busy, another recorder holding it)
  /// the share still works and the meter just sits at zero.
  /// Started after the WebRTC capture, stopped in [_cleanup].
  AudioRecorder? _levelRecorder;
  StreamSubscription<Amplitude>? _levelSub;

  /// v1.7.6 — [stopShare] dedupe: Stop can be tapped twice, and
  /// the capture watchdog + the connection watchdog + a
  /// share-bye can all fire at once. Without this the bye was
  /// sent twice, the session revoked twice and [_cleanup] ran
  /// concurrently with itself. A second call now just awaits
  /// the first one.
  Future<void>? _stopInFlight;

  /// v1.4.14 — why the viewer FROZE instead of ending (user repro):
  /// * The host's Stop only sent `share-bye` over the live socket
  ///   and then revoked the session — the revoke itself told NO
  ///   viewer anything, and if that one signal frame was lost (or
  ///   the host was swiped away and Dart died before sending it),
  ///   the viewer sat on a dead PeerConnection showing the last
  ///   frame forever. The server (v0.6.6) now pushes share-bye on
  ///   revoke AND 10 s after a dead host socket, and the viewers
  ///   below also end themselves on a dead connection.
  /// * ICE candidates arriving before the remote description was
  ///   set were added straight away, threw, and were swallowed by
  ///   `catch (_) {}` — the relay candidates that would have
  ///   connected the share (especially on mobile data) were lost.
  ///   They are queued now and flushed after setRemoteDescription,
  ///   exactly like CallService's _pendingIce (v1.1.35).
  /// * An offer arriving before the viewer's PeerConnection existed
  ///   was dropped with a bare `return` — no retry, black screen.
  ///   It is stored as [_pendingOffer] and processed once the PC
  ///   is ready.
  /// * Nothing ever told the viewer the video was not coming: the
  ///   screen said LIVE over a black box. [_remoteTrackTimer] fires
  ///   after 25 s with no remote track and surfaces a real error.
  final List<Map<String, dynamic>> _pendingIce = [];
  bool _remoteDescriptionSet = false;
  Map<String, dynamic>? _pendingOffer;
  Timer? _remoteTrackTimer;
  bool _remoteTrackSeen = false;

  /// v1.9.2 — AUTO-RECONNECT (network handover, CallService
  /// v1.6.9 pattern): Wi-Fi → mobile data mid-share used to end
  /// the share (host: error + stop; viewer: ended) because the
  /// old onConnectionState only knew "5 s grace, then end". Now
  /// a disconnect triggers an ICE restart + re-offer instead,
  /// and a connectivity change (Wi-Fi off / mobile data on)
  /// triggers one at once — the share link/session stays alive
  /// across the drop and the share resumes when the network
  /// returns. [reconnecting] drives the "Reconnecting…" UI.
  /// [_handoverTimer] is the 45 s recovery window (same as
  /// calls): if ICE never recovers inside it, the share ends
  /// with 'Connection lost'. [_iceDisconnectedTimer] is the
  /// 10 s grace for a `disconnected` ICE state (a brief blip
  /// recovers on its own); [_iceRestartTried] is single-use per
  /// network (reset on handover, like calls); the 2 s debounce
  /// in [_iceRestartAttemptedAt] stops the double-fire from
  /// spending two restarts on one failure.
  final ValueNotifier<bool> reconnecting = ValueNotifier(false);
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  List<ConnectivityResult> _lastConnectivity = const [];
  Timer? _handoverTimer;
  Timer? _iceDisconnectedTimer;
  bool _iceDisconnected = false;
  DateTime? _iceRestartAttemptedAt;
  bool _iceRestartTried = false;
  static const _handoverWindow = Duration(seconds: 45);

  /// v1.4.14 — host capture watchdog: the local screen/camera
  /// track going muted means the OS killed the capture (the
  /// user stopped it from the system UI, or the activity died).
  /// Polled every 2 s while live; 2 consecutive muted polls
  /// (~4 s) act — camera re-captures silently, screen ends the
  /// share cleanly (bye + revoke) so viewers see "Share ended"
  /// instead of a frozen frame. Never fires while stopping.
  Timer? _captureWatchdog;
  int _mutedPolls = 0;
  bool _recapturing = false;

  /// v1.4.14 — a live HOST share, persisted so a relaunch can
  /// tell the user their share died with the app (the capture
  /// itself cannot be re-created without the user — screen share
  /// needs the system prompt again). Cleared on every real stop.
  static const _persistedShareKey = 'active_share_v1';

  Future<void> _flushPendingIce() async {
    if (_pc == null || _pendingIce.isEmpty) return;
    final queued = List<Map<String, dynamic>>.of(_pendingIce);
    _pendingIce.clear();
    for (final c in queued) {
      try {
        await _pc!.addCandidate(
          RTCIceCandidate(
            c['candidate'] as String?,
            c['sdpMid'] as String?,
            c['sdpMLineIndex'] as int?,
          ),
        );
      } catch (_) {}
    }
  }

  Future<void> _flushPendingOffer() async {
    final offer = _pendingOffer;
    if (offer == null || _pc == null) return;
    _pendingOffer = null;
    await _handleOffer(offer);
  }

  /// Viewer-side watchdog: joining "succeeds" (server session +
  /// signal) but no media track ever arrives = a black LIVE box.
  /// After 25 s, say so plainly instead of leaving it.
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
  /// Home / Recents swipe keeps the capture + WebRTC sending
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

  /// Start the foreground service for [kind] ("screen"/"camera").
  /// v1.7.9: BOTH kinds also capture the mic, so the native
  /// service starts with the microphone type combined in
  /// (screen = mediaProjection|microphone, camera =
  /// camera|microphone — see MediaProjectionService.kt). Android
  /// 14 needs the matching type, and the manifest must declare
  /// it; without it the mic stops the moment the app
  /// backgrounds.
  Future<void> _startShareService() async {
    try {
      await _shareChannel.invokeMethod<bool>('startShareService', {
        'kind': kind?.name ?? 'screen',
      });
    } catch (_) {}
  }

  Future<void> _stopShareService() async {
    try {
      await _shareChannel.invokeMethod<bool>('stopShareService');
    } catch (_) {}
  }

  // Back-compat names for the old screen-only calls (v1.1.7).
  Future<void> _startProjectionService() => _startShareService();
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
  /// when the server session or the media capture failed.
  ///
  /// Capture happens BEFORE going live (v1.1.7): the renderers are
  /// initialised and the screen/camera is captured first, and only
  /// then is state set to live. Previously state went live with no
  /// capture at all, and the screen showed an uninitialised
  /// renderer — which closed the app.
  ///
  /// v1.7.9: camera shares capture video + mic audio together
  /// (both on by default — the host turns either off with the
  /// Camera / Mic toggles). Screen shares stay video-only.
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
    // v1.7.9: a fresh share starts with camera on + MIC OFF
    // (user's call — mic is an opt-in toggle in both shares).
    cameraEnabled.value = true;
    micMuted.value = true;
    state.value = ShareState.starting;
    try {
      final created = await _createSession(peerUsername ?? '', kind);
      session = created;
      // Capture now — throws ShareException on denial, before any
      // video view is shown. The PeerConnection itself is still
      // only built when a viewer joins (see _offerToViewer), so no
      // ICE candidate is ever sent into the void.
      await _captureLocal();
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

  /// The viewer said `share-join`: build the PeerConnection (the
  /// capture already exists from [startShare]) and offer now.
  /// v1.7.6: a second viewer re-offers on the SAME connection
  /// instead of capturing a second stream — but the old code did
  /// it on the FIRST viewer's live PC, so the first viewer froze
  /// until the 5 s watchdog ended them. [_onSignal] now byes +
  /// resets the old viewer first, so this always offers on a
  /// fresh (or still empty) connection.
  Future<void> _offerToViewer() async {
    if (session == null || kind == null || state.value != ShareState.live) {
      return;
    }
    try {
      await _setupPeerConnection(host: true);
      final offer = await _pc!.createOffer();
      await _pc!.setLocalDescription(offer);
      // DIAG (mic bug, fourth round): direction of the first
      // offer's audio m-line — the baseline the re-offer is
      // compared against.
      print('Buraq: share first-offer audio=${_audioDirection(offer.sdp)}');
      _sendSignal({
        'kind': 'share-offer',
        'room_id': session!.roomId,
        'sdp': offer.toMap(),
        'from': _myUsername,
      });
    } catch (e) {
      lastError = 'Could not start sharing: $e';
      state.value = ShareState.error;
      await stopShare();
    }
  }

  /// v1.7.6 — host mic level meter (see [_levelRecorder]).
  /// The WebRTC capture already owns the mic; this second,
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
  /// Returns true once the remote video is expected — the answer is
  /// sent as soon as the host's offer arrives.
  ///
  /// [hostUsername] may be empty: the server answers /share/join
  /// with `host_username`, and that is who the WebRTC signals are
  /// addressed to — so a link works for ANYONE who has it, even a
  /// stranger with no chat to the host.
  Future<bool> joinShare({
    required String roomId,
    required String password,
    String hostUsername = '',
  }) async {
    if (state.value == ShareState.live || state.value == ShareState.starting) {
      return false;
    }
    ensureListening();
    _roleIsHost = false;
    lastError = '';
    // v1.9.1 — FIX (mic bug): the viewer joins HEARING the host.
    // micMuted defaults to true (host mic off) and nothing ever
    // reset it on join, so onTrack disabled the arriving remote
    // audio track (audio.enabled = !micMuted) and the viewer heard
    // nothing out of the box — the "Mic on" pill on the host side
    // was honest, but no viewer ever heard it. The viewer can
    // still tap Mute to silence the host.
    micMuted.value = false;
    joinCameraEnabled.value = false;
    joinMicEnabled.value = false;
    viewerVideoOn.value = false;
    viewerMicOn.value = false;
    state.value = ShareState.starting;
    try {
      final data = await _postJson('/share/join', {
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
      // v1.7.6: parse all three kinds — the old code only knew
      // 'camera' vs 'screen', so a microphone session opened as
      // a screen share (video box, wrong title).
      kind = shareKindFromName(data['kind'] as String?);
      session = ShareSession(
        roomId: roomId,
        password: password,
        expiresAt: (data['expires_at'] as num?)?.toInt() ?? 0,
      );
      await _setupPeerConnection(host: false);
      // The host offers when it sees this.
      _sendSignal({
        'kind': 'share-join',
        'room_id': roomId,
        'from': _myUsername,
      });
      state.value = ShareState.live;
      _startElapsedTimer();
      // No video in 25 s = a real error, not a black LIVE box.
      _armRemoteTrackWatchdog();
      unawaited(_flushPendingOffer());
      return true;
    } catch (e) {
      lastError = e is ShareException ? e.message : e.toString();
      state.value = ShareState.error;
      await _cleanup();
      return false;
    }
  }

  /// Stop sharing (host revokes the server session so the link dies)
  /// or leave a share (viewer). Safe to call when idle.
  ///
  /// v1.7.6: idempotent — a second call while a stop is already
  /// running just awaits the first one instead of sending a
  /// second bye, revoking twice and cleaning up concurrently.
  ///
  /// v1.4.14: the bye is sent, then we WAIT ~350 ms before the
  /// revoke — the old code fired the (async, unawaited) signal and
  /// revoked + cleaned up in the same breath, so the bye frame
  /// could still be sitting in the socket's send queue when the
  /// session died. The server (v0.6.6) also pushes share-bye on
  /// revoke now, so even a lost bye still ends the viewers — this
  /// delay is the belt to that brace.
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
    final wasLive =
        state.value == ShareState.live || state.value == ShareState.starting;
    final roomId = session?.roomId;
    final wasHost = _roleIsHost;
    if (wasLive && peerUsername.isNotEmpty) {
      _sendSignal({
        'kind': 'share-bye',
        'room_id': roomId ?? '',
        'from': _myUsername,
      });
    }
    // v1.7.8 — STOP MUST BE INSTANT (the reported "Stop button
    // doesn't work"). The old code AWAITED the /share/revoke
    // POST (60 s timeout, Render free tier often asleep) AND a
    // 350 ms delay BEFORE cleaning up or setting state=ended —
    // so the Stop button sat disabled with _busy=true for up to
    // a minute and looked dead. Now: the revoke is fire-and-
    // forget (unawaited — it reads session?.roomId synchronously
    // on entry, before session is cleared below; the link dies
    // on the server within the call, and link expiry kills it
    // anyway), and the local cleanup + ended state happen at
    // once. The bye above already went out on the live socket,
    // and the server pushes share-bye on revoke too.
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

  /// v1.7.8/1.7.9 — mic on/off, BOTH shares, BOTH sides.
  /// Host: enables/disables the local mic track (sending stops,
  /// the share stays live, the meter drops to zero). The mic
  /// starts OFF (v1.7.9, user's call) — the first "on" captures
  /// the mic if no track exists yet (permission may have been
  /// denied at start, or the start-time capture failed) and
  /// renegotiates with the viewer if one is already connected.
  /// Viewer: disables the remote audio track (hearing stops, the
  /// host is unaffected).
  ///
  /// v1.9.2 — HONEST PILL (mic bug, second round): the old code
  /// flipped the pill from local state alone, so "Mic on" could
  /// show while no audio was negotiated at all — the start-time
  /// capture can fail (first offer video-only) and the
  /// toggle-time re-offer can be silently lost (createOffer /
  /// send / answer failures were all `catch (_) {}`), while the
  /// meter still animated (it is a separate AudioRecord). Now
  /// turning on VERIFIES an enabled audio sender is live on the
  /// PC ([_verifyMicSending]); if there is none it re-captures
  /// + renegotiates, and if that still fails the pill stays
  /// "Mic off" and [lastError] says so. Returns true when the
  /// requested change took effect, false when turning on
  /// failed. Never throws.
  ///
  /// v1.9.6 — INACTIVE M-LINE (mic bug, third round): the v1.9.2
  /// pill verified a local enabled sender — but the audio m-line
  /// was already frozen as a=inactive in every offer, because
  /// the mic track is DISABLED at every offer-creation moment
  /// (mic off by default; the start-time capture and the late
  /// capture both leave it disabled until the toggle enables
  /// it). A disabled track negotiates a=inactive (Unified Plan
  /// JSEP), and enabling it afterwards never restarts RTP — so
  /// the pill went green, the meter animated, and neither viewer
  /// heard anything, in BOTH kinds. Now turning on enables the
  /// track FIRST and re-offers after that, so the offer carries
  /// an active audio m-line; a failed re-offer leaves the pill
  /// off. The two-way viewer mic ([toggleJoinMic]) never had
  /// this bug — its track is captured enabled.
  Future<bool> toggleMicMute() async {
    if (state.value != ShareState.live) return false;
    final turningOn = micMuted.value;
    try {
      if (_roleIsHost) {
        if (turningOn) {
          // No mic track yet — capture one now.
          if (_localAudioTrack == null) {
            if (!await _captureMicTrack()) return false;
          }
          // v1.9.6 — ENABLE FIRST, THEN RE-OFFER (mic bug, third
          // round): a disabled track negotiates its audio m-line
          // as a=inactive (Unified Plan JSEP), so every offer
          // ever sent while the mic was off froze the m-line
          // inactive — enabling the track afterwards never
          // restarted RTP, and the pill still went green because
          // the local sender existed and was enabled. The offer
          // must be created with the track ENABLED. No PC yet
          // (no viewer joined) is fine — the track rides the
          // first offer, enabled.
          for (final t in _localStream?.getAudioTracks() ?? const []) {
            t.enabled = true;
          }
          var sending = await _renegotiate() && await _verifyMicSending();
          if (!sending) {
            // The re-offer never went out, or no audio sender is
            // live on the PC — re-capture once, then enable +
            // re-offer + verify again; still nothing means stay
            // off (see the doc above).
            var recovered = false;
            if (await _captureMicTrack()) {
              for (final t in _localStream?.getAudioTracks() ?? const []) {
                t.enabled = true;
              }
              recovered = await _renegotiate() && await _verifyMicSending();
            }
            if (!recovered) {
              for (final t in _localStream?.getAudioTracks() ?? const []) {
                t.enabled = false;
              }
              lastError = 'Mic could not be shared. Tap Mic again.';
              return false;
            }
          }
        } else {
          // v1.9.5 — mic off means the level meter stops too:
          // it is a live AudioRecord of its own and must not
          // keep the mic (and the privacy indicator) open while
          // the mic is off.
          for (final t in _localStream?.getAudioTracks() ?? const []) {
            t.enabled = false;
          }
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
    if (_roleIsHost && turningOn) unawaited(_startMicLevel());
    micMuted.value = !turningOn;
    return true;
  }

  /// v1.9.2 — is an enabled mic audio track actually a sender on
  /// the live PC? No PC yet (no viewer joined) counts as true —
  /// the track rides the first offer when a viewer joins (see
  /// [_setupPeerConnection]). A missing/disabled sender with a
  /// live PC is the "Mic on but nobody hears it" bug.
  Future<bool> _verifyMicSending() async {
    final pc = _pc;
    if (pc == null) return true;
    try {
      for (final sender in await pc.getSenders()) {
        final track = sender.track;
        if (track != null && track.kind == 'audio' && track.enabled) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// The host's local mic track, if one was captured (null while
  /// the mic is off AND never captured, or when the mic capture
  /// failed at start).
  MediaStreamTrack? get _localAudioTrack =>
      _localStream?.getAudioTracks().firstOrNull;

  /// v1.7.9 — camera on/off (host, camera shares only). Turns
  /// the video track off (audio keeps flowing — the share becomes
  /// audio-only until the camera comes back on). The capture
  /// watchdog never fires while the camera is off (see
  /// [_armCaptureWatchdog]). Never throws.
  void toggleCamera() {
    if (kind != ShareKind.camera) return;
    if (state.value != ShareState.live || !_roleIsHost) return;
    final off = cameraEnabled.value;
    try {
      for (final t in _localStream?.getVideoTracks() ?? const []) {
        t.enabled = !off;
      }
    } catch (_) {
      return;
    }
    cameraEnabled.value = !off;
  }

  /// Capture the mic as a separate audio track and attach it to
  /// the live local stream (screen shares: the screen capture has
  /// no audio of its own; camera shares: the start-time
  /// audio+video capture failed on the audio side). The track
  /// starts DISABLED (mic is off by default) — the caller
  /// enables it. Returns false when the mic could not be opened
  /// (denied / no mic) — the share goes on video-only.
  ///
  /// v1.9.6 — NO renegotiation here: the offer must be created
  /// with the track ENABLED (see [toggleMicMute]) — an offer
  /// created while the track is still disabled negotiates the
  /// audio m-line as a=inactive, and no RTP ever flows on it.
  /// The caller enables the track first and re-offers after
  /// that; a viewer already connected gets the new track that
  /// way. At start time ([_captureLocal]) there is no PC yet,
  /// so nothing is lost.
  Future<bool> _captureMicTrack() async {
    if (_localStream == null) return false;
    MediaStream? mic;
    try {
      mic = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': false,
      });
    } catch (_) {
      return false;
    }
    final track = mic.getAudioTracks().firstOrNull;
    if (track == null) {
      try {
        await mic.dispose();
      } catch (_) {}
      return false;
    }
    track.enabled = false;
    track.onEnded = () {
      // OS killed the mic — mark it off, video keeps flowing.
      if (_roleIsHost && state.value == ShareState.live) {
        micMuted.value = true;
        micLevel.value = 0;
      }
    };
    try {
      await _localStream!.addTrack(track);
      // The stream alone does not reach the viewer — the track
      // must also be a sender on the live PC (unified plan).
      if (_pc != null) {
        await _pc!.addTrack(track, _localStream!);
      }
    } catch (_) {
      try {
        await track.stop();
      } catch (_) {}
      return false;
    }
    // v1.9.6: no renegotiation here — the caller ([toggleMicMute])
    // enables the track first and re-offers after that (see the
    // doc above). An offer created while the track is still
    // disabled negotiates the audio m-line as a=inactive.
    return true;
  }

  /// DIAG (mic bug, fourth round): the direction of the `m=audio`
  /// section of an SDP string — `sendonly` / `sendrecv` /
  /// `recvonly` / `inactive`, or `none` when there is no audio
  /// m-line at all. A section with no direction line defaults to
  /// `sendrecv` (the RFC default). Pure string parsing, never
  /// throws. Logcat tag: `Buraq: share ...`.
  static String _audioDirection(String? sdp) {
    if (sdp == null || sdp.isEmpty) return 'none';
    final lines = sdp.split('\n');
    var inAudio = false;
    for (final raw in lines) {
      final line = raw.trim();
      if (line.startsWith('m=')) {
        if (inAudio) break;
        inAudio = line.startsWith('m=audio');
        continue;
      }
      if (!inAudio) continue;
      if (line == 'a=sendonly' ||
          line == 'a=sendrecv' ||
          line == 'a=recvonly' ||
          line == 'a=inactive') {
        return line.substring(2);
      }
    }
    return inAudio ? 'sendrecv' : 'none';
  }

  /// DIAG (mic bug, fourth round): one-shot RTP check 3 s after a
  /// negotiation — proves whether audio bytes actually flow, vs
  /// the negotiation succeeding but nothing playing. Logs one
  /// line; a failed getStats just logs nothing. Never throws.
  Future<void> _logAudioRtp({required bool outbound}) async {
    final pc = _pc;
    if (pc == null) return;
    await Future.delayed(const Duration(seconds: 3));
    if (_pc != pc || state.value != ShareState.live) return;
    try {
      final reports = await pc.getStats();
      for (final r in reports) {
        final kind = r.values['kind'] ?? r.values['mediaType'];
        if (kind != 'audio') continue;
        if (outbound && r.type == 'outbound-rtp') {
          print('Buraq: share audio RTP sent bytes=${r.values['bytesSent']}');
          return;
        }
        if (!outbound && r.type == 'inbound-rtp') {
          print(
            'Buraq: share audio RTP received bytes=${r.values['bytesReceived']}',
          );
          return;
        }
      }
      print(
        'Buraq: share audio RTP ${outbound ? 'sent' : 'received'} bytes=none (no audio rtp report)',
      );
    } catch (_) {}
  }

  /// Re-offer the current tracks to the connected viewer (host
  /// only, after a track was added mid-share — the mic turned on
  /// late). The viewer answers a re-offer exactly like the first
  /// one ([_handleOffer]), so no viewer change was needed.
  ///
  /// v1.9.6 — also called on EVERY mic-on, after the track is
  /// enabled ([toggleMicMute]): the offer must be created with
  /// the track enabled, or the audio m-line negotiates as
  /// a=inactive and no RTP ever flows.
  ///
  /// v1.9.2 — returns whether the offer was created and handed
  /// to the signal layer, retrying up to 3 times: the old
  /// fire-and-forget version swallowed createOffer failures, so
  /// a lost re-offer left the pill on "Mic on" with no audio
  /// ever reaching the viewer. No PC yet (no viewer joined) is
  /// not a failure — the track rides the first offer instead.
  Future<bool> _renegotiate() async {
    final pc = _pc;
    if (pc == null || !_roleIsHost || state.value != ShareState.live) {
      return true;
    }
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final offer = await pc.createOffer();
        await pc.setLocalDescription(offer);
        // DIAG (mic bug, fourth round): the audio m-line
        // direction of the re-offer actually sent — proves
        // whether the enable-before-offer landed (sendonly /
        // sendrecv) or the line is still inactive.
        print('Buraq: share re-offer audio=${_audioDirection(offer.sdp)}');
        _sendSignal({
          'kind': 'share-offer',
          'room_id': session?.roomId ?? '',
          'sdp': offer.toMap(),
          'from': _myUsername,
        });
        return true;
      } catch (e) {
        print('Buraq: share re-offer attempt $attempt failed: $e');
        if (attempt < 2) {
          await Future.delayed(const Duration(milliseconds: 600));
        }
      }
    }
    print('Buraq: share re-offer failed after 3 attempts');
    return false;
  }

  /// v1.9.1 — two-way viewer: the VIEWER re-offers after adding
  /// their camera/mic track mid-share (see [_captureGuestTrack]).
  /// The host answers it ([_handleReoffer]) — the same
  /// offer/answer exchange as the first offer, just initiated
  /// from the other side. Never throws; a failed renegotiation
  /// just leaves the viewer watch-only.
  ///
  /// v1.9.2 — AUTO-RECONNECT: with [iceRestart] the re-offer
  /// carries the legacy `IceRestart` mandatory key (CallService
  /// v1.6.0 lesson — a flat `iceRestart` key is silently
  /// dropped by the plugin), so the host's answer re-gathers
  /// ICE on the new network instead of re-offering the dead
  /// pair.
  Future<void> _renegotiateAsViewer({bool iceRestart = false}) async {
    final pc = _pc;
    if (pc == null || _roleIsHost || state.value != ShareState.live) {
      return;
    }
    try {
      final offer = iceRestart
          ? await pc.createOffer({
              'mandatory': {
                'OfferToReceiveAudio': true,
                'OfferToReceiveVideo': true,
                'IceRestart': true,
              },
              'optional': [],
            })
          : await pc.createOffer();
      await pc.setLocalDescription(offer);
      _sendSignal({
        'kind': 'share-offer',
        'room_id': session?.roomId ?? '',
        'sdp': offer.toMap(),
        'from': _myUsername,
      });
    } catch (_) {}
  }

  /// v1.9.1 — two-way viewer: answer a viewer's re-offer (host
  /// only). Unlike [_handleOffer] (the first offer, where a
  /// failure ends the join) a failure here is swallowed — the
  /// viewer simply stays watch-only and can toggle again.
  Future<void> _handleReoffer(Map<String, dynamic> sdp) async {
    if (_pc == null || !_roleIsHost) return;
    try {
      await _pc!.setRemoteDescription(
        RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
      );
      _remoteDescriptionSet = true;
      await _flushPendingIce();
      final answer = await _pc!.createAnswer();
      await _pc!.setLocalDescription(answer);
      _sendSignal({
        'kind': 'share-answer',
        'room_id': session?.roomId ?? '',
        'sdp': answer.toMap(),
        'from': _myUsername,
      });
    } catch (_) {}
  }

  // -- auto-reconnect (v1.9.2, CallService v1.6.9 pattern) --------

  /// ICE restart after a failure or a network handover.
  /// Mirrors CallService._tryIceRestartOrEnd: the failure that
  /// spends the restart arrives twice (onIceConnectionState
  /// `failed` + onConnectionState `failed`), so a retry within
  /// 2 s of the last attempt is the same failure, not a failed
  /// restart. The restart is single-use per network — a second
  /// failure after it means the network really is gone, so the
  /// share ends (see [_endAfterFailedReconnect]); a handover
  /// resets the flag for a fresh restart on the new network.
  Future<void> _tryIceRestartOrEnd() async {
    if (state.value != ShareState.live || _pc == null) return;
    final now = DateTime.now();
    if (_iceRestartAttemptedAt != null &&
        now.difference(_iceRestartAttemptedAt!) < const Duration(seconds: 2)) {
      return;
    }
    if (_iceRestartTried) {
      await _endAfterFailedReconnect();
      return;
    }
    _iceRestartAttemptedAt = now;
    _iceRestartTried = true;
    _iceDisconnectedTimer?.cancel();
    _iceDisconnectedTimer = null;
    _iceDisconnected = false;
    reconnecting.value = true;
    _armHandoverTimeout();
    if (_roleIsHost) {
      await _doIceRestart();
    } else {
      await _renegotiateAsViewer(iceRestart: true);
    }
  }

  /// Host-side ICE restart (CallService v1.6.0 pattern): fresh
  /// TURN credentials + a fresh offer with the legacy `IceRestart`
  /// mandatory key — flutter_webrtc 1.7.0 only reads `mandatory` /
  /// `optional` sub-maps, a flat `iceRestart` key is silently
  /// dropped, so a plain re-offer would NOT restart ICE. The
  /// viewer answers it exactly like the first offer.
  Future<void> _doIceRestart() async {
    final pc = _pc;
    if (pc == null || !_roleIsHost || state.value != ShareState.live) return;
    try {
      try {
        await pc.setConfiguration({
          'iceServers': TurnCredentials.iceServers(),
          'iceTransportPolicy': 'all',
          'sdpSemantics': 'unified-plan',
        });
      } catch (_) {}
      final offer = await pc.createOffer({
        'mandatory': {
          'OfferToReceiveAudio': true,
          'OfferToReceiveVideo': true,
          'IceRestart': true,
        },
        'optional': [],
      });
      await pc.setLocalDescription(offer);
      _sendSignal({
        'kind': 'share-offer',
        'room_id': session?.roomId ?? '',
        'sdp': offer.toMap(),
        'from': _myUsername,
      });
    } catch (_) {
      print('Buraq: share ICE restart offer failed');
    }
  }

  /// Recovery window for a live share whose ICE died (45 s, same
  /// as calls): cancelled the moment ICE reports connected again
  /// (see the state handlers). If the window expires with the
  /// share still reconnecting, the share ends with 'Connection
  /// lost' instead of hanging on a frozen frame forever.
  void _armHandoverTimeout() {
    _handoverTimer?.cancel();
    _handoverTimer = Timer(_handoverWindow, () {
      if (state.value != ShareState.live) return;
      if (!reconnecting.value) return;
      unawaited(_endAfterFailedReconnect());
    });
  }

  Future<void> _endAfterFailedReconnect() async {
    _handoverTimer?.cancel();
    _handoverTimer = null;
    _iceDisconnectedTimer?.cancel();
    _iceDisconnectedTimer = null;
    reconnecting.value = false;
    if (_roleIsHost) {
      lastError = 'Connection lost. Check your connection and try again.';
      state.value = ShareState.error;
      await stopShare();
    } else {
      lastError = 'Connection lost. The share ended.';
      await _cleanup();
      state.value = ShareState.ended;
      session = null;
      incomingInvite.value = null;
    }
  }

  /// Network handover watch (CallService v1.6.9): watches the
  /// network for the whole live share (started in
  /// [_setupPeerConnection], cancelled in [_cleanup] — never
  /// leaked past the share). [_lastConnectivity] is the baseline
  /// the first event is compared against, so subscribing never
  /// fires a spurious restart for the network the share already
  /// runs on. There is deliberately NO "is live" check here:
  /// joinShare starts the watch inside [_setupPeerConnection]
  /// BEFORE it sets state=live, so such a check would depend on
  /// the checkConnectivity() future landing after that line —
  /// timing luck. The live guard lives in
  /// [_onConnectivityChanged] instead (state + PC), and
  /// [_cleanup] cancels the subscription on every stop.
  Future<void> _startConnectivityWatch() async {
    await _connectivitySub?.cancel();
    _connectivitySub = null;
    try {
      _lastConnectivity = await Connectivity().checkConnectivity();
    } catch (_) {
      _lastConnectivity = const [];
    }
    _connectivitySub = Connectivity().onConnectivityChanged.listen(
      _onConnectivityChanged,
    );
  }

  static bool _sameConnectivity(
    List<ConnectivityResult> a,
    List<ConnectivityResult> b,
  ) => a.length == b.length && a.every(b.contains);

  /// A connectivity event while a share is live (v1.9.2).
  void _onConnectivityChanged(List<ConnectivityResult> results) {
    if (state.value != ShareState.live || _pc == null) return;
    if (_sameConnectivity(results, _lastConnectivity)) return;
    _lastConnectivity = results;
    final online = results.any((r) => r != ConnectivityResult.none);
    if (!online) {
      // Network gone entirely: no new TURN allocation is
      // possible yet. ICE will go disconnected; when a usable
      // network returns this fires again and the handover below
      // runs then.
      print('Buraq: share connectivity lost — waiting for a network');
      return;
    }
    print('Buraq: share network handover to $results — fresh ICE restart');
    _onNetworkHandover();
  }

  /// The network changed under a live share (v1.9.2): the local
  /// IP changed, so the old TURN allocation and the old candidate
  /// pairs are dead — only a fresh gather on the new network can
  /// re-pair. The restart spent on the OLD network must not block
  /// recovery on the new one, so the flags are reset for a FRESH
  /// restart — and the stale disconnected grace timer is
  /// cancelled so it cannot end the share inside the fresh 45 s
  /// window. The 2 s debounce is kept: a handover arriving
  /// within 2 s of the last attempt is the same failure the
  /// in-flight restart already covers.
  void _onNetworkHandover() {
    if (state.value != ShareState.live || _pc == null) return;
    final lastAttempt = _iceRestartAttemptedAt;
    if (lastAttempt != null &&
        DateTime.now().difference(lastAttempt) < const Duration(seconds: 2)) {
      return;
    }
    _iceRestartTried = false;
    _iceRestartAttemptedAt = null;
    _iceDisconnectedTimer?.cancel();
    _iceDisconnectedTimer = null;
    _iceDisconnected = false;
    unawaited(_tryIceRestartOrEnd());
  }

  /// v1.9.1 — the viewer's own published camera/mic (two-way).
  /// Captured lazily on the first toggle — a watch-only viewer is
  /// never asked for camera/mic permission. The track starts
  /// ENABLED (the user just tapped it on); later toggles only
  /// flip [MediaStreamTrack.enabled], no renegotiation. Returns
  /// false when the capture failed (denied / no camera) — the
  /// viewer stays watch-only and the toggle stays off.
  Future<bool> _captureGuestTrack({required bool video}) async {
    if (_roleIsHost || state.value != ShareState.live || _pc == null) {
      return false;
    }
    MediaStream? captured;
    try {
      captured = await navigator.mediaDevices.getUserMedia(
        video
            ? {
                'audio': false,
                'video': {
                  'facingMode': 'user',
                  'width': {'ideal': 1280},
                  'height': {'ideal': 720},
                  'frameRate': {'ideal': 24},
                },
              }
            : {'audio': true, 'video': false},
      );
    } catch (_) {
      return false;
    }
    final track = video
        ? captured.getVideoTracks().firstOrNull
        : captured.getAudioTracks().firstOrNull;
    if (track == null) {
      try {
        await captured.dispose();
      } catch (_) {}
      return false;
    }
    if (video) {
      _guestVideoStream = captured;
      guestRenderer.srcObject = captured;
    } else {
      _guestAudioStream = captured;
    }
    track.onEnded = () {
      // OS killed the guest track — mark it off, the share goes on.
      if (!_roleIsHost && state.value == ShareState.live) {
        if (video) {
          joinCameraEnabled.value = false;
        } else {
          joinMicEnabled.value = false;
        }
        _sendViewerMediaState();
      }
    };
    try {
      await _pc!.addTrack(track, captured);
    } catch (_) {
      try {
        await track.stop();
      } catch (_) {}
      return false;
    }
    // The track is new to the host — re-offer so it reaches them.
    await _renegotiateAsViewer();
    return true;
  }

  /// v1.9.1 — viewer Camera on/off (two-way). First "on"
  /// captures the camera (permission prompt then, not at join);
  /// later toggles just enable/disable the track. Tells the host
  /// the new state so the viewer PiP shows/hides.
  Future<void> toggleJoinCamera() async {
    if (_roleIsHost || state.value != ShareState.live) return;
    final turningOn = !joinCameraEnabled.value;
    if (turningOn && _guestVideoStream?.getVideoTracks().firstOrNull == null) {
      final ok = await _captureGuestTrack(video: true);
      if (!ok) return;
    }
    for (final t in _guestVideoStream?.getVideoTracks() ?? const []) {
      t.enabled = turningOn;
    }
    joinCameraEnabled.value = turningOn;
    _sendViewerMediaState();
  }

  /// v1.9.1 — viewer Mic on/off (two-way). Same shape as
  /// [toggleJoinCamera]: first "on" captures the mic, later
  /// toggles just enable/disable it. Tells the host the state.
  Future<void> toggleJoinMic() async {
    if (_roleIsHost || state.value != ShareState.live) return;
    final turningOn = !joinMicEnabled.value;
    if (turningOn && _guestAudioStream?.getAudioTracks().firstOrNull == null) {
      final ok = await _captureGuestTrack(video: false);
      if (!ok) return;
    }
    for (final t in _guestAudioStream?.getAudioTracks() ?? const []) {
      t.enabled = turningOn;
    }
    joinMicEnabled.value = turningOn;
    _sendViewerMediaState();
  }

  /// v1.9.1 — tell the host what the viewer is publishing right
  /// now (two-way). Best-effort: a lost frame just means the
  /// host's PiP lags one toggle behind.
  void _sendViewerMediaState() {
    if (_roleIsHost) return;
    _sendSignal({
      'kind': 'share-viewer-media',
      'room_id': session?.roomId ?? '',
      'camera': joinCameraEnabled.value,
      'mic': joinMicEnabled.value,
      'from': _myUsername,
    });
  }

  Future<void> switchCamera() async {
    // Screen has no camera track — nothing to switch.
    if (kind != ShareKind.camera) return;
    final tracks = _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    if (tracks.isNotEmpty) {
      try {
        await Helper.switchCamera(tracks.first);
      } catch (_) {}
    }
  }

  // -- WebRTC plumbing (same patterns as CallService) -------------------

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

  /// Capture the local screen/camera (host only) and show it in
  /// the local preview. Called by [startShare] BEFORE going live,
  /// so the preview renderer is never shown uninitialised. Safe
  /// to call twice — the second call reuses the captured stream.
  ///
  /// v1.7.9 — BOTH kinds carry a mic track, OFF by default:
  /// * Camera: one getUserMedia, video + mic together. The mic
  ///   track is disabled right after capture (mic off). If the
  ///   combined capture fails, retry video-only — a denied mic
  ///   permission must never kill a camera share; the Mic toggle
  ///   retries the mic later ([_captureMicTrack]).
  /// * Screen: getDisplayMedia (video only) + a separate mic
  ///   capture ([_captureMicTrack]). A mic failure never kills
  ///   the screen share — it just starts with no mic track, and
  ///   the Mic toggle retries.
  /// If the OS ends a mic track out from under us, the mic just
  /// goes off (flutter_webrtc 1.7.0 has no `readyState` —
  /// onEnded is the ended signal); the video share goes on.
  ///
  /// Camera cap: the old call asked for an uncapped camera
  /// (whatever the sensor offers, often 1080p+ at 30 fps) and
  /// sent it uncapped — the same uncapped-video stutter the calls
  /// fixed in v1.1.18/v1.6.11. Camera share now asks for 720p @
  /// 24 fps ideal and the sender is capped below
  /// ([_applyVideoSenderCap]). Screen capture keeps the system
  /// defaults (getDisplayMedia constraints are ignored by
  /// Android's MediaProjection anyway) and gets its sender cap
  /// instead.
  Future<void> _captureLocal() async {
    await _ensureRenderers();
    if (_localStream != null) return;
    if (kind == ShareKind.screen) {
      // Start the native foreground service FIRST — the capture
      // needs a mediaProjection service to live in (see the channel
      // helpers above). Never blocks on it: a missing channel just
      // proceeds to the system prompt.
      await _startProjectionService();
      try {
        _localStream = await navigator.mediaDevices.getDisplayMedia({
          'video': true,
          'audio': false,
        });
      } catch (e) {
        throw ShareException(
          'Screen capture was not allowed ($e). Try Camera Share instead.',
        );
      }
      // Mic is a separate capture for screen — best-effort.
      await _captureMicTrack();
    } else {
      // Camera share: start the foreground service FIRST too
      // (v1.4.14 — camera had no service, so backgrounding or a
      // Recents swipe stopped the camera at once).
      await _startShareService();
      try {
        _localStream = await navigator.mediaDevices.getUserMedia({
          'audio': true,
          'video': {
            'facingMode': 'user',
            'width': {'ideal': 1280},
            'height': {'ideal': 720},
            'frameRate': {'ideal': 24},
          },
        });
      } catch (_) {
        // Combined capture failed — most often a denied mic
        // permission. Retry video-only; the mic can be added
        // later from the Mic toggle.
        try {
          _localStream = await navigator.mediaDevices.getUserMedia({
            'audio': false,
            'video': {
              'facingMode': 'user',
              'width': {'ideal': 1280},
              'height': {'ideal': 720},
              'frameRate': {'ideal': 24},
            },
          });
        } catch (e) {
          throw ShareException(
            'Could not open the camera ($e). Check the camera permission.',
          );
        }
      }
      // Mic off by default: disable the audio track now.
      for (final track in _localStream!.getAudioTracks()) {
        track.enabled = false;
        track.onEnded = () {
          if (_roleIsHost && state.value == ShareState.live) {
            micMuted.value = true;
            micLevel.value = 0;
          }
        };
      }
    }
    localRenderer.srcObject = _localStream;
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

  /// Host capture watchdog (see [_captureWatchdog]). A muted local
  /// video track means the OS ended the capture. Camera: silently
  /// re-capture and swap the sender's track. Screen: the capture
  /// cannot come back without the system prompt, so end the share
  /// cleanly (viewers get share-bye, never a frozen frame).
  ///
  /// v1.7.9: the watchdog never fires while the host turned the
  /// camera OFF on purpose (track disabled by the toggle, not by
  /// the OS) — otherwise a deliberate camera-off would look like
  /// a dead capture and re-capture/end the share. The mic has no
  /// watchdog: a dead mic ends via the track's onEnded handler in
  /// [_captureLocal] / [_captureMicTrack] and only turns the mic
  /// off, never the share.
  ///
  /// Camera re-capture order: the old code captured the fresh
  /// stream FIRST and only stopped the old tracks after — but
  /// the camera is exclusive, so the still-held (muted) track
  /// could make the fresh getUserMedia fail with "camera busy"
  /// and the re-capture that was supposed to save the share
  /// ended it instead. The old tracks are now stopped +
  /// disposed BEFORE the fresh capture.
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
      final tracks = _localStream?.getVideoTracks() ?? const [];
      final muted = tracks.isNotEmpty && tracks.every((t) => t.muted == true);
      if (!muted) {
        _mutedPolls = 0;
        return;
      }
      _mutedPolls++;
      if (_mutedPolls < 2) return;
      _mutedPolls = 0;
      if (kind == ShareKind.camera) {
        _recapturing = true;
        try {
          final old = _localStream;
          _localStream = null;
          // Stop the old tracks FIRST — the camera is exclusive
          // and a still-held track makes the fresh capture fail.
          for (final track in old?.getTracks() ?? const []) {
            try {
              await track.stop();
            } catch (_) {}
          }
          try {
            await old?.dispose();
          } catch (_) {}
          await _captureLocal();
          final fresh = _localStream?.getVideoTracks().firstOrNull;
          if (fresh != null && _pc != null) {
            for (final sender in await _pc!.getSenders()) {
              if (sender.track?.kind == 'video') {
                try {
                  await sender.replaceTrack(fresh);
                } catch (_) {}
              }
            }
          }
          // v1.7.9: the re-capture also made a fresh (disabled)
          // mic track — if the mic was on, swap it in too and
          // enable it, so a camera recovery does not silently
          // mute the host.
          final freshAudio = _localStream?.getAudioTracks().firstOrNull;
          if (freshAudio != null && _pc != null) {
            for (final sender in await _pc!.getSenders()) {
              if (sender.track?.kind == 'audio') {
                try {
                  await sender.replaceTrack(freshAudio);
                } catch (_) {}
              }
            }
            if (!micMuted.value) freshAudio.enabled = true;
          }
        } catch (_) {
          // Re-capture failed (camera busy / gone) — end cleanly
          // rather than streaming a dead track.
          unawaited(stopShare());
        } finally {
          _recapturing = false;
        }
      } else {
        // Screen capture is gone and cannot return without the
        // system prompt — end it for everyone, cleanly.
        unawaited(stopShare());
      }
    });
  }

  Future<void> _setupPeerConnection({required bool host}) async {
    // One connection per share — a second viewer re-offers on the
    // same connection instead of capturing a second stream.
    if (_pc != null) return;
    await _ensureRenderers();
    _pc = await createPeerConnection({
      'iceServers': TurnCredentials.iceServers(),
      'iceTransportPolicy': 'all',
      'sdpSemantics': 'unified-plan',
    });
    _pc!.onIceCandidate = (candidate) {
      if (candidate.candidate == null) return;
      _sendSignal({
        'kind': 'share-ice',
        'room_id': session?.roomId ?? '',
        'candidate': candidate.toMap(),
        'from': _myUsername,
      });
    };
    _pc!.onTrack = (event) {
      // v1.7.6: a late onTrack after the share already ended used
      // to attach a dead stream to the remote renderer. Only a
      // live share may attach it. v1.7.9: BOTH tracks can arrive
      // (video + mic audio) — video goes to the remote renderer,
      // audio is kept so the viewer Mute button can disable what
      // they hear (the native WebRTC layer plays it
      // automatically). A mute tapped before the track arrived
      // is honoured.
      // v1.9.1: the same handler now serves BOTH directions —
      // viewer role: the HOST's media (as before); host role:
      // the WATCHING viewer's media coming back (two-way). The
      // host's own mic state must never mute the viewer: the
      // viewer's audio is enabled on arrival (it is silent
      // anyway while their mic is off).
      if (event.streams.isNotEmpty && state.value == ShareState.live) {
        final stream = event.streams[0];
        if (_roleIsHost) {
          if (stream.getVideoTracks().isNotEmpty) {
            viewerRenderer.srcObject = stream;
          }
          final audio = stream.getAudioTracks().firstOrNull;
          if (audio != null) {
            // Enabled on arrival — the host hears the viewer
            // whenever the viewer has their mic on. (No field
            // keeps it: nothing on the host ever toggles it.)
            audio.enabled = true;
          }
          return;
        }
        _remoteTrackSeen = true;
        _remoteTrackTimer?.cancel();
        if (stream.getVideoTracks().isNotEmpty) {
          remoteRenderer.srcObject = stream;
        }
        final audio = stream.getAudioTracks().firstOrNull;
        if (audio != null) {
          _remoteAudioTrack = audio;
          audio.enabled = !micMuted.value;
          // DIAG (mic bug, fourth round): proves the remote
          // audio track arrived and whether it is enabled.
          print(
            'Buraq: share remote audio track arrived enabled=${audio.enabled}',
          );
        }
      }
    };
    _pc!.onConnectionState = (state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _iceDisconnectedTimer?.cancel();
        _iceDisconnectedTimer = null;
        _iceDisconnected = false;
        _handoverTimer?.cancel();
        _handoverTimer = null;
        reconnecting.value = false;
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        // v1.9.2: ICE gave up — restart instead of ending (the
        // old code ended the share here, so a Wi-Fi → mobile
        // data switch killed it).
        unawaited(_tryIceRestartOrEnd());
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        // v1.9.2: the network dropped or changed — show
        // Reconnecting… and give ICE 10 s to recover on its own
        // before spending the restart.
        reconnecting.value = true;
        _iceDisconnected = true;
        _iceDisconnectedTimer?.cancel();
        _iceDisconnectedTimer = Timer(const Duration(seconds: 10), () {
          if (this.state.value == ShareState.live && _iceDisconnected) {
            unawaited(_tryIceRestartOrEnd());
          }
        });
      }
    };
    // v1.9.2 — ICE state mirrors CallService: `failed` spends
    // the restart at once; `disconnected` gets the same 10 s
    // grace; any live state cancels the timers + the banner.
    _pc!.onIceConnectionState = (state) {
      if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        _iceDisconnected = false;
        _iceDisconnectedTimer?.cancel();
        _iceDisconnectedTimer = null;
        if (this.state.value == ShareState.live) {
          unawaited(_tryIceRestartOrEnd());
        }
        return;
      }
      if (state == RTCIceConnectionState.RTCIceConnectionStateDisconnected) {
        if (this.state.value != ShareState.live) return;
        reconnecting.value = true;
        _iceDisconnected = true;
        _iceDisconnectedTimer?.cancel();
        _iceDisconnectedTimer = Timer(const Duration(seconds: 10), () {
          if (this.state.value == ShareState.live && _iceDisconnected) {
            unawaited(_tryIceRestartOrEnd());
          }
        });
        return;
      }
      _iceDisconnected = false;
      _iceDisconnectedTimer?.cancel();
      _iceDisconnectedTimer = null;
      _handoverTimer?.cancel();
      _handoverTimer = null;
      reconnecting.value = false;
    };
    _pc!.onRemoveTrack = (stream, track) {
      // v1.4.14: the host's track was removed — the video is gone
      // for good. End the viewer's screen instead of freezing it.
      if (!_roleIsHost && state.value == ShareState.live) {
        unawaited(_cleanup());
        state.value = ShareState.ended;
        session = null;
        incomingInvite.value = null;
      }
    };
    // v1.9.2 — network handover watch for the whole live share
    // (host + viewer); cancelled in [_cleanup].
    unawaited(_startConnectivityWatch());
    if (host) {
      await _captureLocal();
      // Capture BEFORE adding tracks (v1.4.12): the old order could
      // build the PC with no live track when the capture was still
      // starting — the viewer then got an offer with no video.
      if (_localStream == null) {
        throw ShareException('Could not capture the screen/camera.');
      }
      for (final track in _localStream!.getTracks()) {
        await _pc!.addTrack(track, _localStream!);
      }
      // v1.7.6: cap the video sender (same pattern as CallService
      // _applyVideoSenderCap). An uncapped screen share sends the
      // whole phone screen at whatever the encoder feels like —
      // on mobile data that is what stalled the viewer's video.
      // Screen text needs more bits than a face: 1.5 Mbps / 24 fps;
      // camera: 1.2 Mbps / 24 fps (720p ask above). Audio is
      // Opus at its default — never capped.
      unawaited(
        _applyVideoSenderCap(kind == ShareKind.screen ? 1500000 : 1200000, 24),
      );
    } else {
      unawaited(_flushPendingOffer());
    }
  }

  /// Best-effort sender cap (CallService pattern): find the video
  /// sender on the share PC and cap its bitrate + framerate,
  /// preferring framerate over resolution when squeezed. A
  /// failure here must never break the share.
  Future<void> _applyVideoSenderCap(int maxBitrate, int maxFramerate) async {
    final pc = _pc;
    if (pc == null) return;
    try {
      RTCRtpSender? sender;
      for (final s in await pc.getSenders()) {
        if (s.track?.kind == 'video') {
          sender = s;
          break;
        }
      }
      if (sender == null) return;
      final params = sender.parameters;
      final encodings = params.encodings;
      if (encodings == null || encodings.isEmpty) return;
      encodings.first.maxBitrate = maxBitrate;
      encodings.first.maxFramerate = maxFramerate;
      params.degradationPreference =
          RTCDegradationPreference.MAINTAIN_FRAMERATE;
      await sender.setParameters(params);
    } catch (_) {}
  }

  Future<void> _onSignal(Map<String, dynamic> frame) async {
    final payload = frame['payload'] as Map<String, dynamic>;
    final signalKind = payload['kind'] as String? ?? '';
    final from = payload['from'] as String? ?? '';
    final roomId = payload['room_id'] as String? ?? '';
    switch (signalKind) {
      case 'share-invite':
        if (from.isEmpty || roomId.isEmpty) return;
        // v1.7.6: parse all three kinds — the old code only knew
        // 'camera' vs 'screen', so a microphone invite showed up
        // as "sharing their screen".
        incomingInvite.value = ShareInvite(
          roomId: roomId,
          kind: shareKindFromName(payload['share_kind'] as String?),
          hostUsername: from,
        );
      case 'share-join':
        // Viewer validated the password server-side and is ready.
        if (!_roleIsHost || roomId != session?.roomId) return;
        // v1.7.6 — SECOND VIEWER: one PC serves one viewer. The
        // old code re-offered on the first viewer's live PC (see
        // _offerToViewer), so the first viewer froze until the
        // 5 s watchdog ended them. End the old viewer cleanly
        // (bye + fresh PC) BEFORE this viewer takes over.
        final previousViewer = peerUsername;
        if (previousViewer.isNotEmpty &&
            previousViewer != from &&
            _pc != null) {
          _sendSignalTo(previousViewer, {
            'kind': 'share-bye',
            'room_id': roomId,
            'from': _myUsername,
          });
          await _resetViewerConnection();
        }
        peerUsername = from;
        viewerUsername.value = from;
        await _offerToViewer();
      case 'share-offer':
        if (roomId != session?.roomId) return;
        final sdp = payload['sdp'] as Map<String, dynamic>?;
        if (sdp == null) return;
        if (_roleIsHost) {
          // v1.9.1 — two-way: a connected viewer added their
          // camera/mic mid-share and re-offered. Answer it — a
          // failed re-offer never ends the share (see
          // [_handleReoffer]). No PC yet means no viewer is
          // connected, so a stale offer is just dropped.
          if (_pc == null) return;
          await _handleReoffer(sdp);
          return;
        }
        // No PeerConnection yet (offer beat the join setup): STORE
        // it instead of dropping it — the viewer would otherwise
        // sit on a black screen with no retry (v1.4.12).
        if (_pc == null) {
          _pendingOffer = sdp;
          return;
        }
        // v1.9.2: an offer after the first answer is a re-offer
        // (host mic on late / ICE restart) — its failure must not
        // end the share (see [_handleOffer]).
        await _handleOffer(sdp, reoffer: _remoteDescriptionSet);
      case 'share-answer':
        // v1.9.1 — BOTH roles now: the host's answer to a viewer
        // re-offer lands here too (two-way), exactly like the
        // viewer's answer to the host's offer.
        if (roomId != session?.roomId) return;
        final sdp = payload['sdp'] as Map<String, dynamic>?;
        if (sdp == null || _pc == null) return;
        try {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
          _remoteDescriptionSet = true;
          await _flushPendingIce();
          // DIAG (mic bug, fourth round): direction of the
          // answer the host actually applied.
          print(
            'Buraq: share answer applied audio=${_audioDirection(sdp['sdp'] as String?)}',
          );
          // DIAG: one-shot RTP check 3 s later — proves whether
          // the host is actually sending audio bytes.
          unawaited(_logAudioRtp(outbound: true));
        } catch (e) {
          print('Buraq: share answer apply failed: $e');
        }
      case 'share-ice':
        if (roomId != session?.roomId) return;
        final candidate = payload['candidate'] as Map<String, dynamic>?;
        if (candidate == null) return;
        // Before the remote description exists addCandidate throws
        // and the candidate is lost — queue it (v1.4.12). This was
        // the main "viewer sees nothing" cause on mobile data,
        // where the TURN relay candidate arrives first.
        if (_pc == null || !_remoteDescriptionSet) {
          _pendingIce.add(candidate);
          return;
        }
        try {
          await _pc!.addCandidate(
            RTCIceCandidate(
              candidate['candidate'] as String?,
              candidate['sdpMid'] as String?,
              candidate['sdpMLineIndex'] as int?,
            ),
          );
        } catch (_) {}
      case 'share-bye':
        if (roomId != session?.roomId) return;
        // v1.7.6 — A VIEWER LEAVING MUST NOT END THE HOST'S
        // SHARE. The old code only spared the host for a BROWSER
        // viewer (v1.4.13, viewer_kind "web"): an APP viewer
        // tapping "Leave share" hit the rule below, which revoked
        // the session and ended the share for the host and every
        // other viewer — the link died although the host never
        // pressed Stop. In link mode that is plainly wrong (the
        // link is meant to outlive any one viewer), and in 1-1
        // mode the host can still press Stop. So the host now
        // frees ONLY the viewer connection for ANY viewer kind
        // and stays live; the viewer side still ends itself
        // (its own stopShare, or the rule below when it is not
        // the host).
        if (_roleIsHost) {
          await _resetViewerConnection();
          return;
        }
        // Either side ending ends the share for both. If I am the
        // host, the link must die too — revoke it server-side.
        await _cleanup();
        state.value = ShareState.ended;
        session = null;
        incomingInvite.value = null;
      case 'share-viewer-media':
        // v1.9.1 — two-way: the watching viewer turned their
        // camera/mic on or off. Host only — drives the viewer PiP
        // + mic dot on the host screen. The audio itself needs no
        // signal: a disabled track is silent on arrival.
        if (!_roleIsHost || roomId != session?.roomId) return;
        viewerVideoOn.value = payload['camera'] == true;
        viewerMicOn.value = payload['mic'] == true;
    }
  }

  /// Viewer side of an offer: set the remote description, flush
  /// any ICE queued while it was missing, then answer. Errors are
  /// surfaced (lastError + error state) instead of swallowed — the
  /// old `catch (_) {}` left the viewer on a black LIVE box.
  ///
  /// v1.9.2 — [reoffer]: a mid-share re-offer (the host turned
  /// the mic on late, or restarted ICE) failing must NOT end the
  /// share — the existing connection keeps working without the
  /// new track, and ending here would kick the viewer out for a
  /// renegotiation glitch. Only the FIRST offer failure ends it.
  Future<void> _handleOffer(
    Map<String, dynamic> sdp, {
    bool reoffer = false,
  }) async {
    if (_pc == null) {
      _pendingOffer = sdp;
      return;
    }
    try {
      await _pc!.setRemoteDescription(
        RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
      );
      _remoteDescriptionSet = true;
      await _flushPendingIce();
      // DIAG (mic bug, fourth round): direction of the offer
      // the viewer actually applied, and of the answer sent
      // back — proves whether the re-offer reached the viewer
      // with an active audio m-line.
      print(
        'Buraq: share offer applied audio=${_audioDirection(sdp['sdp'] as String?)}',
      );
      final answer = await _pc!.createAnswer();
      await _pc!.setLocalDescription(answer);
      print('Buraq: share answer sent audio=${_audioDirection(answer.sdp)}');
      _sendSignal({
        'kind': 'share-answer',
        'room_id': session?.roomId ?? '',
        'sdp': answer.toMap(),
        'from': _myUsername,
      });
      // DIAG: one-shot RTP check 3 s later — proves whether
      // audio bytes arrive at all (vs negotiation succeeding
      // but nothing playing).
      unawaited(_logAudioRtp(outbound: false));
    } catch (e) {
      if (reoffer) {
        print('Buraq: share re-offer failed ($e) — keeping the live share');
        return;
      }
      lastError = 'Could not join the share ($e). Try again.';
      await stopShare();
      // stopShare sets state=ended — put the error back after it.
      state.value = ShareState.error;
    }
  }

  /// Free ONLY the viewer PeerConnection after a viewer leaves
  /// (v1.4.13 for browser viewers, v1.7.6 for ALL viewers — an
  /// app viewer leaving no longer ends the host's share). The
  /// local capture, the live state, the session and the elapsed
  /// timer all stay: the next viewer (browser or app) re-joins
  /// the same live share and the host offers again on their
  /// share-join. Never call _cleanup here — that stops the
  /// capture and ends the share.
  Future<void> _resetViewerConnection() async {
    try {
      await _pc?.close();
    } catch (_) {}
    _pc = null;
    _pendingIce.clear();
    _remoteDescriptionSet = false;
    _pendingOffer = null;
    _remoteTrackSeen = false;
    _remoteTrackTimer?.cancel();
    // v1.9.2 — a viewer leaving must not leave a stale
    // Reconnecting… banner or a handover timer behind.
    _handoverTimer?.cancel();
    _handoverTimer = null;
    _iceDisconnectedTimer?.cancel();
    _iceDisconnectedTimer = null;
    _iceDisconnected = false;
    reconnecting.value = false;
    peerUsername = '';
    viewerUsername.value = '';
    // v1.9.1 — two-way: the viewer is gone, so their PiP + mic
    // dot go away with the connection.
    viewerRenderer.srcObject = null;
    viewerVideoOn.value = false;
    viewerMicOn.value = false;
  }

  Future<void> _revokeSession() async {
    final roomId = session?.roomId;
    if (roomId == null) return;
    try {
      await _postJson('/share/revoke', {'room_id': roomId});
    } catch (_) {}
  }

  void _sendSignal(Map<String, dynamic> payload) {
    if (peerUsername.isEmpty) return;
    ChatService.instance.sendSignal(toUsername: peerUsername, payload: payload);
  }

  /// v1.7.6: send a signal to someone who is NOT the current
  /// [peerUsername] — the second-viewer handover byes the
  /// previous viewer after [peerUsername] was already overwritten
  /// (or before it is set). [_sendSignal] cannot address them.
  void _sendSignalTo(String toUsername, Map<String, dynamic> payload) {
    if (toUsername.isEmpty) return;
    ChatService.instance.sendSignal(toUsername: toUsername, payload: payload);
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
    // v1.9.2 — reconnect machinery stops with the share.
    await _connectivitySub?.cancel();
    _connectivitySub = null;
    _handoverTimer?.cancel();
    _handoverTimer = null;
    _iceDisconnectedTimer?.cancel();
    _iceDisconnectedTimer = null;
    _iceDisconnected = false;
    reconnecting.value = false;
    _pendingIce.clear();
    _remoteDescriptionSet = false;
    _pendingOffer = null;
    _remoteTrackSeen = false;
    // v1.7.6: the mic level meter stops with the share — a
    // leaked AudioRecord would keep the mic open (and the
    // privacy dot lit) after the share ended.
    // v1.7.8: bounded — a stuck recorder cancel must never
    // hold Stop up (same instant-stop rule as the revoke).
    try {
      await _stopMicLevel().timeout(const Duration(seconds: 2));
    } catch (_) {}
    _remoteAudioTrack = null;
    // v1.9.1 — two-way: stop the viewer's published tracks and
    // clear both PiP renderers + all viewer state.
    for (final track in <MediaStreamTrack>[
      ...?_guestVideoStream?.getTracks(),
      ...?_guestAudioStream?.getTracks(),
    ]) {
      try {
        await track.stop();
      } catch (_) {}
    }
    try {
      await _guestVideoStream?.dispose();
    } catch (_) {}
    try {
      await _guestAudioStream?.dispose();
    } catch (_) {}
    _guestVideoStream = null;
    _guestAudioStream = null;
    viewerRenderer.srcObject = null;
    guestRenderer.srcObject = null;
    joinCameraEnabled.value = false;
    joinMicEnabled.value = false;
    viewerVideoOn.value = false;
    viewerMicOn.value = false;
    micMuted.value = true;
    cameraEnabled.value = true;
    viewerUsername.value = '';
    // v1.9.5 — DISPOSE, not just close (same as CallService):
    // flutter_webrtc only restores MODE_NORMAL in
    // peerConnectionDispose, when the last observer is removed.
    // close() alone left the phone in call mode after the first
    // share, so later voice messages played through the earpiece
    // instead of the headphones / loudspeaker.
    try {
      await _pc?.close();
    } catch (_) {}
    try {
      await _pc?.dispose();
    } catch (_) {}
    _pc = null;
    for (final track in _localStream?.getTracks() ?? <MediaStreamTrack>[]) {
      try {
        await track.stop();
      } catch (_) {}
    }
    try {
      await _localStream?.dispose();
    } catch (_) {}
    _localStream = null;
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
