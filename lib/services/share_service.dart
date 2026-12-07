import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../config/api_config.dart';
import 'auth_service.dart';
import 'chat_service.dart';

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
/// v2.8.0 — the engine is Tabut's own CalNyx-style relay now, NOT
/// LiveKit Cloud. LiveKit's free tier capped share minutes and
/// participants; the relay has no such limit because it runs on
/// Tabut's own server. The trade-off is honest: JPEG frames at a
/// few fps with ~1–2 s latency instead of smooth WebRTC video.
///
/// Flow:
///  1. Host creates a server session (POST /share/create) — the
///     server mints a room id + password, valid until the host
///     stops, WHO may join (the chat peer). The host also sends a
///     `share-invite` signal so the peer's app can show a banner.
///  2. Host and viewer each open a WebSocket to /relay/share and
///     prove the share password (host: `host`, viewer: `join`).
///     The server checks the password hash + the invited peer,
///     exactly like /share/join, then answers `ready`.
///  3. Native Kotlin capture (channel `tabut/relay`) produces
///     JPEG video frames and PCM16LE 16 kHz mic chunks. Every
///     frame is AES-256-GCM encrypted HERE, in Dart, with a key
///     derived from the share password (HKDF-SHA256, salt =
///     room id, info `tabut-relay-v1`) — the relay server only
///     forwards ciphertext and never sees the key. Host frames
///     go to viewers; a viewer's own camera/mic frames go to the
///     host only (two-way, like before).
///  4. Stop (either side) closes the socket and stops capture;
///     the host revokes the session server-side
///     (POST /share/revoke) — the link dies at once. The server
///     also pushes `share-bye` on revoke and `ended` on the
///     relay socket, so a viewer always ends cleanly.
///
/// Calls stay peer-to-peer (CallService) — only the share moved.
/// The browser viewer page speaks the same relay protocol and
/// decrypts with the same key from the link password.
///
/// One share at a time. Singleton, like CallService.
///
/// Mic semantics are unchanged from the LiveKit era: the host
/// mic is an opt-in toggle (OFF by default), the viewer joins
/// HEARING the host (micMuted=false on join) and can mute what
/// they hear, and the viewer's own camera/mic publish back only
/// when toggled on (lazy capture — a watch-only viewer is never
/// asked for camera/mic permission).
class ShareService {
  ShareService._();
  static final ShareService instance = ShareService._();

  /// Link format (v1.4.13): a plain https link to the server's
  /// browser viewer page — paste it into ANY browser (Chrome on a
  /// phone or desktop) and it plays the live share, no Buraq app
  /// needed. The old `buraq://share/…` link only worked inside the
  /// app. The 8-char password in the URL is the only credential —
  /// and it is also the E2EE key material, so the browser viewer
  /// decrypts with the same password.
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

  /// Host microphone level, 0.0 (silent) … 1.0 (loud), fed by
  /// the native capture's `micLevel` events while the mic is on.
  /// The host screen draws its level bars from this.
  final ValueNotifier<double> micLevel = ValueNotifier(0);

  /// Microphone MUTE (host + viewer). The host mutes what they
  /// SEND (native mic capture off — the viewer hears silence,
  /// the level meter falls to zero); the viewer mutes what they
  /// HEAR (incoming audio frames are dropped and playback is
  /// flushed — the host keeps sharing, only this phone goes
  /// quiet). One notifier drives both screens' Mute/Unmute
  /// button. Toggled by [toggleMicMute]; cleared in [_cleanup]
  /// / [reset]. Starts true (host mic off) and is set false on
  /// join (viewer hears).
  final ValueNotifier<bool> micMuted = ValueNotifier(true);

  /// CAMERA on/off (host, camera shares only). True = the camera
  /// is sending; false = the host turned the camera off (native
  /// capture stopped, audio keeps flowing — the share becomes
  /// audio-only until they turn it back on). Toggled by
  /// [toggleCamera]; cleared in [_cleanup] / [reset]. The
  /// capture watchdog never fires while this is false.
  final ValueNotifier<bool> cameraEnabled = ValueNotifier(true);

  /// The VIEWER's own published camera/mic (two-way): off by
  /// default, like the host mic — the viewer turns them on when
  /// they want to be seen/heard. Toggled by [toggleJoinCamera]
  /// / [toggleJoinMic]; cleared in [_cleanup] / [reset]. The
  /// host learns the state from relay `peer-media` frames
  /// ([viewerVideoOn]/[viewerMicOn]).
  final ValueNotifier<bool> joinCameraEnabled = ValueNotifier(false);
  final ValueNotifier<bool> joinMicEnabled = ValueNotifier(false);

  /// HOST side: what the watching viewer is publishing right
  /// now (from relay `peer-media` frames). The host screen
  /// shows the viewer PiP while [viewerVideoOn] is true and a
  /// mic dot while [viewerMicOn] is true. Cleared when the
  /// viewer leaves and in [_cleanup].
  final ValueNotifier<bool> viewerVideoOn = ValueNotifier(false);
  final ValueNotifier<bool> viewerMicOn = ValueNotifier(false);

  /// The app viewer currently watching (host side, '' = no app
  /// viewer). Set on relay `peer-joined`, cleared on
  /// `peer-left`. The host screen animates a "viewer joined /
  /// left" chip from this.
  final ValueNotifier<String> viewerUsername = ValueNotifier('');

  /// Viewer counts (host side, v2.8.1): [viewerCount] is
  /// everyone watching (app + browser), [webViewerCount] is
  /// browser-link viewers only (e.g. a PC preview). Set from
  /// relay `viewers` frames. Before this, browser viewers were
  /// invisible here, so the host screen kept saying "Waiting
  /// for a viewer…" while a PC was already watching.
  final ValueNotifier<int> viewerCount = ValueNotifier(0);
  final ValueNotifier<int> webViewerCount = ValueNotifier(0);

