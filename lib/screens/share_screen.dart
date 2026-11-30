import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:share_plus/share_plus.dart';

import '../services/chat_service.dart';
import '../services/share_service.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';

/// Screen Share + Camera Share from inside an inbox, WITHOUT a call.
///
/// Real WebRTC (ShareService), video-only — NO audio track, NO mic
/// permission, ever. The host gets a short-lived share link
/// (room id + password, 1 hour); the link dies the moment sharing
/// stops. The viewer pastes the link here (Join tab) and sees the
/// live video. The host can also send the link straight into the
/// chat so the other side can copy it from there.
///
/// Two tabs on one screen: Share (host — this phone shares) and Join
/// (viewer — watch someone else's share). When opened with a room id
/// + password (from a pasted link) it starts in Join mode and joins
/// at once.
class ShareScreen extends StatefulWidget {
  const ShareScreen({
    super.key,
    required this.chatName,
    required this.kind,
    this.peerUsername,
    this.roomId,
    this.password,
    this.hostUsername,
    this.initialJoin = false,
  });
  final String chatName;

  /// Which side this phone shares (host tab). Camera Share needs
  /// camera permission only; Screen Share asks Android for
  /// MediaProjection every time (system rule).
  final ShareKind kind;

  /// The 1-1 chat peer (host tab). Null for LINK MODE (inbox menu):
  /// no peer, anyone with the link can watch. Null for notes/groups
  /// too — sharing needs one real peer to signal to, or link mode.
  final String? peerUsername;

  /// Viewer entry: when both are given, the screen opens in Join
  /// mode and joins at once.
  final String? roomId;
  final String? password;
  final String? hostUsername;

  /// Open straight on the Join tab (inbox menu → "Join a share").
  final bool initialJoin;

  @override
  State<ShareScreen> createState() => _ShareScreenState();
}

class _ShareScreenState extends State<ShareScreen> {
  final _service = ShareService.instance;
  final _linkCtrl = TextEditingController();
  bool _joinMode = false;
  bool _busy = false;
  String? _error;
  Timer? _clock;

  bool get _isViewer => _joinMode;
  bool get _live => _service.state.value == ShareState.live;
  bool get _starting => _service.state.value == ShareState.starting;

