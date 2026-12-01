import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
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
///
/// RINGTONE + MISSED CALL (v1.1.24): incoming calls ring in-app
/// (assets/ringtone.wav, looped) and outgoing calls play a ringback
/// (assets/ringback.wav) — the notification sound alone never rang
/// while the app was open. The caller sends a 'missed-call'
/// envelope when a call is never answered (30 s timeout, decline,
/// or hang-up while ringing); the server still covers the
/// offline-callee case, so the two never double.
class CallService {
  CallService._();
  static final CallService instance = CallService._();

  static const _stun = 'stun:stun.l.google.com:19302';

  /// ICE servers: Google STUN first, then Cloudflare + Google STUN
  /// (v1.1.24 — more STUN hosts raise the odds that at least one
  /// answers on a restrictive mobile network), then the free
  /// OpenRelay TURN (public demo credentials) for symmetric NAT /
  /// mobile data.
  static const _iceServers = <Map<String, dynamic>>[
    {'urls': _stun},
    {'urls': 'stun:stun.cloudflare.com:3478'},
    {'urls': 'stun:stun1.l.google.com:19302'},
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
    // TCP TURN (v1.1.30): mobile carriers often block TURN UDP, so
    // a UDP-only call connects on Wi-Fi and cuts on mobile data.
    // TCP on 80/443 looks like ordinary web traffic and gets
    // through far more often. Same free OpenRelay credentials.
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
  StreamSubscription<String>? _offlineSub;
  StreamSubscription<String>? _peerRingingSub;
  Timer? _noAnswerTimer;
  Timer? _elapsedTimer;
  Timer? _autoResetTimer;
  /// Renderers initialised — a ValueNotifier (v1.1.34) so
  /// CallScreen rebuilds the moment they are ready. The old plain
  /// bool was read once at build time: a screen built before
  /// _setupPeerConnection finished kept showing the avatar and
  /// never switched to the self camera.
  final ValueNotifier<bool> renderersReadyNotifier = ValueNotifier(false);

  /// In-app ringing (v1.1.24): one AudioPlayer, looped. Incoming
  /// calls play assets/ringtone.wav (two-tone ring) from the offer
  /// until accept/decline/timeout/hangup; outgoing calls play
  /// assets/ringback.wav (soft 440 Hz beeps) while status==calling.
  /// The notification sound is NOT enough — when the app is open
  /// CallScreen shows but nothing rang. Stopped on EVERY end path
  /// via _cleanup/_resetState; _stopRing is safe to call twice.
  ///
  /// ASSET PATH (verified v1.1.26 against audioplayers 6.8.1):
  /// AssetSource takes the name WITHOUT the 'assets/' prefix —
  /// AudioCache's default prefix IS 'assets/', so 'ringtone.wav'
  /// loads 'assets/ringtone.wav'. Passing 'assets/ringtone.wav'
  /// would look for 'assets/assets/ringtone.wav' and fail. The
  /// ringtone silence was the offer never arriving (listener only
  /// started in Home), not this path — do not "fix" it again.
  final AudioPlayer _ringPlayer = AudioPlayer();

  /// True while acceptIncoming() is running (getUserMedia +
  /// answer). CallScreen shows a spinner and blocks double taps —
  /// the old code ran it synchronously with no loading state, so
  /// a slow camera start felt like a dead Receive button.
  final ValueNotifier<bool> accepting = ValueNotifier(false);

  /// True once the peer's answer arrived (caller side). A missed
  /// call is only sent when the call was never answered — no-answer
  /// timeout, decline, or hang-up while still ringing.
  bool _wasAnswered = false;

  /// True once the peer answered (caller) or I answered (callee):
  /// the call is past ringing and is connecting. CallScreen shows
  /// "Connecting…" instead of "Calling…" for this state.
  bool get wasAnswered => _wasAnswered;

  /// True when the server rang the peer via push (v1.1.30,
  /// 'signal_ringing'): the pending call is stored server-side, so
  /// on no-answer timeout / hangup-before-answer the caller sends
  /// 'cancel' and the server turns it into the missed-call row —
  /// sending a missed-call envelope as well would double it.
  /// Reset in startCall and in _resetState/_cleanup.
  bool _peerRangViaPush = false;

  /// True once the callee's phone started ringing (v1.1.34
  /// 'ringing' signal): CallScreen shows "Ringing…" instead of
  /// "Calling…" so the caller can see the call actually went
  /// through. Reset in startCall and in _resetState/_cleanup.
  final ValueNotifier<bool> peerRinging = ValueNotifier(false);

  /// Why getUserMedia failed, when it did ('' = no failure yet).
  /// Set inside _setupPeerConnection so startCall/acceptIncoming
  /// can surface a clear message instead of the generic one.
  String _mediaError = '';

  String get _myUsername => AuthService.instance.username ?? '';

  /// True once the video renderers are initialised (CallScreen
  /// must not build an RTCVideoView before this).
  bool get renderersReady => renderersReadyNotifier.value;

  /// True when a local camera track exists (video calls) — the
  /// self-preview can be shown.
  bool get hasLocalVideo =>
      _localStream != null && _localStream!.getVideoTracks().isNotEmpty;

  /// Start listening for incoming calls. Called by Home at login and
  /// by startCall; safe to call twice.
  void ensureListening() {
    _signalSub ??= ChatService.instance.signals.listen(_onSignal);
    // Server says the peer I signalled is offline (new frame — an
    // old server never sends it, so this is purely defensive):
    // end a still-ringing call at once instead of ringing into the
    // void for 30 s. No missed-call envelope here — the server
    // already stores one for offline callees.
    _offlineSub ??= ChatService.instance.peerOffline.listen((to) {
      if (status.value == CallStatus.calling && to == peerUsername) {
        unawaited(_endLocally('User is offline'));
      }
    });
    // Server rang the peer via push (v1.1.30): the peer was offline
    // at offer time, the pending call is stored server-side, and
    // the 30 s no-answer timer keeps running — the call still ends
    // at the timeout, but as a 'cancel' (server makes the
    // missed-call row), never as a missed-call envelope.
    _peerRingingSub ??= ChatService.instance.peerRinging.listen((to) {
      if (status.value == CallStatus.calling && to == peerUsername) {
        _peerRangViaPush = true;
      }
    });
  }

  /// Loop one of the bundled ring sounds until _stopRing. A failure
  /// is logged (print — release-visible) instead of swallowed silently — the old
  /// silent catch is why a missing/failed ringtone could never be
  /// diagnosed. A silent call is still better than a crashed one.
  Future<void> _playRing(String asset) async {
    try {
      await _ringPlayer.stop();
      await _ringPlayer.setVolume(1.0);
      await _ringPlayer.setReleaseMode(ReleaseMode.loop);
      await _ringPlayer.play(AssetSource(asset));
    } catch (e) {
      print('Buraq: ringtone failed ($asset): $e');
    }
  }

  Future<void> _stopRing() async {
    try {
      await _ringPlayer.stop();
    } catch (_) {}
  }

  /// Outgoing call. Returns false when busy, when the socket is
  /// down (the signal would be silently dropped — refuse at once
  /// instead of opening a CallScreen that can never connect), or
  /// when the media setup failed (no mic/camera permission) — the
  /// caller must not open the call screen then.
  Future<bool> startCall({
    required String peerUsername,
    required String peerDisplayName,
    required bool isVideo,
  }) async {
    if (status.value != CallStatus.idle) {
      lastError = 'Already in a call.';
      return false;
    }
    // Socket down: the old code refused at once, so a call tapped
    // right after the app woke (socket still reconnecting) always
    // failed with "No connection" — the user saw "call jay e na".
    // Try to reconnect and wait up to ~5s for the handshake first.
    if (!ChatService.instance.isConnected) {
      ChatService.instance.reconnectIfNeeded();
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!ChatService.instance.isConnected &&
          DateTime.now().isBefore(deadline)) {
        await Future.delayed(const Duration(milliseconds: 250));
      }
    }
    if (!ChatService.instance.isConnected) {
      lastError = 'No connection — check internet and try again';
      return false;
    }
    ensureListening();
    this.peerUsername = peerUsername;
    this.peerDisplayName = peerDisplayName;
    this.isVideo = isVideo;
    endReason = '';
    lastError = '';
    _wasAnswered = false;
    _peerRangViaPush = false;
    peerRinging.value = false;
    _mediaError = '';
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
      // Ringback while it rings — "Calling…" is now audible.
      unawaited(_playRing('ringback.wav'));
      _noAnswerTimer?.cancel();
      _noAnswerTimer = Timer(_noAnswerTimeout, () {
        if (status.value == CallStatus.calling) {
          // Never answered: the callee gets a missed-call row
          // (the server only creates one when the callee is
          // offline, so this is the online no-answer case) —
          // UNLESS the peer rang via push (v1.1.30): then the
          // pending call is stored server-side, so send 'cancel'
          // and let the server make the missed-call row. Sending
          // a missed-call envelope as well would double it.
          if (!_wasAnswered) {
            if (_peerRangViaPush) {
              _sendSignal({'kind': 'cancel', 'from': _myUsername});
            } else {
              _sendMissedCall();
            }
          }
          _endLocally(
            _wasAnswered ? 'Call failed — check connection' : 'No answer',
          );
        }
      });
      return true;
    } catch (_) {
      lastError = _mediaError.isNotEmpty
          ? _mediaError
          : 'Could not start the call. Check mic/camera permission.';
      await _cleanup();
      status.value = CallStatus.idle;
      return false;
    }
  }

  /// Accept the pending incoming offer. Returns false on failure.
  /// While it runs, [accepting] is true (CallScreen spinner). On
  /// failure the screen stays up with [lastError] — the old code
  /// dropped status to idle, the screen died, and the user felt
  /// the Receive button did nothing.
  Future<bool> acceptIncoming() async {
    if (status.value != CallStatus.incoming || _pendingOffer == null) {
      lastError = 'No incoming call to answer.';
      return false;
    }
    accepting.value = true;
    try {
      return await _acceptIncomingInner();
    } finally {
      accepting.value = false;
    }
  }

  Future<bool> _acceptIncomingInner() async {
    incoming.value = false;
    lastError = '';
    _mediaError = '';
    // Answered — the ringtone and the persistent incoming-call
    // notification both go away.
    unawaited(_stopRing());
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
      // I answered: past ringing now, so the screen says
      // "Connecting…" and a timeout from here is a connection
      // failure, never a missed call.
      _wasAnswered = true;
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
          // I answered, so this is a connection failure, not a
          // no-answer — and NOT a missed call (I picked up).
          _endLocally('Call failed — check connection');
        }
      });
      return true;
    } catch (_) {
      lastError = _mediaError.isNotEmpty
          ? _mediaError
          : 'Could not answer the call. Check mic/camera permission.';
      // Keep the offer + incoming state so the user can tap
      // Receive again (and sees lastError on the screen). The old
      // code ran _cleanup() + status idle here, which blanked the
      // CallScreen while leaving it on the stack — the button
      // felt dead. Only tear down the half-built peer connection.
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
      status.value = CallStatus.incoming;
      incoming.value = true;
      return false;
    }
  }

  /// Decline an incoming call (tells the caller).
  void declineIncoming() {
    if (status.value != CallStatus.incoming) return;
    incoming.value = false;
    unawaited(_stopRing());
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
    // Hanging up while still ringing, never answered: the callee
    // gets a missed-call row (same as no-answer / decline).
    final wasRingingUnanswered =
        status.value == CallStatus.calling && !_wasAnswered;
    if (wasLive && peerUsername.isNotEmpty) {
      ChatService.instance.sendSignal(
        toUsername: peerUsername,
        payload: {'kind': 'hangup', 'from': _myUsername},
      );
    }
    // Hanging up while still ringing, never answered: the callee
    // gets a missed-call row — UNLESS the peer rang via push
    // (v1.1.30): then send 'cancel' instead and let the server
    // make the row, or it would appear twice.
    if (wasRingingUnanswered) {
      if (_peerRangViaPush) {
        _sendSignal({'kind': 'cancel', 'from': _myUsername});
      } else {
        _sendMissedCall();
      }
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
    _wasAnswered = false;
    _peerRangViaPush = false;
    peerRinging.value = false;
    _mediaError = '';
    unawaited(_stopRing());
    status.value = CallStatus.idle;
    peerUsername = '';
    peerDisplayName = '';
    endReason = '';
    _pendingOffer = null;
    incoming.value = false;
  }

  /// Caller-side missed call, sent as a normal 'missed-call'
  /// envelope through ChatService.send — it flows through the
  /// EXISTING Home/ChatScreen handling (system row + chat-list
  /// entry), exactly like the server-stored one for offline
  /// callees. Only the caller sends it; the callee never inserts
  /// anything locally (that would double the row), and the
  /// server-offline case is already covered by the server.
  /// Queued in the outbox if the socket is down, so it still
  /// arrives on reconnect.
  void _sendMissedCall() {
    if (peerUsername.isEmpty) return;
    ChatService.instance.send(
      toUsername: peerUsername,
      kind: 'missed-call',
      text: isVideo ? 'Missed video call' : 'Missed voice call',
    );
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
    if (!renderersReadyNotifier.value) {
      await localRenderer.initialize();
      await remoteRenderer.initialize();
      renderersReadyNotifier.value = true;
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
        // Connected — the ringback stops now.
        unawaited(_stopRing());
        if (status.value == CallStatus.calling ||
            status.value == CallStatus.incoming) {
          status.value = CallStatus.connected;
          _startElapsedTimer();
        }
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        // ICE gave up (STUN/TURN unreachable — the prime suspect
        // for "answer does not connect" on real phones). Say so
        // plainly on the ended screen instead of going black.
        _endLocally('Call failed — check connection');
      }
    };
    // ICE connection-state logging (v1.1.30): the next
    // connect-then-cut failure is diagnosed from the log — e.g.
    // stuck at `checking` = no usable candidate pair (TURN
    // blocked), `disconnected`/`failed` after `connected` = the
    // network dropped the pair. No behaviour change.
    _pc!.onIceConnectionState = (state) {
      print('Buraq: ICE connection state: $state');
    };
    // getUserMedia is the step that fails when the camera/mic
    // permission is denied (video calls especially — no camera, no
    // call). Record WHY it failed so startCall/acceptIncoming can
    // say it plainly instead of the generic "check mic/camera".
    // No permission_handler dependency: the message tells the user
    // exactly where to fix it (Buraq's app settings).
    try {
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
    } catch (_) {
      _mediaError = isVideo
          ? 'Camera unavailable — allow camera permission in Buraq\'s app settings'
          : 'Microphone unavailable — allow microphone permission in Buraq\'s app settings';
      rethrow;
    }
    localRenderer.srcObject = _localStream;
    // DIAG (v1.1.34): proves the camera track exists at all — a
    // black self-view with hasLocalVideo=false means getUserMedia
    // gave audio only; true + black means the track has no frames.
    print('Buraq: local video track: $hasLocalVideo');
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
    // DIAG (v1.1.32): release-visible — proves the offer/answer/ICE
    // frame reached this phone at all (SDP never logged).
    print('Buraq: signal frame kind=$kind');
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
        // A previous call that ended with no screen open leaves
        // status at `ended` for ~1.5s (auto-reset timer). An offer
        // in that window used to be auto-declined — the caller
        // heard "declined" for a call that never rang. Treat
        // `ended` as idle: the old call is over.
        if (status.value == CallStatus.ended) {
          _autoResetTimer?.cancel();
          _autoResetTimer = null;
          _resetState();
        }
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
        // In-app ringtone, looped until accept/decline/timeout/
        // hangup (stopped in _cleanup/_resetState on every path).
        // The notification sound alone never rings while the app
        // is open — this is what the user actually hears.
        unawaited(_playRing('ringtone.wav'));
        // Tell the caller my phone is ringing (v1.1.34): their
        // screen switches from "Calling…" to "Ringing…", so they
        // can see the call went through. The server forwards
        // unknown signal kinds like 'ice'/'answer', so no server
        // change is needed; an old caller just ignores it.
        ChatService.instance.sendSignal(
          toUsername: from,
          payload: {'kind': 'ringing', 'from': _myUsername},
        );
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
        // The peer picked up — from here a timeout/failure is a
        // connection problem, never a missed call.
        _wasAnswered = true;
        try {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
          _remoteDescriptionSet = true;
          await _flushPendingIce();
        } catch (_) {}
      case 'ringing':
        // The callee's phone started ringing (v1.1.34). Only the
        // caller cares: their screen switches from "Calling…" to
        // "Ringing…", so they can see the call went through.
        if (status.value == CallStatus.calling) {
          peerRinging.value = true;
          print('Buraq: peer is ringing');
        }
        break;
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
        // Declined while still ringing, never answered: the callee
        // gets a missed-call row. (A hangup after connecting, or
        // after an answer, is not a missed call.)
        if (kind == 'decline' &&
            status.value == CallStatus.calling &&
            !_wasAnswered) {
          _sendMissedCall();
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
    _wasAnswered = false;
    _peerRangViaPush = false;
    peerRinging.value = false;
    incoming.value = false;
    unawaited(_stopRing());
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
