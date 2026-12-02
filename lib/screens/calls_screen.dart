// Location: lib/screens/calls_screen.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../services/api_client.dart';
import '../services/call_service.dart';
import '../services/local_db.dart';
import '../widgets/common.dart';

/// Real 1-1 WebRTC call screen. Everything lives in CallService —
/// this widget only renders its state. Opened from a chat's call
/// buttons, a visitor profile, or by Home when an offer arrives.
/// Back button mid-call hangs up (or declines an incoming call).
///
/// v1.1.26 redesign (Buraq style): off-black #1B1B1B gradient, never
/// pure black; big avatar WITH the peer's real photo; a status pill
/// (Ringing… / Calling… / Connecting… / timer) so the caller can
/// always tell whether the call went out; a pulsing ring around the
/// avatar while it rings; big LABELLED green Receive / red Decline
/// buttons; and — the user asked for it plainly — an OUTGOING video
/// call shows MY OWN CAMERA FULL SCREEN until the other side
/// answers, then remote full-screen + self as PiP.
class CallScreen extends StatefulWidget {
  const CallScreen({super.key});

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen>
    with SingleTickerProviderStateMixin {
  final _svc = CallService.instance;
  late final AnimationController _pulse;
  String? _peerAvatarUrl;
  bool _peerHasAvatar = false;

  @override
  void initState() {
    super.initState();
    _svc.status.addListener(_onStatus);
    // Rebuild when the renderers become ready or the peer starts
    // ringing (v1.1.34): both are state the status builder would
    // otherwise never see change.
    _svc.renderersReadyNotifier.addListener(_onMediaReady);
    _svc.peerRinging.addListener(_onMediaReady);
    // Pre-answer self preview (v1.1.35): rebuild the moment the
    // receiver's camera goes live, so the full-screen self view
    // appears while the call still rings.
    _svc.preAnswerPreviewNotifier.addListener(_onMediaReady);
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat();
    if (_svc.status.value == CallStatus.ended) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _leave());
    }
    _loadPeerAvatar();
  }

  /// The peer's photo: SQLite profile cache first (works offline),
  /// then a live getProfile when online. Never blocks the screen.
  Future<void> _loadPeerAvatar() async {
    final username = _svc.peerUsername;
    if (username.isEmpty) return;
    try {
      final cached = await LocalDb.instance.getProfileCached(username);
      if (cached != null && cached.hasAvatar && mounted) {
        setState(() {
          _peerHasAvatar = true;
          _peerAvatarUrl = ApiClient().avatarUrl(username);
        });
        return;
      }
    } catch (_) {}
    try {
      final data = await ApiClient().getProfile(username);
      final has = data['has_avatar'] as bool? ?? false;
      final display = data['display_name'] as String?;
      unawaited(
        LocalDb.instance.setProfile(
          CachedProfile(
            username: username,
            displayName: display,
            hasAvatar: has,
          ),
        ),
      );
      if (has && mounted) {
        setState(() {
          _peerHasAvatar = true;
          _peerAvatarUrl = ApiClient().avatarUrl(username);
        });
      }
    } catch (_) {}
  }

  void _onStatus() {
    if (!mounted) return;
    if (_svc.status.value == CallStatus.ended) {
      Future.delayed(const Duration(milliseconds: 900), () {
        if (mounted) _leave();
      });
    }
  }

  /// Renderers ready / peer ringing changed (v1.1.34): rebuild so
  /// the self camera and the "Ringing…" text appear when ready,
  /// not only when the call status changes.
  void _onMediaReady() {
    if (mounted) setState(() {});
  }

  void _leave() {
    if (!mounted) return;
    _svc.reset();
    Navigator.of(context).maybePop();
  }

  void _onPopped() {
    final s = _svc.status.value;
    if (s == CallStatus.calling || s == CallStatus.connected) {
      _svc.hangup();
    } else if (s == CallStatus.incoming) {
      _svc.declineIncoming();
    } else if (s == CallStatus.ended) {
      _svc.reset();
    }
  }

  String _format(Duration d) {
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Widget _roundButton({
    required IconData icon,
    required VoidCallback? onPressed,
    Color? background,
    Color? iconColor,
    double size = 56,
  }) {
    return SizedBox(
      width: size,
      height: size,
      child: Material(
        color: background ?? Colors.white.withValues(alpha: 0.15),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: Icon(icon, color: iconColor ?? Colors.white, size: 26),
        ),
      ),
    );
  }

  /// A round call button with a label underneath it, so the action
  /// is readable at a glance (Receive / Decline / End).
  Widget _labelledButton({
    required IconData icon,
    required String label,
    required Color background,
    required VoidCallback? onPressed,
    bool busy = false,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _roundButton(
          icon: busy ? Icons.hourglass_top_rounded : icon,
          background: background,
          onPressed: onPressed,
          size: 68,
        ),
        const SizedBox(height: 8),
        Text(label, style: const TextStyle(color: Colors.white, fontSize: 13)),
      ],
    );
  }

  Widget _avatar(double radius) {
    final scheme = Theme.of(context).colorScheme;
    return UserAvatar(
      name: _svc.peerDisplayName.isEmpty
          ? _svc.peerUsername
          : _svc.peerDisplayName,
      color: scheme.primary,
      radius: radius,
      imageUrl: _peerHasAvatar ? _peerAvatarUrl : null,
    );
  }

  /// Pulsing rings around the avatar while the call rings.
  Widget _pulsingAvatar(double radius) {
    return AnimatedBuilder(
      animation: _pulse,
      builder: (context, child) {
        final t = _pulse.value;
        return Stack(
          alignment: Alignment.center,
          children: [
            for (var i = 0; i < 2; i++)
              Container(
                width: radius * 2 + 28 * (((t + i * 0.5) % 1.0)),
                height: radius * 2 + 28 * (((t + i * 0.5) % 1.0)),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: Colors.white.withValues(
                      alpha: 0.35 * (1 - ((t + i * 0.5) % 1.0)),
                    ),
                    width: 2,
                  ),
                ),
              ),
            child!,
          ],
        );
      },
      child: _avatar(radius),
    );
  }

  /// Small status pill: "Ringing…", "Calling…", "Connecting…".
  Widget _statusPill(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: Colors.white.withValues(alpha: 0.9),
          fontSize: 13,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }

  static const _bgGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [Color(0xFF1B1B1B), Color(0xFF101012)],
  );

  @override
  void dispose() {
    _pulse.dispose();
    _svc.status.removeListener(_onStatus);
    _svc.renderersReadyNotifier.removeListener(_onMediaReady);
    _svc.peerRinging.removeListener(_onMediaReady);
    _svc.preAnswerPreviewNotifier.removeListener(_onMediaReady);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _onPopped();
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF1B1B1B),
        body: ValueListenableBuilder<CallStatus>(
          valueListenable: _svc.status,
          builder: (context, status, _) {
            final name = _svc.peerDisplayName.isEmpty
                ? _svc.peerUsername
                : _svc.peerDisplayName;
            switch (status) {
              case CallStatus.incoming:
                return _ringingBody(
                  scheme: scheme,
                  name: name,
                  subtitle: _svc.isVideo
                      ? 'Incoming video call'
                      : 'Incoming voice call',
                  accept: true,
                );
              case CallStatus.calling:
                // "Calling…" for an outgoing call, "Connecting…"
                // once the other side answered and ICE is working.
                // Callee answered + connecting (v1.1.35): the
                // normal in-call UI at once (remote full-screen +
                // self PiP) — the old ringing body showed MY camera
                // full-screen here, the "flash" in the video.
                if (_svc.wasAnswered && !_svc.iAmCaller) {
                  return _connectedBody(
                    scheme: scheme,
                    name: name,
                    connecting: true,
                  );
                }
                return _ringingBody(
                  scheme: scheme,
                  name: name,
                  subtitle: _svc.wasAnswered
                      ? 'Connecting…'
                      : (_svc.peerRinging.value ? 'Ringing…' : 'Calling…'),
                  accept: false,
                );
              case CallStatus.connected:
                return _connectedBody(scheme: scheme, name: name);
              case CallStatus.ended:
                return Container(
                  decoration: const BoxDecoration(gradient: _bgGradient),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _svc.endReason.isEmpty
                              ? 'Call ended'
                              : _svc.endReason,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (_svc.lastError.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 32),
                            child: Text(
                              _svc.lastError,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.7),
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              case CallStatus.idle:
                // Never a blank black screen: idle here means the
                // call is gone, so say so instead of showing nothing.
                return Container(
                  decoration: const BoxDecoration(gradient: _bgGradient),
                  child: const Center(
                    child: Text(
                      'Call ended',
                      style: TextStyle(color: Colors.white, fontSize: 17),
                    ),
                  ),
                );
            }
          },
        ),
      ),
    );
  }

  Widget _ringingBody({
    required ColorScheme scheme,
    required String name,
    required String subtitle,
    required bool accept,
  }) {
    // OUTGOING VIDEO: my own camera FULL SCREEN while it rings —
    // the caller sees themself until the other side answers, not
    // a black screen and not a tiny preview. After connect, the
    // remote video takes full screen and self becomes the PiP.
    // INCOMING VIDEO (v1.1.35): the same full-screen self view
    // while it rings — but only once the pre-answer preview is
    // live (CallService starts the front camera on the offer).
    // Until then the avatar shows, exactly as before.
    final showSelfFullScreen =
        _svc.isVideo &&
        _svc.renderersReady &&
        _svc.hasLocalVideo &&
        (!accept || _svc.preAnswerPreviewReady);
    return Container(
      decoration: const BoxDecoration(gradient: _bgGradient),
      child: Stack(
        children: [
          if (showSelfFullScreen)
            Positioned.fill(
              child: RTCVideoView(
                _svc.localRenderer,
                objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                mirror: true,
              ),
            ),
          if (showSelfFullScreen)
            Positioned.fill(
              child: Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.45),
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.65),
                    ],
                  ),
                ),
              ),
            ),
          SafeArea(
            child: Column(
              children: [
                const Spacer(),
                if (!showSelfFullScreen) _pulsingAvatar(56),
                const SizedBox(height: 20),
                Text(
                  name,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 26,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '@${_svc.peerUsername}',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.65),
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 16),
                _statusPill(subtitle),
                if (accept && _svc.lastError.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 32),
                    child: Text(
                      _svc.lastError,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.8),
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
                const Spacer(),
                ValueListenableBuilder<bool>(
                  valueListenable: _svc.accepting,
                  builder: (_, accepting, _) => Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (accept) ...[
                        _labelledButton(
                          icon: Icons.call_rounded,
                          label: accepting ? 'Connecting…' : 'Receive',
                          background: Colors.green,
                          busy: accepting,
                          onPressed: accepting
                              ? null
                              : () async {
                                  final ok = await _svc.acceptIncoming();
                                  if (!ok && mounted) {
                                    showInfoSnack(
                                      context,
                                      _svc.lastError.isEmpty
                                          ? 'Could not answer the call.'
                                          : _svc.lastError,
                                    );
                                  }
                                },
                        ),
                        const SizedBox(width: 56),
                      ],
                      _labelledButton(
                        icon: Icons.call_end_rounded,
                        label: accept ? 'Decline' : 'End',
                        background: Colors.red,
                        onPressed: () =>
                            accept ? _svc.declineIncoming() : _svc.hangup(),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 36),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _connectedBody({
    required ColorScheme scheme,
    required String name,
    bool connecting = false,
  }) {
    final video = _svc.isVideo;
    return Stack(
      children: [
        // Off-black backdrop behind everything: also what shows
        // while the remote video has no frames yet (connecting).
        Positioned.fill(
          child: Container(
            decoration: const BoxDecoration(gradient: _bgGradient),
          ),
        ),
        // Remote video, or a dark backdrop for voice calls. While
        // still connecting there is no remote frame yet, so the
        // backdrop (gradient) shows with the "Connecting…" pill.
        if (video)
          Positioned.fill(
            child: RTCVideoView(
              _svc.remoteRenderer,
              objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
            ),
          )
        else
          Positioned.fill(
            child: Container(
              decoration: const BoxDecoration(gradient: _bgGradient),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _avatar(56),
                    const SizedBox(height: 20),
                    Text(
                      name,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 24,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '@${_svc.peerUsername}',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.65),
                        fontSize: 14,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        // Name + timer on top.
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: SafeArea(
            child: Column(
              children: [
                const SizedBox(height: 8),
                if (video)
                  Text(
                    name,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                if (connecting) ...[
                  const SizedBox(height: 8),
                  _statusPill('Connecting…'),
                ],
                ValueListenableBuilder<Duration>(
                  valueListenable: _svc.elapsed,
                  builder: (_, d, _) => Text(
                    _format(d),
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.7),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        // Local preview, video calls only.
        if (video)
          Positioned(
            top: 76,
            right: 16,
            width: 108,
            height: 144,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: RTCVideoView(
                _svc.localRenderer,
                objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                mirror: true,
              ),
            ),
          ),
        // Controls at the bottom.
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 24, top: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  ValueListenableBuilder<bool>(
                    valueListenable: _svc.isMuted,
                    builder: (_, muted, _) => _roundButton(
                      icon: muted ? Icons.mic_off_rounded : Icons.mic_rounded,
                      onPressed: _svc.toggleMute,
                    ),
                  ),
                  const SizedBox(width: 20),
                  ValueListenableBuilder<bool>(
                    valueListenable: _svc.isSpeakerOn,
                    builder: (_, on, _) => _roundButton(
                      icon: on
                          ? Icons.volume_up_rounded
                          : Icons.phone_iphone_rounded,
                      onPressed: _svc.toggleSpeaker,
                    ),
                  ),
                  if (video) ...[
                    const SizedBox(width: 20),
                    _roundButton(
                      icon: Icons.cameraswitch_rounded,
                      onPressed: _svc.switchCamera,
                    ),
                  ],
                  const SizedBox(width: 20),
                  _roundButton(
                    icon: Icons.call_end_rounded,
                    background: Colors.red,
                    onPressed: () => _svc.hangup(),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