  @override
  void initState() {
    super.initState();
    _service.ensureListening();
    _joinMode = widget.initialJoin;
    if (widget.roomId != null && widget.password != null) {
      _joinMode = true;
      _linkCtrl.text = ShareService.shareLink(widget.roomId!, widget.password!);
      WidgetsBinding.instance.addPostFrameCallback((_) => _joinFromLink());
    }
    _service.state.addListener(_onServiceChanged);
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  void _onServiceChanged() {
    if (!mounted) return;
    setState(() {
      if (_service.state.value == ShareState.error) {
        _error = _service.lastError.isEmpty
            ? 'Sharing failed. Try again.'
            : _service.lastError;
      }
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    _service.state.removeListener(_onServiceChanged);
    _linkCtrl.dispose();
    super.dispose();
  }

  String get _elapsedLabel {
    final d = _service.elapsed.value;
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Future<void> _startSharing() async {
    // peer == null is LINK MODE (inbox menu): no peer, anyone with
    // the link can watch. The service skips the invite signal.
    final peer = widget.peerUsername;
    setState(() {
      _busy = true;
      _error = null;
    });
    final session = await _service.startShare(
      peerUsername: peer,
      peerDisplayName: widget.chatName,
      kind: widget.kind,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (session == null) {
      setState(() => _error = _service.lastError.isEmpty
          ? 'Could not start sharing. Try again.'
          : _service.lastError);
    }
  }

  Future<void> _stopSharing() async {
    setState(() => _busy = true);
    await _service.stopShare();
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _joinFromLink() async {
    final parsed = ShareService.parseShareLink(_linkCtrl.text);
    if (parsed == null) {
      setState(() => _error =
          'That is not a share link. Paste the full link, starting with buraq://share/.');
      return;
    }
    // host may be unknown (link from a stranger): the server
    // answers /share/join with host_username, so join works anyway.
    final host = widget.hostUsername ?? widget.peerUsername ?? '';
    setState(() {
      _busy = true;
      _error = null;
    });
    final ok = await _service.joinShare(
      roomId: parsed.$1,
      password: parsed.$2,
      hostUsername: host,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) {
      setState(() => _error = _service.lastError.isEmpty
          ? 'Could not join. The link may have expired or been stopped.'
          : _service.lastError);
    }
  }

  Future<void> _copyLink() async {
    final link = _service.session?.link;
    if (link == null) return;
    await Clipboard.setData(ClipboardData(text: link));
    if (mounted) showInfoSnack(context, 'Share link copied.');
  }

  Future<void> _sendInviteInChat() async {
    final session = _service.session;
    final peer = widget.peerUsername;
    if (session == null || peer == null) return;
    final kindLabel =
        widget.kind == ShareKind.screen ? 'screen' : 'camera';
    ChatService.instance.send(
      toUsername: peer,
      text: 'Sharing my $kindLabel with you (live video, no audio): '
          '${session.link}\nOpen it from the chat menu: '
          'Screen / Camera Share → Join, then paste the link.',
    );
    if (mounted) {
      showInfoSnack(context, 'Invite sent in the chat.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isScreen = widget.kind == ShareKind.screen;
    return Scaffold(
      appBar: AppBar(
        title: Text(isScreen ? 'Screen Share' : 'Camera Share'),
      ),
      body: ResponsiveCenter(
        maxWidth: 600,
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(
                    value: false,
                    icon: Icon(Icons.ios_share, size: 18),
                    label: Text('Share'),
                  ),
                  ButtonSegment(
                    value: true,
                    icon: Icon(Icons.visibility_outlined, size: 18),
                    label: Text('Join'),
                  ),
                ],
                selected: {_joinMode},
                onSelectionChanged: _live || _starting
                    ? null
                    : (v) => setState(() {
                          _joinMode = v.first;
                          _error = null;
                        }),
              ),
              const SizedBox(height: 16),
              _videoBox(scheme, isScreen),
              const SizedBox(height: 12),
              if (_live) ...[
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.red,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: const Text(
                        'LIVE',
                        style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      _isViewer
                          ? 'Watching ${widget.chatName} · $_elapsedLabel'
                          : widget.peerUsername == null
                              ? 'Sharing to anyone with the link · $_elapsedLabel'
                              : 'Sharing to ${widget.chatName} · $_elapsedLabel',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Text(
                  'A live indicator stays visible while sharing — sharing is never hidden.',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12),
                ),
              ],
              if (!_isViewer) ...[
                const SizedBox(height: 12),
                Text(
                  widget.peerUsername == null
                      ? (isScreen
                          ? 'Sharing your screen — anyone with the link can watch. No call, no mic, no camera. Only your screen.'
                          : 'Sharing your camera — anyone with the link can watch. Video only. No microphone: no audio is sent at all.')
                      : (isScreen
                          ? 'Sharing your screen with ${widget.chatName} — no call, no mic, no camera. Only your screen.'
                          : 'Sharing your camera with ${widget.chatName} — video only. No microphone: no audio is sent at all.'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 12),
                Card(
                  color: Colors.orange.shade50,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      isScreen
                          ? 'Privacy warning: everything on your screen will be visible — notifications, other chats, photos, even OTP codes. Turn on Do Not Disturb and close private apps first. The other side can take a screenshot — no app can stop that.'
                          : 'Privacy warning: everything in front of your camera will be visible. The other side can take a screenshot or record with another phone — no app can stop that.',
                      style: const TextStyle(color: Colors.black87),
                    ),
                  ),
                ),
                if (!isScreen) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      const Chip(label: Text('Front camera')),
                      const Chip(
                        label: Text('No mic'),
                        avatar: Icon(Icons.mic_off, size: 16),
                      ),
                      ActionChip(
                        label: const Text('Switch camera'),
                        onPressed:
                            _live ? () => _service.switchCamera() : null,
                      ),
                    ],
                  ),
                ],
              ],
              if (_isViewer) ...[
                const SizedBox(height: 12),
                const Text(
                  'Paste the share link the other person sent you. '
                  'Video only — no audio is sent at all.',
                  style: TextStyle(fontSize: 14),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _linkCtrl,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Share link',
                    hintText: 'buraq://share/…?pwd=…',
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: TextStyle(color: scheme.error),
                ),
              ],
              const SizedBox(height: 20),
              if (!_live && !_starting) ...[
                if (_isViewer)
                  FilledButton.icon(
                    onPressed: _busy ? null : _joinFromLink,
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('Join share'),
                  )
                else
                  FilledButton.icon(
                    onPressed: _busy ? null : _startSharing,
                    icon: const Icon(Icons.play_arrow),
                    label: Text(
                      isScreen ? 'Start screen sharing' : 'Start camera sharing',
                    ),
                  ),
                if (_busy) ...[
                  const SizedBox(height: 8),
                  const Text(
                    'Starting… Android asks for permission first.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12),
                  ),
                ],
              ],
              if (_live) ...[
                if (!_isViewer && _service.session != null) ...[
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const Text(
                            'Share link — valid for 1 hour, dies when you stop.',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 8),
                          SelectableText(
                            _service.session!.link,
                            style: const TextStyle(fontSize: 13),
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: _copyLink,
                                  icon: const Icon(Icons.copy, size: 18),
                                  label: const Text('Copy link'),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: () => Share.share(
                                    _service.session!.link,
                                    subject: 'burak screen share',
                                  ),
                                  icon: const Icon(Icons.share, size: 18),
                                  label: const Text('Share…'),
                                ),
                              ),
                            ],
                          ),
                          if (widget.peerUsername != null) ...[
                            const SizedBox(height: 8),
                            OutlinedButton.icon(
                              onPressed: _sendInviteInChat,
                              icon: const Icon(Icons.send, size: 18),
                              label: Text(
                                'Send invite to ${widget.chatName} in chat',
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                FilledButton.icon(
                  onPressed: _busy ? null : _stopSharing,
                  style: FilledButton.styleFrom(
                    backgroundColor: scheme.error,
                    foregroundColor: scheme.onError,
                  ),
                  icon: const Icon(Icons.stop),
                  label: Text(_isViewer ? 'Leave share' : 'Stop sharing'),
                ),
              ],
              if (_starting) ...[
                const SizedBox(height: 8),
                const Center(child: CircularProgressIndicator()),
              ],
              if (_service.state.value == ShareState.ended) ...[
                const SizedBox(height: 12),
                const Text(
                  'Share ended. The link no longer works.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () {
                    _service.reset();
                    setState(() => _error = null);
                  },
                  child: const Text('Start again'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _videoBox(ColorScheme scheme, bool isScreen) {
    // Only build a video view once its renderer is initialised —
    // an uninitialised renderer in RTCVideoView closed the app.
    final showLocal =
        _live && !_isViewer && _service.renderersReady;
    final showRemote =
        _live && _isViewer && _service.renderersReady;
    return Container(
      height: 220,
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(16),
      ),
      clipBehavior: Clip.antiAlias,
      child: showLocal
          ? RTCVideoView(
              _service.localRenderer,
              mirror: widget.kind == ShareKind.camera,
            )
          : showRemote
              ? RTCVideoView(_service.remoteRenderer)
              : Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        isScreen
                            ? Icons.desktop_windows
                            : Icons.videocam,
                        size: 48,
                        color: Colors.white54,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _isViewer
                            ? 'No live video yet — join a share below.'
                            : 'Preview appears here once sharing starts.',
                        style: const TextStyle(color: Colors.white54),
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ),
                ),
    );
  }
}
