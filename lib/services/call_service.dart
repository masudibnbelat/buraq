import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'auth_service.dart';
import 'chat_service.dart';
import 'notification_service.dart';

enum CallStatus { idle, calling, incoming, connected, ended }

/// 1-1 voice/video calls (Phase 3, WebRTC).
///
/// Signaling rides the existing WebSocket: the server relays `signal`
/// frames live (SDP/ICE are opaque to it, never stored) — see ws.rs.
/// Media is peer-to-peer. Google's free STUN is tried first; the
/// free OpenRelay TURN (openrelayproject) is the fallback for
/// symmetric NATs and mobile data, where STUN-only calls never
/// connect. No paid TURN anywhere.
///
/// One call at a time. The service is a singleton; CallScreen reads
/// everything from here, and Home listens to `incoming` so an incoming
/// call shows even while the user is inside a chat. The mic/camera
/// permission prompt comes from the WebRTC plugin on the first call.
/// Backgrounded incoming calls also raise a persistent full-screen
/// notification (NotificationService) — it stays until the call is
/// answered, declined, or the 30 s no-answer timer fires.
///
/// ENDED AUTO-RESET (v1.1.7): any transition to `ended` schedules a
/// return to `idle` after ~1.5s. Before this, a call that ended while
/// no CallScreen was open (e.g. no-answer on a backgrounded call)
/// left the status stuck at `ended` forever, so the next incoming
/// offer was auto-declined and startCall returned false.
class CallService {
  CallService._();
  static final CallService instance = CallService._();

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

  static const _noAnswerTimeout = Duration(seconds: 30);

  final ValueNotifier<CallStatus> status = ValueNotifier(CallStatus.idle);

  /// True when an offer arrived while idle. Home shows the call
  /// screen for it; cleared once the screen is shown or the call is
  /// declined.
  final ValueNotifier<bool> incoming = ValueNotifier(false);

  final ValueNotifier<bool> isMuted = ValueNotifier(false);
  final ValueNotifier<bool> isSpeakerOn = ValueNotifier(false);
  final ValueNotifier<Duration> elapsed = ValueNotifier(Duration.zero);

  final RTCVideoRenderer localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer remoteRenderer = RTCVideoRenderer();

  String peerUsername = '';
  String peerDisplayName = '';
  bool isVideo = true;

  /// Why the last call ended ('Call ended', 'No answer', ...).
  String endReason = '';

  /// Why the last call failed to start / be answered ('' = no error).
  /// Screens can show this instead of failing silently.
  String lastError = '';

  RTCPeerConnection? _pc;
  MediaStream? _localStream;
  Map<String, dynamic>? _pendingOffer;

  /// ICE candidates that arrived before the remote description was
  /// set (very common: candidates trickle in while the offer/answer
  /// is still being processed). The old code called addCandidate
  /// straight away, it threw, and the candidate was silently lost
  /// — often the one candidate that would have connected the call.
  final List<Map<String, dynamic>> _pendingIce = [];
  bool _remoteDescriptionSet = false;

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

  StreamSubscription<Map<String, dynamic>>? _signalSub;
  Timer? _noAnswerTimer;
  Timer? _elapsedTimer;
  Timer? _autoResetTimer;
  bool _renderersReady = false;

  String get _myUsername => AuthService.instance.username ?? '';

  /// True once the video renderers are initialised (CallScreen
  /// must not build an RTCVideoView before this).
  bool get renderersReady => _renderersReady;

  /// True when a local camera track exists (video calls) — the
  /// self-preview can be shown.
  bool get hasLocalVideo =>
      _localStream != null && _localStream!.getVideoTracks().isNotEmpty;

  /// Start listening for incoming calls. Called by Home at login and
  /// by startCall; safe to call twice.
  void ensureListening() {
    _signalSub ??= ChatService.instance.signals.listen(_onSignal);
  }

