import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../config/api_config.dart';
import 'auth_service.dart';
import 'chat_service.dart';

enum ShareKind { screen, camera }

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

/// Screen Share + Camera Share from inside an inbox, WITHOUT a call.
///
/// Real WebRTC, video-only — NO audio track, NO mic permission, ever.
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
class ShareService {
  ShareService._();
  static final ShareService instance = ShareService._();

  static const _stun = 'stun:stun.l.google.com:19302';

  /// ICE servers: Google STUN first, then the free OpenRelay TURN
  /// (public demo credentials) for symmetric NAT / mobile data.
  static const _iceServers = <Map<String, dynamic>>[
    {'urls': _stun},
    {
      'urls': 'turn:openrelay.metered.ca:80',
      'username': 'openrelayproject',
      'credential': 'openrelayproject',
    },
    {
      'urls': 'turn:openrelay.metered.ca:443',
      'username': 'openrelayproject',
      'credential': 'openrelayproject',
    },
    {
      'urls': 'turns:openrelay.metered.ca:443',
      'username': 'openrelayproject',
      'credential': 'openrelayproject',
    },
    // TCP TURN (v1.4.12): mobile carriers often block TURN UDP, so
    // a UDP-only share connected on Wi-Fi and never on mobile data
    // — the same fix CallService got in v1.1.30, which share never
    // received. TCP on 80/443 looks like ordinary web traffic.
    {
      'urls': 'turn:openrelay.metered.ca:80?transport=tcp',
      'username': 'openrelayproject',
      'credential': 'openrelayproject',
    },
    {
      'urls': 'turn:openrelay.metered.ca:443?transport=tcp',
      'username': 'openrelayproject',
      'credential': 'openrelayproject',
    },
  ];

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

  /// Set when a `share-invite` arrives from a peer. Cleared when the
  /// viewer joins, declines, or the share ends. (Home can watch this
  /// to show an incoming-share banner — not wired yet.)
  final ValueNotifier<ShareInvite?> incomingInvite =
      ValueNotifier<ShareInvite?>(null);

  final RTCVideoRenderer localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer remoteRenderer = RTCVideoRenderer();

  ShareSession? session;
  ShareKind? kind;
  String peerUsername = '';
  String peerDisplayName = '';
  bool get isHost => session != null && _roleIsHost;
  bool _roleIsHost = false;
  String lastError = '';

  RTCPeerConnection? _pc;
  MediaStream? _localStream;
  StreamSubscription<Map<String, dynamic>>? _signalSub;
  Timer? _elapsedTimer;
  bool _renderersReady = false;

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

