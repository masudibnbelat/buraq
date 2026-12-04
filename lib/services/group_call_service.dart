// Location: lib/services/group_call_service.dart
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'auth_service.dart';
import 'chat_service.dart';
import 'turn_credentials.dart';

enum GroupCallStatus { idle, incoming, calling, connected, ended }

/// Small-group audio/video calls (v1.4.12): a mesh — one
/// PeerConnection per other member, reusing the existing 1-1 signal
/// channel (ChatService.sendSignal, kind 'group-offer' /
/// 'group-answer' / 'group-ice' / 'group-bye', all carrying the
/// group id). No server change: the server relays `signal` frames
/// live and opaque, exactly like 1-1 calls.
///
/// LIMITS (honest): mesh, so every member sends one stream per
/// other member — capped at 4 other members (5 people in the call).
/// A bigger group still starts, but only the first 4 members are
/// invited. Video is capped 640x480 @ 30 fps / ~850 kbps per sender
/// (same as 1-1 calls, v1.6.11). If nobody joins in 30 s the call ends.
class GroupCallService {
  GroupCallService._() {
    // The broadcast stream holds the subscription (never
    // cancelled — same as before, when the field was assigned
    // but never read).
    ChatService.instance.signals.listen(_onSignal);
  }
  static final GroupCallService instance = GroupCallService._();

  /// Same ICE as 1-1 calls (v1.4.39): [TurnCredentials] — Google
  /// STUN + Metered static-auth TURN, built fresh per peer so the
  /// 24 h credential is never stale. The old static
  /// `openrelayproject` pair stopped allocating, which broke group
  /// calls the same way it broke 1-1 calls.

  /// At most this many OTHER members in one group call.
  static const maxPeers = 4;

  final ValueNotifier<GroupCallStatus> status = ValueNotifier(
    GroupCallStatus.idle,
  );

  /// True when an offer arrived while idle — Home pushes the group
  /// call screen for it.
  final ValueNotifier<bool> incoming = ValueNotifier(false);

  final ValueNotifier<Duration> elapsed = ValueNotifier(Duration.zero);

  /// Bumps on every peer join/leave/track, so the grid rebuilds.
  final ValueNotifier<int> tick = ValueNotifier(0);

  final ValueNotifier<bool> isMuted = ValueNotifier(false);
  final ValueNotifier<bool> isVideoOn = ValueNotifier(true);

  final RTCVideoRenderer localRenderer = RTCVideoRenderer();

  String groupId = '';
  String groupName = '';

  /// Members of this call (from the initiator's offer). Used for
  /// the mesh step above.
  List<String> _knownMembers = [];

  /// Members of this call, for screens that open it (Home's
  /// incoming-group-call push).
  List<String> get knownMembers => List.unmodifiable(_knownMembers);
  bool isVideo = true;
  String lastError = '';

  final Map<String, _GroupPeer> _peers = {};

  /// ICE that arrived before its peer's PC existed (answer still
  /// being built). Moved into the peer's queue by [_peerFor] — a
  /// bare placeholder PC would have no onTrack/tracks, so early
  /// candidates are stored here instead of on a half-built peer.
  final Map<String, List<Map<String, dynamic>>> _earlyIce = {};
  MediaStream? _localStream;
  bool _renderersReady = false;
  Timer? _elapsedTimer;
  Timer? _noAnswerTimer;

  String get _me => AuthService.instance.username ?? '';

  List<String> get peerUsernames => _peers.keys.toList();

  RTCVideoRenderer? remoteRendererFor(String peer) =>
      _peers[peer]?.remoteRenderer;

  bool hasRemoteVideo(String peer) =>
      _peers[peer]?.remoteRenderer.srcObject != null;

  void _bump() => tick.value++;