  /// Outgoing call. Returns false when busy or when the media setup
  /// failed (no mic/camera permission) — the caller must not open
  /// the call screen then.
  Future<bool> startCall({
    required String peerUsername,
    required String peerDisplayName,
    required bool isVideo,
  }) async {
    if (status.value != CallStatus.idle) {
      lastError = 'Already in a call.';
      return false;
    }
    ensureListening();
    this.peerUsername = peerUsername;
    this.peerDisplayName = peerDisplayName;
    this.isVideo = isVideo;
    endReason = '';
    lastError = '';
    status.value = CallStatus.calling;
    try {
      await _setupPeerConnection();
      final offer = await _pc!.createOffer();
      await _pc!.setLocalDescription(offer);
      _sendSignal({
        'kind': 'offer',
        'sdp': offer.toMap(),
        'from': _myUsername,
        'isVideo': isVideo,
      });
      _noAnswerTimer?.cancel();
      _noAnswerTimer = Timer(_noAnswerTimeout, () {
        if (status.value == CallStatus.calling) _endLocally('No answer');
      });
      return true;
    } catch (_) {
      lastError = 'Could not start the call. Check mic/camera permission.';
      await _cleanup();
      status.value = CallStatus.idle;
      return false;
    }
  }

  /// Accept the pending incoming offer. Returns false on failure.
  Future<bool> acceptIncoming() async {
    if (status.value != CallStatus.incoming || _pendingOffer == null) {
      lastError = 'No incoming call to answer.';
      return false;
    }
    incoming.value = false;
    lastError = '';
    // Answered — the persistent incoming-call notification goes away.
    unawaited(NotificationService.instance.cancelCall());
    try {
      await _setupPeerConnection();
      final offer = _pendingOffer!;
      await _pc!.setRemoteDescription(
        RTCSessionDescription(offer['sdp'] as String, offer['type'] as String),
      );
      final answer = await _pc!.createAnswer();
      await _pc!.setLocalDescription(answer);
      _sendSignal({
        'kind': 'answer',
        'sdp': answer.toMap(),
        'from': _myUsername,
      });
      // ANSWERED (v1.1.14): the old code never changed `status` here,
      // so it stayed `incoming` until the 30s no-answer timer fired
      // and ended the call — the accept button looked dead and the
      // screen went black. Now the call moves to `calling`
      // (connecting) at once, so CallScreen shows progress, and the
      // no-answer timer becomes a connecting timeout instead.
      _remoteDescriptionSet = true;
      await _flushPendingIce();
      status.value = CallStatus.calling;
      _noAnswerTimer?.cancel();
      _noAnswerTimer = Timer(_noAnswerTimeout, () {
        if (status.value == CallStatus.calling) {
          _endLocally('No answer');
        }
      });
      return true;
    } catch (_) {
      lastError = 'Could not answer the call. Check mic/camera permission.';
      await _cleanup();
      status.value = CallStatus.idle;
      return false;
    }
  }

  /// Decline an incoming call (tells the caller).
  void declineIncoming() {
    if (status.value != CallStatus.incoming) return;
    incoming.value = false;
    unawaited(NotificationService.instance.cancelCall());
    if (peerUsername.isNotEmpty) {
      ChatService.instance.sendSignal(
        toUsername: peerUsername,
        payload: {'kind': 'decline', 'from': _myUsername},
      );
    }
    _resetState();
  }

  /// End an outgoing or connected call (tells the peer).
  Future<void> hangup() async {
    final wasLive =
        status.value == CallStatus.calling ||
        status.value == CallStatus.connected;
    if (wasLive && peerUsername.isNotEmpty) {
      ChatService.instance.sendSignal(
        toUsername: peerUsername,
        payload: {'kind': 'hangup', 'from': _myUsername},
      );
    }
    await _cleanup();
    _finishEnded('Call ended');
  }

  /// Back to idle after the ended screen has been shown.
  void reset() {
    if (status.value == CallStatus.ended) {
      _resetState();
    }
  }