  /// Set when a `share-invite` arrives from a peer. Cleared when
  /// the viewer joins, declines, or the share ends. Home watches
  /// this to show an incoming-share banner.
  final ValueNotifier<ShareInvite?> incomingInvite =
      ValueNotifier<ShareInvite?>(null);

  /// Latest JPEG frames for the UI (v2.8.0 relay — these replace
  /// the old RTCVideoRenderers). [localFrame] is my own capture
  /// (host preview; also mirrors the viewer's self preview),
  /// [remoteFrame] is the host's video on the viewer,
  /// [viewerFrame] is the viewer's camera on the host (PiP),
  /// [guestFrame] is the viewer's own camera (self PiP). Null =
  /// nothing to show yet; the UI draws its placeholder.
  final ValueNotifier<Uint8List?> localFrame = ValueNotifier(null);
  final ValueNotifier<Uint8List?> remoteFrame = ValueNotifier(null);
  final ValueNotifier<Uint8List?> viewerFrame = ValueNotifier(null);
  final ValueNotifier<Uint8List?> guestFrame = ValueNotifier(null);

  ShareSession? session;
  ShareKind? kind;
  String peerUsername = '';
  String peerDisplayName = '';
  bool get isHost => session != null && _roleIsHost;
  bool _roleIsHost = false;
  String lastError = '';

  /// The host's username in THIS share (from /share/join or the
  /// relay `ready` frame). Host side: my own username.
  String _hostUsername = '';

  /// True while the relay socket dropped and a reconnect is in
  /// flight — drives the "Reconnecting…" UI.
  final ValueNotifier<bool> reconnecting = ValueNotifier(false);

  StreamSubscription<Map<String, dynamic>>? _signalSub;
  Timer? _elapsedTimer;

  /// Both kinds carry mic audio (screen + camera), off by
  /// default. Kept for compatibility with older UI checks.
  bool get hasAudio => kind == ShareKind.camera || kind == ShareKind.screen;

  /// [stopShare] dedupe: Stop can be tapped twice, and a relay
  /// `ended` + a share-bye can both fire at once. A second call
  /// just awaits the first one.
  Future<void>? _stopInFlight;

  /// Viewer-side watchdog: joining "succeeds" (server session +
  /// relay ready) but no host video frame ever arrives = a
  /// black LIVE box. After 25 s, say so plainly instead.
  Timer? _remoteTrackTimer;
  bool _remoteTrackSeen = false;

  /// Host capture watchdog: no local video frame for ~6 s while
  /// live means the OS killed the capture (the user stopped it
  /// from the system UI, or the activity died). Camera
  /// re-captures silently (twice, then gives up); screen ends
  /// the share cleanly (viewers see "Share ended" instead of a
  /// frozen frame). Never fires while stopping, and never while
  /// the host turned the camera OFF on purpose.
  Timer? _captureWatchdog;
  DateTime? _lastLocalFrameAt;
  int _recaptureAttempts = 0;
  bool _recapturing = false;

  /// A live HOST share, persisted so a relaunch can tell the
  /// user their share died with the app (the capture itself
  /// cannot be re-created without the user — screen share needs
  /// the system prompt again). Cleared on every real stop.
  static const _persistedShareKey = 'active_share_v1';

  /// Frame notifiers need no initialisation, so this is always
  /// true. Kept so older UI gating keeps compiling/working.
  bool get renderersReady => true;

  /// True once a remote video frame was decrypted (viewer
  /// side). ShareScreen's "Connecting…" state reads this.
  bool get remoteTrackSeen => _remoteTrackSeen;

  String get _myUsername => AuthService.instance.username ?? '';
  String? get _token => AuthService.instance.token;

  /// Legacy native share channel (MainActivity, "burak/share").
  /// v2.8.0 uses it only for the CAMERA permission request and
  /// for stopping the legacy foreground service in cleanup —
  /// the relay capture runs in RelayCaptureService, its own
  /// foreground service (see [_relayChannel]). All calls are
  /// best-effort and never throw.
  static const _shareChannel = MethodChannel('burak/share');

  /// Native relay capture (v2.8.0): JPEG video + PCM mic in,
  /// PCM playback out. See the Kotlin side for the contract:
  /// startScreen/startCamera/stopScreen/stopCamera/switchCamera/
  /// setMicEnabled/playAudio/stopAudio/stopAll.
  static const _relayChannel = MethodChannel('tabut/relay');
  static const _relayFrames = EventChannel('tabut/relay_frames');

  /// CAMERA permission before a camera share (native
  /// "burak/share" requestCameraPermission). The dialog lands
  /// BEFORE any session or socket work. Already granted answers
  /// at once. A channel error proceeds (true): the native
  /// capture reports its own denial, so a missing channel must
  /// never block camera share outright.
  Future<bool> _requestCameraPermission() async {
    try {
      final ok = await _shareChannel
          .invokeMethod<bool>('requestCameraPermission')
          .timeout(const Duration(seconds: 60), onTimeout: () => true);
      return ok == true;
    } catch (_) {
      return true;
    }
  }

  /// RECORD_AUDIO permission before the native mic capture
  /// starts (v2.8.0 — the relay's AudioRecord needs the grant
  /// first, or setMicEnabled fails). Uses the `record`
  /// package's hasPermission, the same pattern VoiceService
  /// uses for voice messages: it answers at once when already
  /// granted and shows the system dialog otherwise. The mic is
  /// off by default, so this prompt lands on the first Mic-on
  /// toggle, never at share start. A failure here is a denial
  /// (false) — the toggle reports it and the share continues
  /// without audio.
  Future<bool> _requestMicPermission() async {
    final recorder = AudioRecorder();
    try {
      return await recorder.hasPermission();
    } catch (_) {
      return false;
    } finally {
      try {
        await recorder.dispose();
      } catch (_) {}
    }
  }

  Future<void> _stopShareService() async {
    try {
      await _shareChannel.invokeMethod<bool>('stopShareService');
    } catch (_) {}
  }