  Future<void> _ensureLocalMedia() async {
    if (!_renderersReady) {
      await localRenderer.initialize();
      _renderersReady = true;
    }
    if (_localStream != null) {
      localRenderer.srcObject = _localStream;
      return;
    }
    _localStream = await navigator.mediaDevices.getUserMedia({
      'audio': true,
      'video': isVideo
          ? {
              'facingMode': 'user',
              'width': {'ideal': 640},
              'height': {'ideal': 480},
              'frameRate': {'ideal': 30},
            }
          : false,
    });
    localRenderer.srcObject = _localStream;
  }

  Future<void> _stopLocalMedia() async {
    for (final track in _localStream?.getTracks() ?? []) {
      try {
        await track.stop();
      } catch (_) {}
    }
    try {
      await _localStream?.dispose();
    } catch (_) {}
    _localStream = null;
    localRenderer.srcObject = null;
  }

  Future<_GroupPeer> _peerFor(String peer) async {
    final existing = _peers[peer];
    if (existing != null) return existing;
    final renderer = RTCVideoRenderer();
    await renderer.initialize();
    final pc = await createPeerConnection({
      'iceServers': TurnCredentials.iceServers(),
      'iceTransportPolicy': 'all',
      'sdpSemantics': 'unified-plan',
    });
    final p = _GroupPeer(peer: peer, pc: pc, remoteRenderer: renderer);
    _peers[peer] = p;
    // Early ICE for this peer (arrived before the PC existed).
    final early = _earlyIce.remove(peer);
    if (early != null) p.queuedIce.addAll(early);
    pc.onIceCandidate = (candidate) {
      if (candidate.candidate == null) return;
      _sendSignal(peer, {
        'kind': 'group-ice',
        'group_id': groupId,
        'candidate': candidate.toMap(),
        'from': _me,
      });
    };
    pc.onTrack = (event) {
      if (event.streams.isNotEmpty) {
        renderer.srcObject = event.streams[0];
        _bump();
      }
    };
    pc.onConnectionState = (state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _noAnswerTimer?.cancel();
        if (status.value == GroupCallStatus.calling ||
            status.value == GroupCallStatus.incoming) {
          status.value = GroupCallStatus.connected;
          _startElapsedTimer();
        }
        _bump();
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _removePeer(peer);
      }
    };
    if (_localStream != null) {
      for (final track in _localStream!.getTracks()) {
        final sender = await pc.addTrack(track, _localStream!);
        if (track.kind == 'video') {
          // Same sender cap as 1-1 calls (v1.6.11): ~850 kbps,
          // 30 fps, MAINTAIN_FRAMERATE. Best-effort — a failure
          // here must never break the call.
          try {
            final params = sender.parameters;
            final encodings = params.encodings;
            if (encodings != null && encodings.isNotEmpty) {
              encodings.first.maxBitrate = 850000;
              encodings.first.maxFramerate = 30;
              params.degradationPreference =
                  RTCDegradationPreference.MAINTAIN_FRAMERATE;
              await sender.setParameters(params);
            }
          } catch (_) {}
        }
      }
      // CODEC PREFERENCE (v1.6.11, same as 1-1 calls): H264 first
      // (hardware encode on most Android phones), VP8/VP9 as
      // fallback — libwebrtc silently drops codecs it does not
      // support. Runs here before this peer's createOffer.
      // Best-effort — a failure here must never break the call.
      try {
        final transceivers = await pc.getTransceivers();
        for (final t in transceivers) {
          if (t.sender.track?.kind == 'video') {
            await t.setCodecPreferences([
              RTCRtpCodecCapability(mimeType: 'video/H264', clockRate: 90000),
              RTCRtpCodecCapability(mimeType: 'video/VP8', clockRate: 90000),
              RTCRtpCodecCapability(mimeType: 'video/VP9', clockRate: 90000),
            ]);
          }
        }
      } catch (_) {}
    }
    return p;
  }

  Future<void> _flushPeerIce(_GroupPeer p) async {
    if (p.queuedIce.isEmpty) return;
    final queued = List<Map<String, dynamic>>.of(p.queuedIce);
    p.queuedIce.clear();
    for (final c in queued) {
      try {
        await p.pc.addCandidate(
          RTCIceCandidate(
            c['candidate'] as String?,
            c['sdpMid'] as String?,
            c['sdpMLineIndex'] as int?,
          ),
        );
      } catch (_) {}
    }
  }

  void _sendSignal(String to, Map<String, dynamic> payload) {
    if (to.isEmpty) return;
    ChatService.instance.sendSignal(toUsername: to, payload: payload);
  }

  /// Start a group call as the caller. Returns false when busy,
  /// offline, or media failed. Only the first [maxPeers] members
  /// (other than me) are invited.
  Future<bool> startCall({
    required String groupId,
    required String groupName,
    required List<String> members,
    required bool isVideo,
  }) async {
    if (status.value != GroupCallStatus.idle) {
      lastError = 'Already in a call.';
      return false;
    }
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
    this.groupId = groupId;
    this.groupName = groupName;
    this.isVideo = isVideo;
    lastError = '';
    _knownMembers = members;
    status.value = GroupCallStatus.calling;
    try {
      await _ensureLocalMedia();
    } catch (_) {
      lastError = 'Could not open the camera/mic. Check permissions.';
      await _cleanup();
      status.value = GroupCallStatus.idle;
      return false;
    }
    final invitees = members.where((m) => m != _me).take(maxPeers).toList();
    if (invitees.isEmpty) {
      lastError = 'Nobody else in this group to call.';
      await _cleanup();
      status.value = GroupCallStatus.idle;
      return false;
    }
    for (final peer in invitees) {
      try {
        final p = await _peerFor(peer);
        final offer = await p.pc.createOffer();
        await p.pc.setLocalDescription(offer);
        _sendSignal(peer, {
          'kind': 'group-offer',
          'group_id': groupId,
          'group_name': groupName,
          'sdp': offer.toMap(),
          'from': _me,
          'isVideo': isVideo,
          // Full member list: every invitee offers to the OTHER
          // invitees too, so the call is a real mesh (not a star
          // where only the initiator sees everyone).
          'members': invitees,
        });
      } catch (_) {}
    }
    _noAnswerTimer?.cancel();
    _noAnswerTimer = Timer(const Duration(seconds: 30), () {
      if (status.value == GroupCallStatus.calling) {
        _endLocally('No answer');
      }
    });
    _bump();
    return true;
  }

  /// Answer an incoming group offer (from the group call screen).
  Future<bool> acceptIncoming() async {
    if (status.value != GroupCallStatus.incoming) return false;
    _noAnswerTimer?.cancel();
    status.value = GroupCallStatus.calling;
    try {
      await _ensureLocalMedia();
    } catch (_) {
      lastError = 'Could not open the camera/mic. Check permissions.';
      await _cleanup();
      status.value = GroupCallStatus.idle;
      return false;
    }
    // One PC per pending offer, then answer each — and offer to
    // the OTHER invitees, so the call meshes (see _answerOffer).
    final pending = Map<String, Map<String, dynamic>>.of(_pendingOffers);
    _pendingOffers.clear();
    for (final entry in pending.entries) {
      await _answerOffer(entry.key, entry.value);
    }
    await _offerToOtherInvitees();
    _noAnswerTimer = Timer(const Duration(seconds: 30), () {
      if (status.value == GroupCallStatus.calling) {
        _endLocally('Could not connect');
      }
    });
    _bump();
    return true;
  }

  /// Answer one offer: build the peer PC, set the remote
  /// description, flush queued ICE, and send the answer.
  Future<void> _answerOffer(String peer, Map<String, dynamic> sdp) async {
    try {
      final p = await _peerFor(peer);
      await p.pc.setRemoteDescription(
        RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
      );
      p.remoteDescriptionSet = true;
      await _flushPeerIce(p);
      final answer = await p.pc.createAnswer();
      await p.pc.setLocalDescription(answer);
      _sendSignal(peer, {
        'kind': 'group-answer',
        'group_id': groupId,
        'sdp': answer.toMap(),
        'from': _me,
      });
    } catch (_) {}
  }

  /// Mesh step: after answering the initiator, offer to every
  /// other invitee (from the offer's member list) so they connect
  /// to me directly too — otherwise only the initiator would see
  /// everyone and invitees would never see each other.
  Future<void> _offerToOtherInvitees() async {
    final others = _knownMembers
        .where((m) => m != _me && !_peers.containsKey(m))
        .take(maxPeers)
        .toList();
    for (final peer in others) {
      try {
        final p = await _peerFor(peer);
        final offer = await p.pc.createOffer();
        await p.pc.setLocalDescription(offer);
        _sendSignal(peer, {
          'kind': 'group-offer',
          'group_id': groupId,
          'group_name': groupName,
          'sdp': offer.toMap(),
          'from': _me,
          'isVideo': isVideo,
          'members': _knownMembers,
        });
      } catch (_) {}
    }
  }

  /// Decline an incoming group call.
  Future<void> declineIncoming() async {
    final peers = _pendingOffers.keys.toList();
    for (final peer in peers) {
      _sendSignal(peer, {
        'kind': 'group-bye',
        'group_id': groupId,
        'from': _me,
      });
    }
    _pendingOffers.clear();
    incoming.value = false;
    await _cleanup();
    status.value = GroupCallStatus.idle;
  }

  /// Hang up (caller or joined member): tell every peer, then clean.
  Future<void> hangup() async {
    for (final peer in _peers.keys.toList()) {
      _sendSignal(peer, {
        'kind': 'group-bye',
        'group_id': groupId,
        'from': _me,
      });
    }
    await _cleanup();
    status.value = GroupCallStatus.ended;
    Future.delayed(const Duration(milliseconds: 1200), () {
      if (status.value == GroupCallStatus.ended) {
        status.value = GroupCallStatus.idle;
      }
    });
  }

  Future<void> toggleMute() async {
    final muted = !isMuted.value;
    for (final track in _localStream?.getAudioTracks() ?? []) {
      track.enabled = !muted;
    }
    isMuted.value = muted;
  }

  Future<void> toggleVideo() async {
    final on = !isVideoOn.value;
    for (final track in _localStream?.getVideoTracks() ?? []) {
      track.enabled = on;
    }
    isVideoOn.value = on;
  }

  Future<void> switchCamera() async {
    final tracks = _localStream?.getVideoTracks() ?? [];
    if (tracks.isNotEmpty) {
      try {
        await Helper.switchCamera(tracks.first);
      } catch (_) {}
    }
  }

  void _startElapsedTimer() {
    _elapsedTimer?.cancel();
    elapsed.value = Duration.zero;
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      elapsed.value = elapsed.value + const Duration(seconds: 1);
    });
  }

  Future<void> _endLocally(String reason) async {
    lastError = reason;
    await hangup();
  }

  Future<void> _removePeer(String peer) async {
    final p = _peers.remove(peer);
    if (p == null) return;
    try {
      await p.pc.close();
    } catch (_) {}
    // v1.9.5 — dispose too (see CallService._cleanup):
    // close() alone never restores MODE_NORMAL, so a peer
    // leaving could leave the phone stuck in call mode.
    try {
      await p.pc.dispose();
    } catch (_) {}
    try {
      await p.remoteRenderer.dispose();
    } catch (_) {}
    if (_peers.isEmpty && status.value == GroupCallStatus.connected) {
      await hangup();
      return;
    }
    _bump();
  }

  Future<void> _cleanup() async {
    _noAnswerTimer?.cancel();
    _elapsedTimer?.cancel();
    for (final p in _peers.values) {
      try {
        await p.pc.close();
      } catch (_) {}
      // v1.9.5 — dispose too (see CallService._cleanup):
      // close() alone never restores MODE_NORMAL.
      try {
        await p.pc.dispose();
      } catch (_) {}
      try {
        await p.remoteRenderer.dispose();
      } catch (_) {}
    }
    _peers.clear();
    _earlyIce.clear();
    _pendingOffers.clear();
    await _stopLocalMedia();
    incoming.value = false;
    elapsed.value = Duration.zero;
    isMuted.value = false;
    isVideoOn.value = true;
    groupId = '';
    groupName = '';
    _knownMembers = [];
    _bump();
  }

  // -- incoming signals ------------------------------------------------

  final Map<String, Map<String, dynamic>> _pendingOffers = {};

  Future<void> _onSignal(Map<String, dynamic> frame) async {
    final payload = frame['payload'] as Map<String, dynamic>?;
    if (payload == null) return;
    final kind = payload['kind'] as String? ?? '';
    if (!kind.startsWith('group-')) return;
    final from = (payload['from'] as String?)?.isNotEmpty == true
        ? payload['from'] as String
        : (frame['from_username'] as String?) ?? '';
    final gid = payload['group_id'] as String? ?? '';
    if (from.isEmpty || from == _me) return;
    switch (kind) {
      case 'group-offer':
        if (gid.isEmpty) return;
        final sdp = payload['sdp'] as Map<String, dynamic>?;
        if (sdp == null) return;
        // Already in THIS call (mesh step from another invitee):
        // answer at once instead of treating it as a new call.
        if (status.value != GroupCallStatus.idle && gid == groupId) {
          final members = (payload['members'] as List? ?? [])
              .map((e) => e.toString())
              .toList();
          if (members.isNotEmpty) _knownMembers = members;
          unawaited(_answerOffer(from, sdp));
          return;
        }
        if (status.value != GroupCallStatus.idle) return;
        groupId = gid;
        groupName = payload['group_name'] as String? ?? 'Group call';
        isVideo = payload['isVideo'] as bool? ?? true;
        final members = (payload['members'] as List? ?? [])
            .map((e) => e.toString())
            .toList();
        _knownMembers = members;
        _pendingOffers[from] = sdp;
        status.value = GroupCallStatus.incoming;
        incoming.value = true;
        _noAnswerTimer?.cancel();
        _noAnswerTimer = Timer(const Duration(seconds: 30), () {
          if (status.value == GroupCallStatus.incoming) {
            _pendingOffers.clear();
            incoming.value = false;
            status.value = GroupCallStatus.idle;
          }
        });
        _bump();
      case 'group-answer':
        if (gid != groupId) return;
        final p = _peers[from];
        final sdp = payload['sdp'] as Map<String, dynamic>?;
        if (p == null || sdp == null) return;
        try {
          await p.pc.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
          p.remoteDescriptionSet = true;
          await _flushPeerIce(p);
        } catch (_) {}
      case 'group-ice':
        if (gid != groupId) return;
        final candidate = payload['candidate'] as Map<String, dynamic>?;
        if (candidate == null) return;
        final p = _peers[from];
        if (p == null) {
          // No PC yet (answer still being built): hold the
          // candidate here — _peerFor moves it into the peer's
          // queue when the PC is created. Never dropped.
          (_earlyIce[from] ??= []).add(candidate);
          return;
        }
        if (!p.remoteDescriptionSet) {
          p.queuedIce.add(candidate);
          return;
        }
        try {
          await p.pc.addCandidate(
            RTCIceCandidate(
              candidate['candidate'] as String?,
              candidate['sdpMid'] as String?,
              candidate['sdpMLineIndex'] as int?,
            ),
          );
        } catch (_) {}
      case 'group-bye':
        if (gid != groupId) return;
        if (status.value == GroupCallStatus.incoming) {
          _pendingOffers.remove(from);
          if (_pendingOffers.isEmpty) {
            incoming.value = false;
            status.value = GroupCallStatus.idle;
          }
          _bump();
          return;
        }
        await _removePeer(from);
    }
  }
}

class _GroupPeer {
  _GroupPeer({
    required this.peer,
    required this.pc,
    required this.remoteRenderer,
  });
  final String peer;
  final RTCPeerConnection pc;
  final RTCVideoRenderer remoteRenderer;
  final List<Map<String, dynamic>> queuedIce = [];
  bool remoteDescriptionSet = false;
}