  /// v1.4.14 — dead-connection watchdog (viewer side): once the
  /// remote track arrived, the old onConnectionState only reacted
  /// to `failed`, so a host that vanished (swiped away, network
  /// drop) left the viewer on a frozen frame — the PC sat in
  /// `disconnected` forever. Now `disconnected` gets a 5 s grace
  /// (a brief blip recovers), then the share ends; `failed` ends
  /// at once. The timer is cancelled on `connected` and in
  /// _cleanup.
  Timer? _connectionWatchdog;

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
  /// signal) but no video track ever arrives = a black LIVE box.
  /// After 25 s, say so plainly instead of leaving the black box.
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
    state.value = ShareState.starting;
    try {
      final created = await _createSession(peerUsername ?? '', kind);
      session = created;
      // Capture now — throws ShareException on denial, before any
      // video view is shown. The PeerConnection itself is still
      // only built when a viewer joins (see _offerToViewer), so no
      // ICE candidate is ever sent into the void.
      await _captureLocal();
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
  Future<void> _offerToViewer() async {
    if (session == null || kind == null || state.value != ShareState.live) {
      return;
    }
    try {
      await _setupPeerConnection(host: true);
      final offer = await _pc!.createOffer();
      await _pc!.setLocalDescription(offer);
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
      kind = data['kind'] == 'camera' ? ShareKind.camera : ShareKind.screen;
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
  /// v1.4.14: the bye is sent, then we WAIT ~350 ms before the
  /// revoke — the old code fired the (async, unawaited) signal and
  /// revoked + cleaned up in the same breath, so the bye frame
  /// could still be sitting in the socket's send queue when the
  /// session died. The server (v0.6.6) also pushes share-bye on
  /// revoke now, so even a lost bye still ends the viewers — this
  /// delay is the belt to that brace.
  Future<void> stopShare() async {
    final wasLive =
        state.value == ShareState.live || state.value == ShareState.starting;
    final roomId = session?.roomId;
    var byeSent = false;
    if (wasLive && peerUsername.isNotEmpty) {
      _sendSignal({
        'kind': 'share-bye',
        'room_id': roomId ?? '',
        'from': _myUsername,
      });
      byeSent = true;
    }
    if (byeSent && _roleIsHost) {
      await Future.delayed(const Duration(milliseconds: 350));
    }
    if (_roleIsHost && roomId != null) {
      try {
        await _postJson('/share/revoke', {'room_id': roomId});
      } catch (_) {
        // Link expiry (1h) kills it anyway; never block stopping.
      }
    }
    await _cleanup();
    // The foreground service (screen share only) goes away with
    // the share — _cleanup already stops it; this is the same call
    // again for the stop path, and it is idempotent.
    await _stopShareService();
    state.value = ShareState.ended;
    session = null;
    peerUsername = '';
    peerDisplayName = '';
    incomingInvite.value = null;
    unawaited(_clearPersistedShare());
  }

  /// Back to idle after the ended screen has been shown.
  void reset() {
    if (state.value == ShareState.ended || state.value == ShareState.error) {
      state.value = ShareState.idle;
      lastError = '';
      elapsed.value = Duration.zero;
    }
  }

  Future<void> switchCamera() async {
    final tracks = _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    if (tracks.isNotEmpty) {
      try {
        await Helper.switchCamera(tracks.first);
      } catch (_) {}
    }
  }

  // -- WebRTC plumbing (same patterns as CallService) -------------------

  Future<void> _ensureRenderers() async {
    if (!_renderersReady) {
      await localRenderer.initialize();
      await remoteRenderer.initialize();
      _renderersReady = true;
    }
  }

  /// Capture the local screen/camera (host only) and show it in the
  /// local preview. Called by [startShare] BEFORE going live, so
  /// the preview renderer is never shown uninitialised. Safe to
  /// call twice — the second call reuses the captured stream.
  Future<void> _captureLocal() async {
    await _ensureRenderers();
    if (_localStream != null) return;
    // VIDEO ONLY — no audio track, no mic permission, ever.
    // Screen: Android shows the system MediaProjection prompt every
    // time (system rule, cannot be bypassed). Camera: camera
    // permission only.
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
    } else {
      // Camera share: start the foreground service FIRST too
      // (v1.4.14 — camera had no service, so backgrounding or a
      // Recents swipe stopped the camera at once).
      await _startShareService();
      try {
        _localStream = await navigator.mediaDevices.getUserMedia({
          'audio': false,
          'video': {'facingMode': 'user'},
        });
      } catch (e) {
        throw ShareException(
          'Could not open the camera ($e). Check the camera permission.',
        );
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
  void _armCaptureWatchdog() {
    _captureWatchdog?.cancel();
    _mutedPolls = 0;
    _captureWatchdog = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!_roleIsHost || state.value != ShareState.live || _recapturing) {
        return;
      }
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
          for (final track in old?.getTracks() ?? const []) {
            try {
              await track.stop();
            } catch (_) {}
          }
          try {
            await old?.dispose();
          } catch (_) {}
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
      'iceServers': _iceServers,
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
      if (event.streams.isNotEmpty) {
        // The remote track actually arrived — the viewer genuinely
        // sees the screen/camera now. Attach it to the (already
        // initialised) remote renderer.
        _remoteTrackSeen = true;
        _remoteTrackTimer?.cancel();
        remoteRenderer.srcObject = event.streams[0];
      }
    };
    _pc!.onConnectionState = (state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        lastError =
            'Connection failed. Check your connection and '
            'try again.';
        this.state.value = ShareState.error;
        unawaited(stopShare());
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        // v1.4.14: the host vanished (swiped away / network drop)
        // — the old code ignored `disconnected` entirely, so the
        // viewer froze on the last frame. 5 s grace for a blip,
        // then the share is over (viewers: ended, not error —
        // the host simply stopped; host: error, it was not us).
        _connectionWatchdog?.cancel();
        _connectionWatchdog = Timer(const Duration(seconds: 5), () async {
          if (this.state.value != ShareState.live) return;
          if (_roleIsHost) {
            lastError = 'Connection to the viewer was lost.';
            this.state.value = ShareState.error;
            await stopShare();
          } else {
            await _cleanup();
            this.state.value = ShareState.ended;
            session = null;
            incomingInvite.value = null;
          }
        });
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _connectionWatchdog?.cancel();
      }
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
    } else {
      unawaited(_flushPendingOffer());
    }
  }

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
          kind: payload['share_kind'] == 'camera'
              ? ShareKind.camera
              : ShareKind.screen,
          hostUsername: from,
        );
      case 'share-join':
        // Viewer validated the password server-side and is ready.
        if (!_roleIsHost || roomId != session?.roomId) return;
        peerUsername = from;
        await _offerToViewer();
      case 'share-offer':
        if (_roleIsHost || roomId != session?.roomId) return;
        final sdp = payload['sdp'] as Map<String, dynamic>?;
        if (sdp == null) return;
        // No PeerConnection yet (offer beat the join setup): STORE
        // it instead of dropping it — the viewer would otherwise
        // sit on a black screen with no retry (v1.4.12).
        if (_pc == null) {
          _pendingOffer = sdp;
          return;
        }
        await _handleOffer(sdp);
      case 'share-answer':
        if (!_roleIsHost || roomId != session?.roomId) return;
        final sdp = payload['sdp'] as Map<String, dynamic>?;
        if (sdp == null || _pc == null) return;
        try {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
          _remoteDescriptionSet = true;
          await _flushPendingIce();
        } catch (_) {}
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
        // A BROWSER viewer closed their tab (v1.4.13, viewer_kind
        // "web", sent by the server when the /share/ws socket
        // closes): free the PeerConnection so the NEXT viewer can
        // join, but do NOT revoke the session and do NOT end the
        // share — the link stays live until the host presses Stop.
        // An app viewer leaving still ends the share (old rule
        // below).
        if (payload['viewer_kind'] == 'web') {
          if (_roleIsHost) await _resetViewerConnection();
          return;
        }
        // Either side ending ends the share for both. If I am the
        // host, the link must die too — revoke it server-side.
        if (_roleIsHost) {
          unawaited(_revokeSession());
        }
        await _cleanup();
        state.value = ShareState.ended;
        session = null;
        incomingInvite.value = null;
    }
  }

  /// Viewer side of an offer: set the remote description, flush
  /// any ICE queued while it was missing, then answer. Errors are
  /// surfaced (lastError + error state) instead of swallowed — the
  /// old `catch (_) {}` left the viewer on a black LIVE box.
  Future<void> _handleOffer(Map<String, dynamic> sdp) async {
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
      final answer = await _pc!.createAnswer();
      await _pc!.setLocalDescription(answer);
      _sendSignal({
        'kind': 'share-answer',
        'room_id': session?.roomId ?? '',
        'sdp': answer.toMap(),
        'from': _myUsername,
      });
    } catch (e) {
      lastError = 'Could not join the share ($e). Try again.';
      await stopShare();
      // stopShare sets state=ended — put the error back after it.
      state.value = ShareState.error;
    }
  }

  /// Free ONLY the viewer PeerConnection after a browser viewer
  /// leaves (v1.4.13). The local capture, the live state, the
  /// session and the elapsed timer all stay: the next viewer
  /// (browser or app) re-joins the same live share and the host
  /// offers again on their share-join. Never call _cleanup here —
  /// that stops the capture and ends the share.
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
    peerUsername = '';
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
    _connectionWatchdog?.cancel();
    _captureWatchdog?.cancel();
    _pendingIce.clear();
    _remoteDescriptionSet = false;
    _pendingOffer = null;
    _remoteTrackSeen = false;
    try {
      await _pc?.close();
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