  /// Every path that lands on `ended` goes through here so the
  /// auto-reset (back to idle) is never forgotten. CallScreen pops
  /// at ~900ms and calls reset() itself; this 1.5s timer is the
  /// safety net for calls that end with no screen open.
  void _finishEnded(String reason) {
    status.value = CallStatus.ended;
    endReason = reason;
    _scheduleAutoReset();
  }

  void _scheduleAutoReset() {
    _autoResetTimer?.cancel();
    _autoResetTimer = Timer(const Duration(milliseconds: 1500), () {
      if (status.value == CallStatus.ended) _resetState();
    });
  }

  void _resetState() {
    _autoResetTimer?.cancel();
    _autoResetTimer = null;
    _pendingIce.clear();
    _remoteDescriptionSet = false;
    status.value = CallStatus.idle;
    peerUsername = '';
    peerDisplayName = '';
    endReason = '';
    _pendingOffer = null;
    incoming.value = false;
  }

  void toggleMute() {
    final muted = !isMuted.value;
    for (final track
        in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !muted;
    }
    isMuted.value = muted;
  }

  Future<void> toggleSpeaker() async {
    final on = !isSpeakerOn.value;
    try {
      await Helper.setSpeakerphoneOn(on);
    } catch (_) {}
    isSpeakerOn.value = on;
  }

  Future<void> switchCamera() async {
    final tracks = _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    if (tracks.isNotEmpty) {
      try {
        await Helper.switchCamera(tracks.first);
      } catch (_) {}
    }
  }

