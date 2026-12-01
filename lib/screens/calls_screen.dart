import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../services/call_service.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';

/// Calls tab, Signal-style: a "Create a Call Link" row on top, then
/// the call history (EMPTY until real calls exist — no fake rows).
/// Real calls are WebRTC 1-1 (P2P) in Phase 3. The call screen below
/// is only ever opened for a real person from a real chat.
class CallsScreen extends StatelessWidget {
  const CallsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Calls')),
      body: ResponsiveCenter(
        maxWidth: 720,
        padding: 0,
        child: ListView(
          padding: const EdgeInsets.only(top: 8, bottom: 16),
          children: [
            ListTile(
              leading: CircleAvatar(
                backgroundColor: scheme.primaryContainer,
                child: Icon(
                  Icons.link_rounded,
                  color: scheme.onPrimaryContainer,
                ),
              ),
              title: const Text(
                'Create a Call Link',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: const Text('Share a link anyone can join'),
              trailing: Icon(
                Icons.chevron_right_rounded,
                color: scheme.onSurfaceVariant,
              ),
              onTap: () => showInfoSnack(
                context,
                'Call links are coming soon (Phase 3).',
              ),
            ),
            const Divider(),
            // No call history yet — real calls will list here.
            Padding(
              padding: const EdgeInsets.only(top: 48),
              child: Column(
                children: [
                  Icon(
                    Icons.call_outlined,
                    size: 48,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'No calls yet',
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontSize: 15,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Calls you make will appear here.',
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Real 1-1 WebRTC call screen. Everything lives in CallService —
/// this widget only renders its state. Opened from a chat's call
/// buttons, a visitor profile, or by Home when an offer arrives.
/// Back button mid-call hangs up (or declines an incoming call).
class CallScreen extends StatefulWidget {
  const CallScreen({super.key});

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  final _svc = CallService.instance;

  @override
  void initState() {
    super.initState();
    _svc.status.addListener(_onStatus);
    if (_svc.status.value == CallStatus.ended) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _leave());
    }
  }

  void _onStatus() {
    if (!mounted) return;
    if (_svc.status.value == CallStatus.ended) {
      Future.delayed(const Duration(milliseconds: 900), () {
        if (mounted) _leave();
      });
    }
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

  Widget _avatar(double radius) {
    final scheme = Theme.of(context).colorScheme;
    return UserAvatar(
      name: _svc.peerDisplayName.isEmpty
          ? _svc.peerUsername
          : _svc.peerDisplayName,
      color: scheme.primary,
      radius: radius,
    );
  }

  @override
  void dispose() {
    _svc.status.removeListener(_onStatus);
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
        backgroundColor: Colors.black,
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
                return _ringingBody(
                  scheme: scheme,
                  name: name,
                  subtitle: 'Calling…',
                  accept: false,
                );
              case CallStatus.connected:
                return _connectedBody(scheme: scheme, name: name);
              case CallStatus.ended:
                return Center(
                  child: Text(
                    _svc.endReason.isEmpty ? 'Call ended' : _svc.endReason,
                    style: const TextStyle(color: Colors.white, fontSize: 17),
                  ),
                );
              case CallStatus.idle:
                return const SizedBox.shrink();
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
    // Outgoing video call: show the self camera preview (same
    // 108x144 rounded PiP as the connected screen) once the local
    // stream exists — the caller should see themself while it
    // rings, not a black screen.
    final showSelfPreview =
        !accept && _svc.isVideo && _svc.renderersReady && _svc.hasLocalVideo;
    return SafeArea(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (showSelfPreview) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: SizedBox(
                width: 108,
                height: 144,
                child: RTCVideoView(
                  _svc.localRenderer,
                  objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                  mirror: true,
                ),
              ),
            ),
            const SizedBox(height: 20),
          ] else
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
          const SizedBox(height: 8),
          Text(
            subtitle,
            style: TextStyle(color: Colors.white.withValues(alpha: 0.7)),
          ),
          const SizedBox(height: 64),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (accept) ...[
                _roundButton(
                  icon: Icons.call_rounded,
                  background: Colors.green,
                  onPressed: () async {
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
                  size: 64,
                ),
                const SizedBox(width: 48),
              ],
              _roundButton(
                icon: Icons.call_end_rounded,
                background: Colors.red,
                onPressed: () =>
                    accept ? _svc.declineIncoming() : _svc.hangup(),
                size: 64,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _connectedBody({required ColorScheme scheme, required String name}) {
    final video = _svc.isVideo;
    return Stack(
      children: [
        // Remote video, or a dark backdrop for voice calls.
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
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xFF1B1B1B), Color(0xFF141416)],
                ),
              ),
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