  void ensureListening() {
    _signalSub ??= ChatService.instance.signals.listen(_onSignal);
  }

  // -- relay crypto ---------------------------------------------------

  // Same primitives as E2eeService (package:cryptography):
  // HKDF-SHA256 with a 32-byte output, AES-256-GCM with a
  // 12-byte random nonce and a 16-byte tag.
  static final _aesGcm = AesGcm.with256bits();
  static final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);

  /// The per-share media key. Derived from the share password
  /// only — never sent anywhere. In HKDF terms the room id is
  /// the salt (the cryptography package calls it `nonce`).
  SecretKey? _mediaKey;

  /// Separate sequence counters for video and audio (per
  /// sender). The seq rides in the frame header and in the
  /// AES-GCM AAD, so a frame cannot be replayed as another
  /// kind or position.
  int _videoSeq = 0;
  int _audioSeq = 0;

  Future<void> _deriveMediaKey(String roomId, String password) async {
    _mediaKey = await _hkdf.deriveKey(
      secretKey: SecretKey(utf8.encode(password)),
      nonce: utf8.encode(roomId),
      info: utf8.encode('tabut-relay-v1'),
    );
    _videoSeq = 0;
    _audioSeq = 0;
  }

  List<int> _aad(String roomId, int kindByte, int seq) =>
      utf8.encode('$roomId|$kindByte|$seq');

  /// Encrypt one media payload into a relay binary frame:
  /// [kind u8][seq u32 BE][nonce 12][ciphertext+tag].
  /// kind 1 = video JPEG, 2 = audio PCM16LE.
  Future<Uint8List?> _encryptFrame(int kindByte, List<int> payload) async {
    final key = _mediaKey;
    final roomId = session?.roomId;
    if (key == null || roomId == null) return null;
    final seq = kindByte == 1 ? _videoSeq++ : _audioSeq++;
    final box = await _aesGcm.encrypt(
      payload,
      secretKey: key,
      aad: _aad(roomId, kindByte, seq),
    );
    final seqBytes = ByteData(4)..setUint32(0, seq, Endian.big);
    final out = BytesBuilder(copy: false)
      ..addByte(kindByte)
      ..add(seqBytes.buffer.asUint8List())
      ..add(box.nonce)
      ..add(box.cipherText)
      ..add(box.mac.bytes);
    return out.toBytes();
  }

  /// Decrypt one relay frame body (without the server's role
  /// byte). Returns (kindByte, plaintext), or null when the
  /// frame is malformed or fails authentication — a bad frame
  /// is dropped silently, never fatal.
  Future<(int, Uint8List)?> _decryptFrame(Uint8List frame) async {
    final key = _mediaKey;
    final roomId = session?.roomId;
    if (key == null || roomId == null) return null;
    // kind(1) + seq(4) + nonce(12) + tag(16) minimum.
    if (frame.length < 1 + 4 + 12 + 16) return null;
    final kindByte = frame[0];
    if (kindByte != 1 && kindByte != 2) return null;
    final seq = ByteData.sublistView(frame, 1, 5).getUint32(0, Endian.big);
    final nonce = frame.sublist(5, 17);
    final cipherText = frame.sublist(17, frame.length - 16);
    final mac = frame.sublist(frame.length - 16);
    try {
      final clear = await _aesGcm.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: Mac(mac)),
        secretKey: key,
        aad: _aad(roomId, kindByte, seq),
      );
      return (kindByte, Uint8List.fromList(clear));
    } catch (_) {
      return null;
    }
  }

  // -- relay socket ---------------------------------------------------

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _wsSub;
  StreamSubscription<dynamic>? _frameSub;
  Completer<void>? _readyCompleter;
  bool _wsReady = false;
  bool _stopping = false;
  bool _reconnectInFlight = false;
  String? _relayServerError;
  String _relayRoomId = '';
  String _relayPassword = '';
  bool _videoSendBusy = false;
  bool _viewerServiceStarted = false;
  String _facing = 'front';

  String get _relayUrl {
    final token = _token ?? '';
    return '${ApiConfig.wsBaseUrl}/relay/share'
        '?token=${Uri.encodeComponent(token)}';
  }

  /// Open the relay socket and prove the share password. On
  /// success the server has answered `ready` and [_wsReady] is
  /// true. Throws [ShareException] with the server's message on
  /// an `error` frame, or a plain connect message otherwise.
  Future<void> _connectRelay({
    required bool host,
    Duration readyTimeout = const Duration(seconds: 75),
  }) async {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw ShareException('Log in first.');
    }
    _relayServerError = null;
    _wsReady = false;
    final ready = Completer<void>();
    _readyCompleter = ready;
    final channel = WebSocketChannel.connect(Uri.parse(_relayUrl));
    _channel = channel;
    _wsSub = channel.stream.listen(
      _onWsData,
      onError: _onWsError,
      onDone: _onWsDone,
    );
    try {
      await channel.ready.timeout(
        readyTimeout,
        onTimeout: () => throw ShareException(
          'Could not connect to the share. Try again.',
        ),
      );
      channel.sink.add(
        jsonEncode({
          'type': host ? 'host' : 'join',
          'room_id': _relayRoomId,
          'password': _relayPassword,
        }),
      );
      await ready.future.timeout(
        readyTimeout,
        onTimeout: () => throw ShareException(
          'Could not connect to the share. Try again.',
        ),
      );
    } catch (e) {
      _wsReady = false;
      if (e is ShareException) rethrow;
      throw ShareException('Could not connect to the share. Try again.');
    }
    _wsReady = true;
    print('Tabut share: relay ready host=$host room=$_relayRoomId');
  }

  void _sendJson(Map<String, dynamic> msg) {
    if (!_wsReady) return;
    try {
      _channel?.sink.add(jsonEncode(msg));
    } catch (_) {}
  }

  /// Tell the relay (and through it, the other side) what I am
  /// publishing right now. Sent after `ready` and on every
  /// toggle.
  void _sendMediaState() {
    if (_roleIsHost) {
      _sendJson({
        'type': 'media-state',
        'video': kind == ShareKind.screen || cameraEnabled.value,
        'mic': !micMuted.value,
      });
    } else {
      _sendJson({
        'type': 'media-state',
        'video': joinCameraEnabled.value,
        'mic': joinMicEnabled.value,
      });
    }
  }

  void _onWsData(dynamic data) {
    if (data is String) {
      _onWsText(data);
      return;
    }
    if (data is List<int>) {
      unawaited(
        _onWsBinary(data is Uint8List ? data : Uint8List.fromList(data)),
      );
    }
  }

  void _onWsText(String text) {
    Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(jsonDecode(text) as Map);
    } catch (_) {
      return;
    }
    switch (msg['type'] as String? ?? '') {
      case 'ready':
        final readyKind = msg['kind'] as String?;
        if (readyKind != null) kind = shareKindFromName(readyKind);
        final host = msg['host_username'] as String? ?? '';
        if (host.isNotEmpty) {
          _hostUsername = host;
          if (!_roleIsHost) {
            peerUsername = host;
            peerDisplayName = host;
          }
        }
        final ready = _readyCompleter;
        if (ready != null && !ready.isCompleted) ready.complete();
      case 'error':
        final message =
            msg['message'] as String? ?? 'Share server error. Try again.';
        _relayServerError = message;
        final pending = _readyCompleter;
        if (pending != null && !pending.isCompleted) {
          pending.completeError(ShareException(message));
        } else if (state.value == ShareState.live) {
          // A fatal relay error mid-share (e.g. room revoked).
          lastError = message;
          unawaited(_endFromRelayError(message));
        }
      case 'viewers':
        // Host side (v2.8.1): `count` is everyone watching
        // (app + browser), `web_count` is browser-link viewers
        // only. A PC preview therefore counts here, so the
        // host screen stops saying "Waiting for a viewer…"
        // while the browser is live. Older servers send only
        // `count` (app viewers) — then web stays 0, as before.
        if (_roleIsHost) {
          final count = (msg['count'] as num?)?.toInt() ?? 0;
          final web = (msg['web_count'] as num?)?.toInt() ?? 0;
          final app = (msg['app_count'] as num?)?.toInt() ?? (count - web);
          viewerCount.value = count < 0 ? 0 : count;
          webViewerCount.value = web < 0 ? 0 : web;
          // No app viewer left: drop the app viewer's PiP /
          // username, but keep the browser count on screen.
          if (app <= 0) _clearViewerPresence();
        }
      case 'peer-joined':
        if (_roleIsHost) {
          final username = msg['username'] as String? ?? '';
          if (username.isNotEmpty) {
            peerUsername = username;
            viewerUsername.value = username;
          }
        }
      case 'peer-left':
        if (_roleIsHost) _clearViewerPresence();
      case 'peer-media':
        // Host side: the viewer's camera/mic pills follow it.
        // Viewer side needs nothing — the host muting their mic
        // just means silence, and a camera-off host keeps its
        // last frame on screen rather than a placeholder.
        if (_roleIsHost) {
          viewerVideoOn.value = msg['video'] == true;
          viewerMicOn.value = msg['mic'] == true;
          if (!viewerVideoOn.value) viewerFrame.value = null;
        }
      case 'ended':
        if (_stopping) return;
        unawaited(_endFromRelayEnded());
    }
  }

  void _clearViewerPresence() {
    viewerUsername.value = '';
    viewerFrame.value = null;
    viewerVideoOn.value = false;
    viewerMicOn.value = false;
  }

  /// A binary frame from the relay: [role u8][frame…] where
  /// role 0 = host, 1 = viewer. The viewer only accepts host
  /// frames; the host only accepts viewer frames.
  Future<void> _onWsBinary(Uint8List data) async {
    if (data.isEmpty) return;
    if (state.value != ShareState.live && state.value != ShareState.starting) {
      return;
    }
    final role = data[0];
    if (_roleIsHost && role != 1) return;
    if (!_roleIsHost && role != 0) return;
    final decrypted = await _decryptFrame(Uint8List.sublistView(data, 1));
    if (decrypted == null) return;
    final (kindByte, payload) = decrypted;
    if (kindByte == 1) {
      if (_roleIsHost) {
        viewerFrame.value = payload;
        viewerVideoOn.value = true;
      } else {
        remoteFrame.value = payload;
        if (!_remoteTrackSeen) {
          _remoteTrackSeen = true;
          _remoteTrackTimer?.cancel();
        }
      }
    } else {
      // Audio: the host always hears the viewer; the viewer
      // hears the host unless they muted (micMuted).
      if (_roleIsHost || !micMuted.value) {
        unawaited(_playAudio(payload));
      }
    }
  }

  void _onWsError(Object error) {
    print('Tabut share: relay socket error: $error');
    _onWsDropped();
  }

  void _onWsDone() {
    print('Tabut share: relay socket closed');
    _onWsDropped();
  }

  void _onWsDropped() {
    _wsReady = false;
    if (_stopping) return;
    final ready = _readyCompleter;
    if (ready != null && !ready.isCompleted) {
      ready.completeError(
        ShareException('Could not connect to the share. Try again.'),
      );
      return;
    }
    if (state.value == ShareState.live) {
      unawaited(_reconnectRelay());
    }
  }

  /// The relay socket dropped mid-share: reconnect up to 3
  /// times, 3 s apart, re-proving the password each time.
  /// Capture keeps running natively; frames produced while
  /// disconnected are dropped (the next frame is fresher
  /// anyway). A server `error` (room gone / revoked) ends the
  /// share with that message instead of retrying forever.
  Future<void> _reconnectRelay() async {
    if (_reconnectInFlight || _stopping) return;
    _reconnectInFlight = true;
    reconnecting.value = true;
    try {
      for (var attempt = 1; attempt <= 3; attempt++) {
        if (_stopping || state.value != ShareState.live) return;
        await Future<void>.delayed(const Duration(seconds: 3));
        if (_stopping || state.value != ShareState.live) return;
        print('Tabut share: relay reconnect attempt $attempt/3');
        await _closeSocketOnly();
        try {
          await _connectRelay(
            host: _roleIsHost,
            readyTimeout: const Duration(seconds: 20),
          );
          reconnecting.value = false;
          _sendMediaState();
          print('Tabut share: relay reconnected');
          return;
        } on ShareException catch (e) {
          if (_relayServerError != null) {
            await _endFromRelayError(_relayServerError!);
            return;
          }
          print('Tabut share: reconnect attempt $attempt failed: $e');
        }
      }
      await _endFromRelayError(
        'Connection lost. Check your connection and try again.',
      );
    } finally {
      _reconnectInFlight = false;
      reconnecting.value = false;
    }
  }

  Future<void> _closeSocketOnly() async {
    _wsReady = false;
    final sub = _wsSub;
    _wsSub = null;
    try {
      await sub?.cancel();
    } catch (_) {}
    try {
      await _channel?.sink.close();
    } catch (_) {}
    _channel = null;
  }

  /// The relay ended the room under us (host stopped, session
  /// revoked). Viewer: end quietly. Host: the share is dead —
  /// end with an error and revoke the link.
  Future<void> _endFromRelayEnded() async {
    if (_roleIsHost) {
      await _endFromRelayError(
        'Connection lost. Check your connection and try again.',
      );
      return;
    }
    await _cleanup();
    state.value = ShareState.ended;
    session = null;
    incomingInvite.value = null;
  }

  Future<void> _endFromRelayError(String message) async {
    print('Tabut share: ending from relay (host=$_roleIsHost): $message');
    lastError = message;
    if (_roleIsHost) {
      unawaited(_revokeSession());
      await _cleanup();
      state.value = ShareState.error;
      session = null;
      unawaited(_clearPersistedShare());
      return;
    }
    await _cleanup();
    state.value = ShareState.ended;
    session = null;
    incomingInvite.value = null;
  }

  // -- native capture -------------------------------------------------

  void _subscribeFrames() {
    _frameSub ??= _relayFrames.receiveBroadcastStream().listen(
      _onRelayEvent,
      onError: (_) {},
    );
  }

  void _onRelayEvent(dynamic event) {
    if (event is! Map) return;
    if (state.value != ShareState.live && state.value != ShareState.starting) {
      return;
    }
    switch (event['kind'] as String? ?? '') {
      case 'video':
        final data = event['data'];
        if (data is! List<int> || data.isEmpty) return;
        unawaited(
          _onLocalVideoFrame(
            data is Uint8List ? data : Uint8List.fromList(data),
          ),
        );
      case 'audio':
        final audioData = event['data'];
        if (audioData is! List<int> || audioData.isEmpty) return;
        unawaited(
          _onLocalAudioFrame(
            audioData is Uint8List
                ? audioData
                : Uint8List.fromList(audioData),
          ),
        );
      case 'micLevel':
        final level = (event['level'] as num?)?.toDouble() ?? 0;
        micLevel.value = level.clamp(0.0, 1.0).toDouble();
      case 'error':
        final message = event['message'] as String? ?? 'Capture failed.';
        unawaited(_onCaptureError(message));
    }
  }

  bool get _publishingVideo {
    if (_roleIsHost) {
      return kind == ShareKind.screen || cameraEnabled.value;
    }
    return joinCameraEnabled.value;
  }

  bool get _publishingAudio {
    if (_roleIsHost) return !micMuted.value;
    return joinMicEnabled.value;
  }

  Future<void> _onLocalVideoFrame(Uint8List jpeg) async {
    if (!_publishingVideo) return;
    _lastLocalFrameAt = DateTime.now();
    _recaptureAttempts = 0;
    if (_roleIsHost) {
      localFrame.value = jpeg;
    } else {
      guestFrame.value = jpeg;
      localFrame.value = jpeg;
    }
    if (!_wsReady || _videoSendBusy) return;
    _videoSendBusy = true;
    try {
      final frame = await _encryptFrame(1, jpeg);
      if (frame != null && _wsReady) {
        try {
          _channel?.sink.add(frame);
        } catch (_) {}
      }
    } finally {
      _videoSendBusy = false;
    }
  }

  Future<void> _onLocalAudioFrame(Uint8List pcm) async {
    if (!_publishingAudio || !_wsReady) return;
    final frame = await _encryptFrame(2, pcm);
    if (frame != null && _wsReady) {
      try {
        _channel?.sink.add(frame);
      } catch (_) {}
    }
  }

  /// The native capture reported a failure (permission denied,
  /// projection stopped by the system, camera disconnected…).
  /// Host screen: the capture cannot come back without the
  /// system prompt, so end cleanly. Host camera: one silent
  /// re-capture, then end. Viewer publishing: turn the publish
  /// toggles off and keep watching.
  Future<void> _onCaptureError(String message) async {
    print('Tabut share: capture error: $message');
    if (state.value == ShareState.starting) {
      // startShare/joinShare surface their own failure from the
      // start call's result; just remember the message.
      lastError = message;
      return;
    }
    if (state.value != ShareState.live) return;
    lastError = message;
    // A mic failure (setMicEnabled answers optimistically;
    // the AudioRecord failure arrives here) must not kill the
    // video share: turn the mic side off and keep sharing.
    final lower = message.toLowerCase();
    if (lower.contains('mic') ||
        lower.contains('audio') ||
        lower.contains('record')) {
      micLevel.value = 0;
      if (_roleIsHost) {
        micMuted.value = true;
      } else {
        joinMicEnabled.value = false;
      }
      _sendMediaState();
      return;
    }
    if (!_roleIsHost) {
      joinCameraEnabled.value = false;
      joinMicEnabled.value = false;
      guestFrame.value = null;
      localFrame.value = null;
      micLevel.value = 0;
      _sendMediaState();
      return;
    }
    if (kind == ShareKind.camera && cameraEnabled.value) {
      await _recaptureCamera();
      return;
    }
    unawaited(stopShare());
  }

  Future<bool> _relayStartScreen() async {
    try {
      final ok = await _relayChannel.invokeMethod<dynamic>('startScreen', {
        'quality': '720',
      });
      return ok != false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _relayStartCamera() async {
    try {
      final ok = await _relayChannel.invokeMethod<dynamic>('startCamera', {
        'facing': _facing,
        'quality': '480',
      });
      return ok != false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _relayStopCamera() async {
    try {
      await _relayChannel.invokeMethod<dynamic>('stopCamera');
    } catch (_) {}
  }

  Future<bool> _relaySetMic(bool enabled) async {
    try {
      final ok = await _relayChannel.invokeMethod<dynamic>('setMicEnabled', {
        'enabled': enabled,
      });
      return ok != false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _playAudio(Uint8List pcm) async {
    try {
      await _relayChannel.invokeMethod<dynamic>('playAudio', {'data': pcm});
    } catch (_) {}
  }

  Future<void> _stopAudio() async {
    try {
      await _relayChannel.invokeMethod<dynamic>('stopAudio');
    } catch (_) {}
  }

  Future<void> _relayStopAll() async {
    try {
      await _relayChannel
          .invokeMethod<dynamic>('stopAll')
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  /// The viewer's publish capture (camera/mic) runs inside
  /// RelayCaptureService, which is its own foreground service
  /// — so there is no separate service to start here any more
  /// (v2.8.0). Kept as the single gate the toggles call before
  /// capturing, in case a future build needs one again.
  Future<bool> _ensureViewerService() async {
    _viewerServiceStarted = true;
    return true;
  }

  // -- host -----------------------------------------------------------

  /// Start sharing my screen / camera.
  ///
  /// With [peerUsername] given (1-1 chat menu): the peer gets a
  /// share-invite signal and only they can join. With it null
  /// (inbox 3-dot menu): LINK MODE — the server creates an open
  /// session (viewer "*") and ANYONE with the link can join, no
  /// chat needed. The link dies on stop — it has no time expiry.
  /// Returns the session (room + password + link) on success,
  /// null when the server session, the relay connect or the
  /// media capture failed.
  ///
  /// Order matters: camera permission first (a denial is a
  /// clean error with nothing created), then the session, then
  /// the relay `ready`, and only then the native capture
  /// (screen consent included) — state goes live last, so the
  /// UI never shows a preview that does not exist.
  ///
  /// The mic is OFF by default in both shares — [toggleMicMute]
  /// turns it on lazily.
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
    _stopping = false;
    lastError = '';
    _facing = 'front';
    _remoteTrackSeen = false;
    _recaptureAttempts = 0;
    _viewerServiceStarted = false;
    localFrame.value = null;
    remoteFrame.value = null;
    viewerFrame.value = null;
    guestFrame.value = null;
    // A fresh share starts with camera on + MIC OFF (user's
    // call — mic is an opt-in toggle in both shares).
    cameraEnabled.value = true;
    micMuted.value = true;
    joinCameraEnabled.value = false;
    joinMicEnabled.value = false;
    viewerVideoOn.value = false;
    viewerMicOn.value = false;
    viewerUsername.value = '';
    viewerCount.value = 0;
    webViewerCount.value = 0;
    state.value = ShareState.starting;
    try {
      if (kind == ShareKind.camera) {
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
      _relayRoomId = created.roomId;
      _relayPassword = created.password;
      print('Tabut share: session created room=${created.roomId} kind=$kind');
      await _deriveMediaKey(created.roomId, created.password);
      _subscribeFrames();
      await _connectRelay(host: true);
      _hostUsername = _myUsername;
      _sendMediaState();
      // v2.8.0: no legacy burak/share foreground-service anchor
      // here — RelayCaptureService is its own foreground
      // service and starts itself with the right type
      // (mediaProjection / camera / microphone) inside
      // startScreen/startCamera, consent included. Starting
      // the legacy anchor too would stack a second "sharing"
      // notification on the same capture.
      print('Tabut share: capture starting kind=${kind.name}');
      final captureOk = kind == ShareKind.screen
          ? await _relayStartScreen()
          : await _relayStartCamera();
      if (!captureOk) {
        throw ShareException(
          lastError.isNotEmpty
              ? lastError
              : kind == ShareKind.screen
              ? 'Screen capture was not allowed. Try Camera Share instead.'
              : 'Could not open the camera. Check the camera '
                    'permission and try again.',
        );
      }
      await _relaySetMic(false);
      _sendMediaState();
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
      _lastLocalFrameAt = DateTime.now();
      _startElapsedTimer();
      _armCaptureWatchdog();
      unawaited(_persistShareSession());
      return created;
    } catch (e) {
      lastError = e is ShareException ? e.message : e.toString();
      // The server session was already created — revoke it so
      // the link never goes live without a capture behind it.
      if (session != null) {
        await _revokeSession();
        session = null;
      }
      state.value = ShareState.error;
      await _cleanup();
      return null;
    }
  }

  // -- viewer -----------------------------------------------------------

  /// Join a share from a pasted link (or a room id + password).
  /// Returns true once the relay answers `ready` — the host's
  /// video frames arrive right after.
  ///
  /// [hostUsername] may be empty: /share/join (and the relay
  /// `ready` frame) carries `host_username`, so a link works
  /// for ANYONE who has it, even a stranger with no chat to
  /// the host.
  Future<bool> joinShare({
    required String roomId,
    required String password,
    String hostUsername = '',
  }) async {
    if (state.value == ShareState.live || state.value == ShareState.starting) {
      // Already joined to THIS room — nothing to do.
      if (session?.roomId == roomId) return true;
      // Joined to a DIFFERENT (possibly stuck) share: leave it
      // first, or the second Join tap fails misleadingly while
      // the old share's timer keeps running.
      await stopShare();
    }
    ensureListening();
    _roleIsHost = false;
    _stopping = false;
    lastError = '';
    _facing = 'front';
    _remoteTrackSeen = false;
    _viewerServiceStarted = false;
    localFrame.value = null;
    remoteFrame.value = null;
    viewerFrame.value = null;
    guestFrame.value = null;
    // The viewer joins HEARING the host. micMuted defaults to
    // true (host mic off), so reset it here or the viewer
    // hears nothing out of the box. The viewer can still tap
    // Mute to silence the host.
    micMuted.value = false;
    joinCameraEnabled.value = false;
    joinMicEnabled.value = false;
    viewerVideoOn.value = false;
    viewerMicOn.value = false;
    viewerCount.value = 0;
    webViewerCount.value = 0;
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
      _hostUsername = host;
      kind = shareKindFromName(data['kind'] as String?);
      session = ShareSession(
        roomId: roomId,
        password: password,
        expiresAt: (data['expires_at'] as num?)?.toInt() ?? 0,
      );
      _relayRoomId = roomId;
      _relayPassword = password;
      await _deriveMediaKey(roomId, password);
      _subscribeFrames();
      await _connectRelay(host: false);
      _sendMediaState();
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

  /// Stop sharing (host revokes the server session so the link
  /// dies) or leave a share (viewer). Safe to call when idle.
  ///
  /// Idempotent — a second call while a stop is already
  /// running just awaits the first one.
  ///
  /// STOP IS INSTANT: the revoke is fire-and-forget (the
  /// server can take up to a minute to wake) and the local
  /// cleanup + ended state happen at once. Closing the relay
  /// socket tells the other side at once, and the server
  /// pushes share-bye on revoke too.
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
    _stopping = true;
    final roomId = session?.roomId;
    final wasHost = _roleIsHost;
    if (wasHost && roomId != null) {
      unawaited(_revokeSession());
    }
    await _cleanup();
    state.value = ShareState.ended;
    session = null;
    peerUsername = '';
    peerDisplayName = '';
    viewerUsername.value = '';
    viewerCount.value = 0;
    webViewerCount.value = 0;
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
      viewerCount.value = 0;
      webViewerCount.value = 0;
      reconnecting.value = false;
      joinCameraEnabled.value = false;
      joinMicEnabled.value = false;
      viewerVideoOn.value = false;
      viewerMicOn.value = false;
    }
  }

  // -- toggles ----------------------------------------------------------

  /// Mic on/off, BOTH shares, BOTH sides.
  /// Host: starts/stops the native mic capture (the mic starts
  /// OFF — the first "on" captures it, permission prompt then).
  /// Viewer: mutes/unmutes what they HEAR (incoming audio is
  /// dropped and playback flushed; the host is unaffected).
  ///
  /// Returns true when the requested change took effect, false
  /// when turning on failed (mic denied / no mic). Never throws.
  Future<bool> toggleMicMute() async {
    if (state.value != ShareState.live) return false;
    final turningOn = micMuted.value;
    if (_roleIsHost) {
      if (turningOn && !await _requestMicPermission()) {
        lastError =
            'Microphone permission was not allowed. Allow it in '
            'the app settings and tap Mic again.';
        return false;
      }
      final ok = await _relaySetMic(turningOn);
      if (!ok) {
        if (turningOn) {
          lastError = 'Mic could not be shared. Tap Mic again.';
        }
        return false;
      }
      if (!turningOn) micLevel.value = 0;
    } else {
      if (!turningOn) {
        // Muting what I hear: flush anything already queued.
        unawaited(_stopAudio());
      }
    }
    micMuted.value = !turningOn;
    _sendMediaState();
    return true;
  }

  /// Camera on/off (host, camera shares only). Stops/starts
  /// the native camera capture (audio keeps flowing — the
  /// share becomes audio-only until the camera comes back on).
  /// The capture watchdog never fires while the camera is off.
  /// Never throws.
  Future<void> toggleCamera() async {
    if (kind != ShareKind.camera) return;
    if (state.value != ShareState.live || !_roleIsHost) return;
    final turningOn = !cameraEnabled.value;
    if (turningOn) {
      final ok = await _relayStartCamera();
      if (!ok) {
        lastError = 'Could not open the camera. Tap Camera again.';
        return;
      }
      _lastLocalFrameAt = DateTime.now();
    } else {
      await _relayStopCamera();
      localFrame.value = null;
    }
    cameraEnabled.value = turningOn;
    _sendMediaState();
  }

  /// The VIEWER's own published camera (two-way). First "on"
  /// starts the foreground service + native capture
  /// (permission prompt then, not at join); turning off stops
  /// the capture. The host learns the state from relay
  /// `peer-media` frames.
  Future<void> toggleJoinCamera() async {
    if (_roleIsHost || state.value != ShareState.live) return;
    final turningOn = !joinCameraEnabled.value;
    if (turningOn) {
      final granted = await _requestCameraPermission();
      if (!granted) {
        lastError = 'Camera permission was not allowed.';
        return;
      }
      if (!await _ensureViewerService()) {
        lastError = 'Camera could not start. Tap Camera again.';
        return;
      }
      final ok = await _relayStartCamera();
      if (!ok) {
        lastError = 'Could not open the camera. Tap Camera again.';
        return;
      }
    } else {
      await _relayStopCamera();
      guestFrame.value = null;
      localFrame.value = null;
    }
    joinCameraEnabled.value = turningOn;
    _sendMediaState();
  }

  /// Viewer Mic on/off (two-way). Same shape as
  /// [toggleJoinCamera]: first "on" starts the service + mic
  /// capture, turning off stops the mic.
  Future<void> toggleJoinMic() async {
    if (_roleIsHost || state.value != ShareState.live) return;
    final turningOn = !joinMicEnabled.value;
    if (turningOn) {
      if (!await _requestMicPermission()) {
        lastError =
            'Microphone permission was not allowed. Allow it in '
            'the app settings and tap Mic again.';
        return;
      }
      if (!await _ensureViewerService()) {
        lastError = 'Mic could not start. Tap Mic again.';
        return;
      }
    }
    final ok = await _relaySetMic(turningOn);
    if (!ok) {
      if (turningOn) lastError = 'Mic could not be shared. Tap Mic again.';
      return;
    }
    if (!turningOn) micLevel.value = 0;
    joinMicEnabled.value = turningOn;
    _sendMediaState();
  }

  /// Flip between front and back camera. Screen shares have
  /// no camera to switch.
  Future<void> switchCamera() async {
    if (kind != ShareKind.camera) return;
    if (state.value != ShareState.live) return;
    if (_roleIsHost && !cameraEnabled.value) return;
    if (!_roleIsHost && !joinCameraEnabled.value) return;
    try {
      final ok = await _relayChannel.invokeMethod<dynamic>('switchCamera');
      // The native side answers false outside camera mode —
      // only flip the tracked facing when it really switched.
      if (ok != false) {
        _facing = _facing == 'front' ? 'back' : 'front';
      }
    } catch (_) {}
  }

  /// Re-capture the host camera after the OS killed it
  /// (capture watchdog / native error). A failure ends the
  /// share cleanly instead of streaming a dead capture.
  Future<void> _recaptureCamera() async {
    if (!_roleIsHost || state.value != ShareState.live || _recapturing) {
      return;
    }
    _recapturing = true;
    try {
      _recaptureAttempts++;
      await _relayStopCamera();
      final ok = await _relayStartCamera();
      if (ok) {
        _lastLocalFrameAt = DateTime.now();
        print('Tabut share: camera re-captured (attempt $_recaptureAttempts)');
      } else {
        unawaited(stopShare());
      }
    } catch (_) {
      unawaited(stopShare());
    } finally {
      _recapturing = false;
    }
  }

  /// Viewer-side watchdog: joining "succeeds" (server session +
  /// relay ready) but no host video frame ever arrives = a
  /// black LIVE box. After 25 s, say so plainly instead of
  /// leaving it.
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

  /// Host capture watchdog (see [_captureWatchdog]). No local
  /// frame for ~6 s means the OS ended the capture. Camera:
  /// silently re-capture (twice, then stop). Screen: the
  /// capture cannot come back without the system prompt, so
  /// end the share cleanly.
  void _armCaptureWatchdog() {
    _captureWatchdog?.cancel();
    _captureWatchdog = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!_roleIsHost || state.value != ShareState.live || _recapturing) {
        return;
      }
      // Host turned the camera off on purpose — not a dead
      // capture, leave it alone.
      if (kind == ShareKind.camera && !cameraEnabled.value) return;
      final last = _lastLocalFrameAt;
      if (last == null) return;
      if (DateTime.now().difference(last) < const Duration(seconds: 6)) {
        return;
      }
      print(
        'Tabut share: watchdog — no local frame for 6s, '
        '${kind == ShareKind.camera ? 're-capturing camera' : 'stopping screen share'}',
      );
      if (kind == ShareKind.camera && _recaptureAttempts < 2) {
        await _recaptureCamera();
      } else {
        unawaited(stopShare());
      }
    });
  }

  // -- socket signals (invite + bye only) --------------------------------

  /// The live chat socket carries only TWO share signals.
  /// `share-invite` tells the peer a share is waiting;
  /// `share-bye` is the server's revoke push — a redundant end
  /// path next to the relay `ended` frame.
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
        // A viewer leaving tells the host nothing new — the
        // relay already sent peer-left for them.
        if (_roleIsHost) return;
        await _cleanup();
        state.value = ShareState.ended;
        session = null;
        incomingInvite.value = null;
    }
  }

  // -- persistence -------------------------------------------------------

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

  /// A host share that was live when the app process died (or
  /// was swiped away and the OS killed it anyway). Returns its
  /// kind, or null when there is none / it is stale (> 2 min).
  /// The capture cannot be resumed without the user, so the
  /// caller just tells them the share ended. Consumes the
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
    _stopping = true;
    _elapsedTimer?.cancel();
    _remoteTrackTimer?.cancel();
    _captureWatchdog?.cancel();
    reconnecting.value = false;
    _remoteTrackSeen = false;
    _lastLocalFrameAt = null;
    _recaptureAttempts = 0;
    _videoSendBusy = false;
    micLevel.value = 0;
    // Stop native capture + playback first (bounded — a stuck
    // native call must never hold Stop up).
    await _relayStopAll();
    await _stopAudio();
    final frameSub = _frameSub;
    _frameSub = null;
    try {
      await frameSub?.cancel();
    } catch (_) {}
    await _closeSocketOnly();
    _readyCompleter = null;
    _mediaKey = null;
    _videoSeq = 0;
    _audioSeq = 0;
    _relayRoomId = '';
    _relayPassword = '';
    _relayServerError = null;
    _hostUsername = '';
    _viewerServiceStarted = false;
    localFrame.value = null;
    remoteFrame.value = null;
    viewerFrame.value = null;
    guestFrame.value = null;
    joinCameraEnabled.value = false;
    joinMicEnabled.value = false;
    viewerVideoOn.value = false;
    viewerMicOn.value = false;
    micMuted.value = true;
    cameraEnabled.value = true;
    viewerUsername.value = '';
    viewerCount.value = 0;
    webViewerCount.value = 0;
    elapsed.value = Duration.zero;
    // The foreground service ends with the share. Best-effort;
    // a watch-only viewer never started it.
    await _stopShareService();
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

  /// Minimal POST helper with the auth token attached.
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