  Future<void> _setupPeerConnection() async {
    if (!_renderersReady) {
      await localRenderer.initialize();
      await remoteRenderer.initialize();
      _renderersReady = true;
    }
    _pc = await createPeerConnection({'iceServers': _iceServers});
    _pc!.onIceCandidate = (candidate) {
      if (candidate.candidate == null) return;
      _sendSignal({
        'kind': 'ice',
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
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _noAnswerTimer?.cancel();
        if (status.value == CallStatus.calling ||
            status.value == CallStatus.incoming) {
          status.value = CallStatus.connected;
          _startElapsedTimer();
        }
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _endLocally('Call failed');
      }
    };
    _localStream = await navigator.mediaDevices.getUserMedia({
      'audio': true,
      // VIDEO CAP (v1.1.18): uncapped video is why calls stuttered
      // and lagged on mobile data — the camera sent full resolution
      // at full frame rate. 640x480 @ 24 fps + a ~600 kbps sender
      // cap (below) cuts bandwidth ~3-4x, so the same network stays
      // smooth. The `ideal` maps are parsed by the plugin's native
      // getUserMedia (GetUserMediaImpl.java). Audio is untouched.
      'video': isVideo
          ? {
              'facingMode': 'user',
              'width': {'ideal': 640},
              'height': {'ideal': 480},
              'frameRate': {'ideal': 24},
            }
          : false,
    });
    localRenderer.srcObject = _localStream;
    for (final track in _localStream!.getTracks()) {
      final sender = await _pc!.addTrack(track, _localStream!);
      if (track.kind == 'video') {
        // Bitrate cap on the video sender: max ~600 kbps, 24 fps,
        // prefer keeping the frame rate over the resolution when
        // the network squeezes (smooth motion beats sharp stills).
        // Best-effort — a failure here must never break the call.
        try {
          final params = sender.parameters;
          final encodings = params.encodings;
          if (encodings != null && encodings.isNotEmpty) {
            encodings.first.maxBitrate = 600000;
            encodings.first.maxFramerate = 24;
            params.degradationPreference =
                RTCDegradationPreference.MAINTAIN_FRAMERATE;
            await sender.setParameters(params);
          }
        } catch (_) {}
      }
    }
    isMuted.value = false;
    isSpeakerOn.value = isVideo;
    if (isVideo) {
      try {
        await Helper.setSpeakerphoneOn(true);
      } catch (_) {}
    }
  }

  Future<void> _onSignal(Map<String, dynamic> frame) async {
    final payload = frame['payload'] as Map<String, dynamic>;
    final kind = payload['kind'] as String? ?? '';
    // WHO is calling? The server's signal frame carries
    // `from` = the sender's user id (a UUID) — answering to that
    // UUID never reaches anyone, because the server resolves `to`
    // by username. The sender's username is inside the payload
    // ('from': my username, sent by startCall) and, on the new
    // server, in the frame's `from_username` field. Prefer the
    // username; fall back to the raw frame value only as a last
    // resort (an old server).
    final from = (payload['from'] as String?)?.isNotEmpty == true
        ? payload['from'] as String
        : (frame['from_username'] as String?)?.isNotEmpty == true
        ? frame['from_username'] as String
        : frame['from'] as String? ?? '';
    switch (kind) {
      case 'offer':
        // Busy in another call — politely decline.
        if (status.value != CallStatus.idle) {
          ChatService.instance.sendSignal(
            toUsername: from,
            payload: {'kind': 'decline', 'from': _myUsername},
          );
          return;
        }
        ensureListening();
        peerUsername = from;
        peerDisplayName = from;
        isVideo = payload['isVideo'] as bool? ?? true;
        _pendingOffer = payload['sdp'] as Map<String, dynamic>?;
        endReason = '';
        status.value = CallStatus.incoming;
        incoming.value = true;
        // Backgrounded? The full-screen + ongoing notification is
        // what reaches the user — Home only pushes CallScreen when
        // the app is in the foreground. It stays until accept /
        // decline / the 30 s no-answer timeout. Sound follows the
        // phone's Silent / DND settings (see NotificationService).
        unawaited(
          NotificationService.instance.showIncomingCall(
            callerName: from,
            callerUsername: from,
            isVideo: isVideo,
          ),
        );
        // No-answer timeout also applies to incoming calls: if
        // nobody answers in 30 s the caller hears "No answer" and
        // this side's notification must go away too.
        _noAnswerTimer?.cancel();
        _noAnswerTimer = Timer(_noAnswerTimeout, () {
          if (status.value == CallStatus.incoming) {
            _endLocally('No answer');
          }
        });
      case 'answer':
        if (status.value != CallStatus.calling) return;
        final sdp = payload['sdp'] as Map<String, dynamic>?;
        if (sdp == null || _pc == null) return;
        try {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
          _remoteDescriptionSet = true;
          await _flushPendingIce();
        } catch (_) {}
      case 'ice':
        final candidate = payload['candidate'] as Map<String, dynamic>?;
        if (candidate == null || _pc == null) return;
        // Remote description not set yet: queue it instead of
        // dropping it (addCandidate throws before setRemoteDescription).
        if (!_remoteDescriptionSet) {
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
      case 'hangup':
      case 'decline':
        if (from != peerUsername) return;
        if (status.value == CallStatus.idle ||
            status.value == CallStatus.ended) {
          return;
        }
        await _cleanup();
        _finishEnded(kind == 'decline' ? 'Declined' : 'Call ended');
    }
  }

  void _sendSignal(Map<String, dynamic> payload) {
    if (peerUsername.isEmpty) return;
    ChatService.instance.sendSignal(toUsername: peerUsername, payload: payload);
  }

  Future<void> _endLocally(String reason) async {
    await _cleanup();
    _finishEnded(reason);
  }

  void _startElapsedTimer() {
    _elapsedTimer?.cancel();
    elapsed.value = Duration.zero;
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      elapsed.value = elapsed.value + const Duration(seconds: 1);
    });
  }

  Future<void> _cleanup() async {
    _noAnswerTimer?.cancel();
    _pendingIce.clear();
    _remoteDescriptionSet = false;
    _elapsedTimer?.cancel();
    _autoResetTimer?.cancel();
    _autoResetTimer = null;
    _pendingOffer = null;
    incoming.value = false;
    unawaited(NotificationService.instance.cancelCall());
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
    try {
      await Helper.setSpeakerphoneOn(false);
    } catch (_) {}
    isMuted.value = false;
    isSpeakerOn.value = false;
    elapsed.value = Duration.zero;
  }
}
