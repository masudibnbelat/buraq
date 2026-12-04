// Location: lib/screens/share_screen.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:share_plus/share_plus.dart';

import '../services/chat_service.dart';
import '../services/share_service.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';

/// Screen Share + Camera Share from inside an inbox, WITHOUT a call.
///
/// Real WebRTC (ShareService), video-only — NO audio track, NO mic
/// permission, ever. The host gets a share link (room id +
/// password) that works until the host stops sharing. The viewer
/// pastes the link here (Join tab) and sees the live video.
///
/// Redesign (v1.4.12): the old screen was a long wall of text and
/// buttons and the share itself never showed video — the viewer got
/// a black LIVE box (ICE candidates were dropped before the remote
/// description, see ShareService) and the peer never knew a share
/// was waiting (the invite notifier was never read). Now:
/// * One big preview area with a LIVE badge + timer, and a real
///   "Connecting…" state when the video has not arrived yet —
///   never a silent black box.
/// * One short status line per state, no paragraphs.
/// * Starting a share with a peer sends the link into the chat at
///   once AND raises a Join banner on the peer's Home, so the peer
///   can actually join. Links in chat are tappable too.
/// * The link never expires on its own (server TTL is 10 years,
///   v0.6.4 also backs the session up at creation so a server
///   restart does not kill it) — it dies only on Stop/revoke.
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
  /// no peer, anyone with the link can watch.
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
  bool _inviteSent = false;
  Timer? _clock;
  Timer? _endedPopTimer;

  /// v1.4.18: the viewer must see the WHOLE shared screen /
  /// camera — v1.4.14 used cover fit, which cropped the frame
  /// (on a wide screen a portrait camera was stretched/cropped,
  /// same bug as the browser viewer). Tap the video (or the
  /// fullscreen button) to go immersive (no AppBar, no buttons,
  /// system UI hidden); tap again to come back. The video uses
  /// contain fit: as large as the screen allows, whole frame
  /// visible, nothing cropped or stretched.
  bool _fullscreen = false;

  bool get _isViewer => _joinMode;
  bool get _live => _service.state.value == ShareState.live;
  bool get _starting => _service.state.value == ShareState.starting;

  /// Viewer is live but no remote track has arrived yet — the old
  /// black box. Shows "Connecting…" instead of pretending it works.
  bool get _waitingForVideo =>
      _live && _isViewer && _service.remoteRenderer.srcObject == null;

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
    // v1.4.14: a VIEWER whose share ended (host pressed Stop, or
    // the host vanished) must CLOSE, not sit on a frozen frame or
    // a dead "Share ended" page. Show the ended line briefly,
    // then pop back to the chat automatically.
    if (_service.state.value == ShareState.ended &&
        _isViewer &&
        _endedPopTimer == null) {
      _exitFullscreen();
      _endedPopTimer = Timer(const Duration(milliseconds: 1500), () {
        if (!mounted) return;
        if (_service.state.value == ShareState.ended) {
          _service.reset();
          Navigator.of(context).maybePop();
        }
      });
    }
    setState(() {
      if (_service.state.value == ShareState.error) {
        _error = _service.lastError.isEmpty
            ? 'Sharing failed. Try again.'
            : _service.lastError;
      }
    });
  }

  void _toggleFullscreen() {
    if (!_live) return;
    setState(() => _fullscreen = !_fullscreen);
    if (_fullscreen) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  void _exitFullscreen() {
    if (!_fullscreen) return;
    _fullscreen = false;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  @override
  void dispose() {
    _clock?.cancel();
    _endedPopTimer?.cancel();
    _exitFullscreen();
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
    final peer = widget.peerUsername;
    setState(() {
      _busy = true;
      _error = null;
      _inviteSent = false;
    });
    final session = await _service.startShare(
      peerUsername: peer,
      peerDisplayName: widget.chatName,
      kind: widget.kind,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (session == null) {
      setState(
        () => _error = _service.lastError.isEmpty
            ? 'Could not start sharing. Try again.'
            : _service.lastError,
      );
      return;
    }
    // The peer gets the link in the chat at once + a Join banner
    // on their Home (v1.4.12) — previously the host had to find
    // and tap "Send invite" by hand, so the peer never knew.
    if (peer != null) {
      await _sendInviteInChat();
      if (mounted) setState(() => _inviteSent = true);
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
      setState(
        () => _error =
            'That is not a share link. Paste the full link, starting with https://…/share/ or buraq://share/.',
      );
      return;
    }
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
      setState(
        () => _error = _service.lastError.isEmpty
            ? 'Could not join. The link may have been stopped.'
            : _service.lastError,
      );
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
    final kindLabel = widget.kind == ShareKind.screen ? 'screen' : 'camera';
    ChatService.instance.send(
      toUsername: peer,
      text:
          'Sharing my $kindLabel with you (live video, no audio): '
          '${session.link}',
    );
    if (mounted) {
      showInfoSnack(context, 'Invite sent in the chat.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isScreen = widget.kind == ShareKind.screen;
    // FULLSCREEN (v1.4.14): only the video, edge to edge. Tap
    // anywhere to come back to the controls.
    if (_fullscreen && _live) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: GestureDetector(
          onTap: _toggleFullscreen,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_service.renderersReady &&
                  ((!_isViewer && _service.localRenderer.srcObject != null) ||
                      (_isViewer && _service.remoteRenderer.srcObject != null)))
                RTCVideoView(
                  _isViewer ? _service.remoteRenderer : _service.localRenderer,
                  objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                  mirror: !_isViewer && widget.kind == ShareKind.camera,
                )
              else
                const Center(
                  child: Text(
                    'Connecting…',
                    style: TextStyle(color: Colors.white54),
                  ),
                ),
              Positioned(
                top: 12,
                left: 12,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.red,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    'LIVE · $_elapsedLabel',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 12,
                right: 12,
                child: IconButton(
                  onPressed: _toggleFullscreen,
                  icon: const Icon(
                    Icons.fullscreen_exit_rounded,
                    color: Colors.white,
                  ),
                  tooltip: 'Exit fullscreen',
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(isScreen ? 'Screen Share' : 'Camera Share')),
      body: ResponsiveCenter(
        maxWidth: 600,
        padding: 0,
        child: ListView(
          padding: EdgeInsets.all(Responsive.horizontalPadding(context)),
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
            _previewBox(scheme, isScreen),
            const SizedBox(height: 12),
            // One short status line per state.
            Center(
              child: Text(
                _live
                    ? _isViewer
                          ? 'Watching ${widget.chatName} · $_elapsedLabel'
                          : widget.peerUsername == null
                          ? 'Sharing to anyone with the link · $_elapsedLabel'
                          : 'Sharing to ${widget.chatName} · $_elapsedLabel'
                    : _starting
                    ? 'Starting…'
                    : _isViewer
                    ? 'Paste a share link to watch.'
                    : 'Live · anyone with the link can watch — in the app or any browser.',
                style: Theme.of(context).textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
            ),
            if (_live && !_isViewer && _inviteSent) ...[
              const SizedBox(height: 6),
              const Center(
                child: Text(
                  'Invite sent in the chat.',
                  style: TextStyle(fontSize: 13),
                ),
              ),
            ],
            if (!_isViewer && !isScreen && _live) ...[
              const SizedBox(height: 12),
              Center(
                child: Wrap(
                  spacing: 8,
                  children: [
                    const Chip(label: Text('Front camera')),
                    const Chip(
                      label: Text('No mic'),
                      avatar: Icon(Icons.mic_off, size: 16),
                    ),
                    ActionChip(
                      label: const Text('Switch camera'),
                      onPressed: () => _service.switchCamera(),
                    ),
                  ],
                ),
              ),
            ],
            if (_isViewer) ...[
              const SizedBox(height: 12),
              TextField(
                controller: _linkCtrl,
                maxLines: 2,
                decoration: const InputDecoration(
                  labelText: 'Share link',
                  hintText: 'https://…/share/…?p=…',
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: TextStyle(color: scheme.error),
                textAlign: TextAlign.center,
              ),
            ],
            const SizedBox(height: 20),
            if (!_live && !_starting) ...[
              // v1.7.0: shared pills — primary, large, full width.
              if (_isViewer)
                BuraqPillButton(
                  icon: Icons.play_arrow_rounded,
                  label: 'Join share',
                  onPressed: _busy ? null : _joinFromLink,
                  variant: BuraqPillVariant.primary,
                  fullWidth: true,
                  large: true,
                  busy: _busy,
                )
              else
                BuraqPillButton(
                  icon: Icons.play_arrow_rounded,
                  label: isScreen
                      ? 'Start screen sharing'
                      : 'Start camera sharing',
                  onPressed: _busy ? null : _startSharing,
                  variant: BuraqPillVariant.primary,
                  fullWidth: true,
                  large: true,
                  busy: _busy,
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
                          'Share link — opens in any browser, no app needed.',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 8),
                        SelectableText(
                          _service.session!.link,
                          style: const TextStyle(fontSize: 13),
                        ),
                        const SizedBox(height: 12),
                        // v1.7.0: shared pills — Copy neutral,
                        // Share primary, equal flex, ~2.2% gap.
                        Row(
                          children: [
                            BuraqPillButton(
                              icon: Icons.copy_rounded,
                              label: 'Copy link',
                              onPressed: _copyLink,
                              variant: BuraqPillVariant.neutral,
                              expanded: true,
                            ),
                            SizedBox(width: Responsive.wPct(context, 0.022)),
                            BuraqPillButton(
                              icon: Icons.share_rounded,
                              label: 'Share…',
                              onPressed: () => Share.share(
                                _service.session!.link,
                                subject: 'tabut screen share',
                              ),
                              variant: BuraqPillVariant.primary,
                              expanded: true,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              // v1.7.0: shared pill — danger, large, full width
              // (was scheme.error bright red; the pill's dark red
              // matches Delete / Leave elsewhere).
              BuraqPillButton(
                icon: Icons.stop_rounded,
                label: _isViewer ? 'Leave share' : 'Stop sharing',
                onPressed: _busy ? null : _stopSharing,
                variant: BuraqPillVariant.danger,
                fullWidth: true,
                large: true,
              ),
            ],
            if (_starting) ...[
              const SizedBox(height: 8),
              const Center(child: CircularProgressIndicator()),
            ],
            if (_service.state.value == ShareState.ended) ...[
              const SizedBox(height: 12),
              Text(
                _isViewer
                    ? 'Share ended. Closing…'
                    : 'Share ended. The link no longer works.',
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
    );
  }

  Widget _previewBox(ColorScheme scheme, bool isScreen) {
    // Only build a video view once its renderer is initialised —
    // an uninitialised renderer in RTCVideoView closed the app.
    // v1.4.18: contain fit (whole frame visible, no crop) +
    // tap to go fullscreen + an explicit fullscreen button.
    final showLocal = _live && !_isViewer && _service.renderersReady;
    final showRemote =
        _live && _isViewer && _service.renderersReady && !_waitingForVideo;
    return GestureDetector(
      onTap: (_live && (showLocal || showRemote)) ? _toggleFullscreen : null,
      child: Container(
        height: Responsive.hPct(context, 0.38),
        decoration: BoxDecoration(
          color: Colors.black,
          borderRadius: BorderRadius.circular(20),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (showLocal)
              RTCVideoView(
                _service.localRenderer,
                objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                mirror: widget.kind == ShareKind.camera,
              )
            else if (showRemote)
              RTCVideoView(
                _service.remoteRenderer,
                objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
              )
            else
              Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      isScreen
                          ? Icons.desktop_windows_rounded
                          : Icons.videocam_rounded,
                      size: 48,
                      color: Colors.white54,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _waitingForVideo
                          ? 'Connecting…'
                          : _isViewer
                          ? 'No live video yet — join a share below.'
                          : 'Preview appears here once sharing starts.',
                      style: const TextStyle(color: Colors.white54),
                      textAlign: TextAlign.center,
                    ),
                    if (_waitingForVideo) ...[
                      const SizedBox(height: 12),
                      const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white70,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            if (_live)
              Positioned(
                top: 12,
                left: 12,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.red,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    _waitingForVideo ? 'CONNECTING' : 'LIVE · $_elapsedLabel',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
                ),
              ),
            if (_live && (showLocal || showRemote))
              Positioned(
                top: 8,
                right: 8,
                child: IconButton(
                  onPressed: _toggleFullscreen,
                  icon: const Icon(
                    Icons.fullscreen_rounded,
                    color: Colors.white,
                  ),
                  tooltip: 'Fullscreen',
                ),
              ),
          ],
        ),
      ),
    );
  }
}
