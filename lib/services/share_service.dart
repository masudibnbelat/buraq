import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;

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
  ];

  /// Link format the viewer pastes back into the app. `buraq://`
  /// is our own scheme (no web page exists for it); the app parses
  /// it, it is never opened in a browser.
  static String shareLink(String roomId, String password) =>
      'buraq://share/$roomId?pwd=$password';

  /// Parses a pasted link. Returns (roomId, password), or null when
  /// the text is not a share link.
  static (String, String)? parseShareLink(String text) {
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

  /// True once both video renderers are initialised. ShareScreen
  /// only builds an RTCVideoView when this is true — showing one
  /// earlier (uninitialised renderer) crashed/closed the app.
  bool get renderersReady => _renderersReady;

  String get _myUsername => AuthService.instance.username ?? '';
  String? get _token => AuthService.instance.token;

  /// Native MediaProjection foreground service (MainActivity,
  /// channel "burak/share"). Started BEFORE getDisplayMedia for
  /// screen share only — Android 14+ refuses the capture without a
  /// mediaProjection foreground service, and on Android 12/13 the
  /// capture dies when the app leaves the foreground. Both calls
  /// are best-effort and never throw: an old build without the
  /// channel must not block the capture, which reports its own
  /// error. Camera share never starts the service.
  static const _shareChannel = MethodChannel('burak/share');

  Future<void> _startProjectionService() async {
    try {
      await _shareChannel.invokeMethod<bool>('startProjectionService');
    } catch (_) {}
  }

  Future<void> _stopProjectionService() async {
    try {
      await _shareChannel.invokeMethod<bool>('stopProjectionService');
    } catch (_) {}
  }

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
  Future<void> stopShare() async {
    final wasLive =
        state.value == ShareState.live || state.value == ShareState.starting;
    final roomId = session?.roomId;
    if (wasLive && peerUsername.isNotEmpty) {
      _sendSignal({
        'kind': 'share-bye',
        'room_id': roomId ?? '',
        'from': _myUsername,
      });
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
    await _stopProjectionService();
    state.value = ShareState.ended;
    session = null;
    peerUsername = '';
    peerDisplayName = '';
    incomingInvite.value = null;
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

  Future<void> _setupPeerConnection({required bool host}) async {
    // One connection per share — a second viewer re-offers on the
    // same connection instead of capturing a second stream.
    if (_pc != null) return;
    await _ensureRenderers();
    _pc = await createPeerConnection({'iceServers': _iceServers});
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
      }
    };
    if (host) {
      await _captureLocal();
      for (final track in _localStream!.getTracks()) {
        await _pc!.addTrack(track, _localStream!);
      }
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
        if (sdp == null || _pc == null) return;
        try {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
          final answer = await _pc!.createAnswer();
          await _pc!.setLocalDescription(answer);
          _sendSignal({
            'kind': 'share-answer',
            'room_id': roomId,
            'sdp': answer.toMap(),
            'from': _myUsername,
          });
        } catch (_) {}
      case 'share-answer':
        if (!_roleIsHost || roomId != session?.roomId) return;
        final sdp = payload['sdp'] as Map<String, dynamic>?;
        if (sdp == null || _pc == null) return;
        try {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
        } catch (_) {}
      case 'share-ice':
        if (roomId != session?.roomId) return;
        final candidate = payload['candidate'] as Map<String, dynamic>?;
        if (candidate == null || _pc == null) return;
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
