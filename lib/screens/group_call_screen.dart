// Location: lib/screens/group_call_screen.dart
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../services/group_call_service.dart';
import '../theme/app_theme.dart';

/// Group call screen (v1.4.12): small-group mesh call, up to 4 other
/// members. Grid of remote videos + my preview, elapsed time, mute /
/// video / switch-camera / end. The service owns all WebRTC; this
/// widget only renders its state. When opened as the callee
/// (startAsCaller false), it shows Join / Decline first.
class GroupCallScreen extends StatefulWidget {
  const GroupCallScreen({
    super.key,
    required this.groupId,
    required this.groupName,
    required this.members,
    required this.isVideo,
    this.startAsCaller = false,
  });
  final String groupId;
  final String groupName;
  final List<String> members;
  final bool isVideo;
  final bool startAsCaller;

  @override
  State<GroupCallScreen> createState() => _GroupCallScreenState();
}

class _GroupCallScreenState extends State<GroupCallScreen> {
  final _svc = GroupCallService.instance;
  bool _starting = false;
  bool _accepted = false;

  @override
  void initState() {
    super.initState();
    _svc.status.addListener(_onStatus);
    if (widget.startAsCaller) {
      _accepted = true;
      _starting = true;
      _svc
          .startCall(
            groupId: widget.groupId,
            groupName: widget.groupName,
            members: widget.members,
            isVideo: widget.isVideo,
          )
          .then((ok) {
            if (!mounted) return;
            setState(() => _starting = false);
            if (!ok) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    _svc.lastError.isEmpty
                        ? 'Could not start the group call.'
                        : _svc.lastError,
                  ),
                ),
              );
              Navigator.maybePop(context);
            }
          });
    }
  }

  void _onStatus() {
    if (!mounted) return;
    if (_svc.status.value == GroupCallStatus.idle ||
        _svc.status.value == GroupCallStatus.ended) {
      Navigator.maybePop(context);
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _svc.status.removeListener(_onStatus);
    super.dispose();
  }

  String _format(Duration d) {
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Future<void> _leave() async {
    await _svc.hangup();
    if (mounted) Navigator.maybePop(context);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final status = _svc.status.value;
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop &&
            (status == GroupCallStatus.calling ||
                status == GroupCallStatus.connected)) {
          // Leaving the screen does NOT end the group call (same
          // rule as 1-1 calls, v1.4.12) — it keeps running, and the
          // Home banner returns to it.
        } else if (didPop && status == GroupCallStatus.incoming) {
          _svc.declineIncoming();
        }
      },
      child: Scaffold(
        backgroundColor: AppColors.pageDark,
        appBar: AppBar(
          backgroundColor: AppColors.pageDark,
          foregroundColor: Colors.white,
          title: Text(widget.groupName),
        ),
        body: _starting
            ? const Center(child: CircularProgressIndicator())
            : status == GroupCallStatus.incoming && !_accepted
            ? _incomingBody(scheme)
            : _callBody(scheme),
      ),
    );
  }

  Widget _incomingBody(ColorScheme scheme) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircleAvatar(
            radius: 44,
            backgroundColor: scheme.primaryContainer,
            child: const Icon(Icons.group_rounded, size: 40),
          ),
          const SizedBox(height: 16),
          Text(
            widget.groupName,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 20,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _svc.isVideo ? 'Incoming group video call' : 'Incoming group call',
            style: TextStyle(color: Colors.white.withValues(alpha: 0.7)),
          ),
          const SizedBox(height: 24),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              FilledButton.icon(
                onPressed: () async {
                  setState(() => _accepted = true);
                  final ok = await _svc.acceptIncoming();
                  if (!ok && mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          _svc.lastError.isEmpty
                              ? 'Could not join the call.'
                              : _svc.lastError,
                        ),
                      ),
                    );
                    Navigator.maybePop(context);
                  }
                },
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.green,
                  foregroundColor: Colors.white,
                ),
                icon: const Icon(Icons.call_rounded),
                label: const Text('Join'),
              ),
              const SizedBox(width: 12),
              FilledButton.icon(
                onPressed: () async {
                  await _svc.declineIncoming();
                  if (mounted) Navigator.maybePop(context);
                },
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.red,
                  foregroundColor: Colors.white,
                ),
                icon: const Icon(Icons.call_end_rounded),
                label: const Text('Decline'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _callBody(ColorScheme scheme) {
    final peers = _svc.peerUsernames;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: ValueListenableBuilder<Duration>(
            valueListenable: _svc.elapsed,
            builder: (_, d, __) => Text(
              _svc.status.value == GroupCallStatus.connected
                  ? _format(d)
                  : 'Calling…',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        Expanded(
          child: ValueListenableBuilder<int>(
            valueListenable: _svc.tick,
            builder: (_, __, ___) {
              final all = [...peers, '__me__'];
              return GridView.builder(
                padding: const EdgeInsets.all(12),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2,
                  crossAxisSpacing: 8,
                  mainAxisSpacing: 8,
                ),
                itemCount: all.length,
                itemBuilder: (context, i) {
                  final peer = all[i];
                  final isMe = peer == '__me__';
                  final renderer = isMe
                      ? _svc.localRenderer
                      : _svc.remoteRendererFor(peer);
                  final hasVideo =
                      renderer?.srcObject != null &&
                      (isMe ? _svc.isVideoOn.value : true);
                  return Container(
                    decoration: BoxDecoration(
                      color: AppColors.surfaceDark,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (hasVideo && renderer != null)
                          RTCVideoView(
                            renderer,
                            objectFit: RTCVideoViewObjectFit
                                .RTCVideoViewObjectFitCover,
                            mirror: isMe,
                          )
                        else
                          Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                CircleAvatar(
                                  backgroundColor: scheme.primaryContainer,
                                  child: Text(
                                    (isMe ? 'You' : peer).isEmpty
                                        ? '?'
                                        : (isMe ? 'Y' : peer[0].toUpperCase()),
                                    style: TextStyle(color: scheme.primary),
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  isMe ? 'You' : '@$peer',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        Positioned(
                          left: 8,
                          bottom: 8,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black54,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              isMe ? 'You' : '@$peer',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 24, top: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _roundBtn(
                icon: Icons.mic_off_rounded,
                active: _svc.isMuted.value,
                onTap: () async {
                  await _svc.toggleMute();
                  setState(() {});
                },
              ),
              const SizedBox(width: 12),
              if (widget.isVideo) ...[
                _roundBtn(
                  icon: Icons.videocam_off_rounded,
                  active: !_svc.isVideoOn.value,
                  onTap: () async {
                    await _svc.toggleVideo();
                    setState(() {});
                  },
                ),
                const SizedBox(width: 12),
                _roundBtn(
                  icon: Icons.switch_camera_rounded,
                  onTap: () => _svc.switchCamera(),
                ),
                const SizedBox(width: 12),
              ],
              _roundBtn(
                icon: Icons.call_end_rounded,
                background: Colors.red,
                onTap: _leave,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _roundBtn({
    required IconData icon,
    required VoidCallback onTap,
    bool active = false,
    Color? background,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 56,
        height: 56,
        decoration: BoxDecoration(
          color: background ?? (active ? Colors.white : Colors.white24),
          shape: BoxShape.circle,
        ),
        child: Icon(
          icon,
          color: background != null
              ? Colors.white
              : active
              ? Colors.black
              : Colors.white,
        ),
      ),
    );
  }
}
