// Location: lib/screens/share_screen.dart
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:share_plus/share_plus.dart';

import '../services/chat_service.dart';
import '../services/share_service.dart';
import '../theme/app_theme.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';

/// Screen Share + Camera Share + Microphone Share from inside an
/// inbox, WITHOUT a call.
///
/// Real WebRTC (ShareService). Screen/camera are video-only — NO
/// audio track, NO mic permission, ever. Microphone (v1.7.6) is
/// audio-only — NO video track, NO video renderer: the host gets
/// a live mic-level meter instead of a video box, and the viewer
/// hears the audio with no black video box. The host gets a share
/// link (room id + password) that works until the host stops
/// sharing. The viewer pastes the link here (Join tab) and sees
/// the live video / hears the live audio.
///
/// Redesign (v1.4.12): the old screen was a long wall of text and
/// buttons and the share itself never showed video — the viewer got
/// a black LIVE box (ICE candidates were dropped before the remote
/// description, see ShareService) and the peer never knew a share
/// was waiting (the invite notifier was never read). Now:
/// * One big preview area with a LIVE badge + timer, and a real
///   "Connecting…" state when the media has not arrived yet —
///   never a silent black box.
/// * One short status line per state, no paragraphs.
/// * Starting a share with a peer sends the link into the chat at
///   once AND raises a Join banner on the peer's Home, so the peer
///   can actually join. Links in chat are tappable too.
/// * The link never expires on its own (server TTL is 10 years,
///   v0.6.4 also backs the session up at creation so a server
///   restart does not kill it) — it dies only on Stop/revoke.
///
/// v1.7.6:
/// * No more 1 s whole-screen rebuild: the old `_clock` called
///   setState() every second, rebuilding the entire ListView AND
///   the RTCVideoView on every elapsed tick. Only the timer text
///   rebuilds now (ValueListenableBuilder on ShareService.elapsed).
/// * Animated: fade+slide entry (see [route]), a pulsing LIVE
///   dot, a viewer-joined/left chip that slides in and out, and
///   a Start↔Stop crossfade. All cheap, % sizes, both themes.
/// * Microphone kind: mic panel with a real level meter (host)
///   and a listening animation (viewer), no video box anywhere.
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
  /// MediaProjection every time (system rule); Microphone Share
  /// asks for the microphone. The viewer side ignores this until
  /// the join answer says the real kind (see [_effectiveKind]).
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

  /// v1.7.6 — the entry transition: a short fade + small slide
  /// up, so opening a share feels like a sheet arriving instead
  /// of a hard cut. Every push of this screen (eye menu, chat
  /// "Join share", invite banner) goes through here.
  static Route<void> route({
    required String chatName,
    required ShareKind kind,
    String? peerUsername,
    String? roomId,
    String? password,
    String? hostUsername,
    bool initialJoin = false,
  }) {
    return PageRouteBuilder<void>(
      transitionDuration: const Duration(milliseconds: 250),
      reverseTransitionDuration: const Duration(milliseconds: 200),
      pageBuilder: (_, _, _) => ShareScreen(
        chatName: chatName,
        kind: kind,
        peerUsername: peerUsername,
        roomId: roomId,
        password: password,
        hostUsername: hostUsername,
        initialJoin: initialJoin,
      ),
      transitionsBuilder: (_, animation, _, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.04),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        );
      },
    );
  }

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
  Timer? _endedPopTimer;

  /// v1.4.18: the viewer must see the WHOLE shared screen /
  /// camera — v1.4.14 used cover fit, which cropped the frame
  /// (on a wide screen a portrait camera was stretched/cropped,
  /// same bug as the browser viewer). Tap the video (or the
  /// fullscreen button) to go immersive (no AppBar, no buttons,
  /// system UI hidden); tap again to come back. The video uses
  /// contain fit: as large as the screen allows, whole frame
  /// visible, nothing cropped or stretched. Video kinds only —
  /// a microphone share has no video to go fullscreen with.
  bool _fullscreen = false;

  bool get _isViewer => _joinMode;
  bool get _live => _service.state.value == ShareState.live;
  bool get _starting => _service.state.value == ShareState.starting;

  /// v1.7.6 — the kind actually on screen. The host tab always
  /// uses [widget.kind] (it is the kind being started). The
  /// viewer tab uses the kind the server answered in /share/join
  /// once joined — the chat "Join share" button can only guess
  /// "screen" (a link carries no kind), so without this a camera
  /// or microphone link opened as a screen share with the wrong
  /// title, icon and preview. Before the join lands, the widget
  /// kind is the fallback (the invite banner already passes the
  /// real kind from the invite).
  ShareKind get _effectiveKind =>
      _isViewer ? (_service.kind ?? widget.kind) : widget.kind;

  bool get _isMic => _effectiveKind == ShareKind.microphone;

  /// Viewer is live but no remote track has arrived yet — the old
  /// black box. Shows "Connecting…" instead of pretending it works.
  /// v1.7.6: reads [ShareService.remoteTrackSeen], not the video
  /// renderer's srcObject — a microphone share has no renderer,
  /// so the old check never cleared.
  bool get _waitingForMedia =>
      _live && _isViewer && !_service.remoteTrackSeen;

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
    if (!_live || _isMic) return;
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
    _endedPopTimer?.cancel();
    _exitFullscreen();
    _service.state.removeListener(_onServiceChanged);
    _linkCtrl.dispose();
    super.dispose();
  }

  String _elapsedLabel(Duration d) {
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
    final inviteText = switch (widget.kind) {
      ShareKind.screen =>
        'Sharing my screen with you (live video, no audio): ${session.link}',
      ShareKind.camera =>
        'Sharing my camera with you (live video, no audio): ${session.link}',
      ShareKind.microphone =>
        'Sharing my microphone with you (live audio, no video): ${session.link}',
    };
    ChatService.instance.send(toUsername: peer, text: inviteText);
    if (mounted) {
      showInfoSnack(context, 'Invite sent in the chat.');
    }
  }

  String get _title => switch (_effectiveKind) {
    ShareKind.screen => 'Screen Share',
    ShareKind.camera => 'Camera Share',
    ShareKind.microphone => 'Microphone Share',
  };

  String get _startLabel => switch (widget.kind) {
    ShareKind.screen => 'Start screen sharing',
    ShareKind.camera => 'Start camera sharing',
    ShareKind.microphone => 'Start microphone sharing',
  };

  String get _shareSubject => 'tabut ${widget.kind.noun} share';

  /// The one status line, with the timer part rebuilt on the
  /// elapsed tick ONLY (v1.7.6 — the whole screen no longer
  /// rebuilds every second).
  Widget _statusLine() {
    return ValueListenableBuilder<Duration>(
      valueListenable: _service.elapsed,
      builder: (context, elapsed, _) {
        final time = _elapsedLabel(elapsed);
        final text = _live
            ? _isViewer
                  ? _isMic
                        ? 'Listening to ${widget.chatName} · $time'
                        : 'Watching ${widget.chatName} · $time'
                  : widget.peerUsername == null
                  ? _isMic
                        ? 'Sharing mic to anyone with the link · $time'
                        : 'Sharing to anyone with the link · $time'
                  : _isMic
                  ? 'Sharing mic to ${widget.chatName} · $time'
                  : 'Sharing to ${widget.chatName} · $time'
            : _starting
            ? 'Starting…'
            : _isViewer
            ? _isMic
                  ? 'Paste a share link to listen.'
                  : 'Paste a share link to watch.'
            : _isMic
            ? 'Live audio · anyone with the link can listen — in the app or any browser.'
            : 'Live · anyone with the link can watch — in the app or any browser.';
        return Text(
          text,
          style: Theme.of(context).textTheme.titleMedium,
          textAlign: TextAlign.center,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // FULLSCREEN (v1.4.14): only the video, edge to edge. Tap
    // anywhere to come back to the controls. Video kinds only.
    if (_fullscreen && _live && !_isMic) {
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
                child: _LiveBadge(connecting: _waitingForMedia),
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
      appBar: AppBar(title: Text(_title)),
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
            if (_isMic)
              _micPanel()
            else
              _previewBox(scheme, widget.kind == ShareKind.screen),
            const SizedBox(height: 12),
            // One short status line per state — only this line
            // rebuilds on the elapsed tick (v1.7.6).
            Center(child: _statusLine()),
            // v1.7.6 — viewer-joined / viewer-left transition
            // (host only): the chip slides + fades in when a
            // viewer joins and out when they leave, instead of
            // the status line silently changing.
            if (_live && !_isViewer) ...[
              const SizedBox(height: 8),
              Center(
                child: ValueListenableBuilder<String>(
                  valueListenable: _service.viewerUsername,
                  builder: (context, viewer, _) {
                    return AnimatedSwitcher(
                      duration: const Duration(milliseconds: 250),
                      transitionBuilder: (child, animation) =>
                          FadeTransition(
                            opacity: animation,
                            child: SlideTransition(
                              position:
                                  Tween<Offset>(
                                    begin: const Offset(0, 0.3),
                                    end: Offset.zero,
                                  ).animate(animation),
                              child: child,
                            ),
                          ),
                      child: viewer.isEmpty
                          ? Text(
                              'Waiting for a viewer…',
                              key: const ValueKey('waiting'),
                              style: TextStyle(
                                fontSize: 13,
                                color: scheme.onSurfaceVariant,
                              ),
                            )
                          : Row(
                              key: ValueKey('watching-$viewer'),
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.visibility_rounded,
                                  size: 16,
                                  color: AppColors.onlineGreen,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  '@$viewer is ${_isMic ? 'listening' : 'watching'}',
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                    );
                  },
                ),
              ),
            ],
            if (_live && !_isViewer && _inviteSent) ...[
              const SizedBox(height: 6),
              const Center(
                child: Text(
                  'Invite sent in the chat.',
                  style: TextStyle(fontSize: 13),
                ),
              ),
            ],
            if (!_isViewer && !_isMic && _live) ...[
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
            if (!_isViewer && _isMic && _live) ...[
              const SizedBox(height: 12),
              const Center(
                child: Wrap(
                  spacing: 8,
                  children: [
                    Chip(
                      label: Text('Mic only'),
                      avatar: Icon(Icons.mic_rounded, size: 16),
                    ),
                    Chip(
                      label: Text('No video'),
                      avatar: Icon(Icons.videocam_off_rounded, size: 16),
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
            // v1.7.6 — Start ↔ Stop crossfade: one AnimatedSwitcher
            // so stopping feels like the button changing state, not
            // the whole page swapping.
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              transitionBuilder: (child, animation) => FadeTransition(
                opacity: animation,
                child: ScaleTransition(
                  scale: Tween<double>(
                    begin: 0.97,
                    end: 1.0,
                  ).animate(animation),
                  child: child,
                ),
              ),
              child: _live
                  ? BuraqPillButton(
                      key: const ValueKey('stop'),
                      icon: Icons.stop_rounded,
                      label: _isViewer ? 'Leave share' : 'Stop sharing',
                      onPressed: _busy ? null : _stopSharing,
                      variant: BuraqPillVariant.danger,
                      fullWidth: true,
                      large: true,
                    )
                  : (!_starting
                        ? BuraqPillButton(
                            key: const ValueKey('start'),
                            icon: Icons.play_arrow_rounded,
                            label: _isViewer ? 'Join share' : _startLabel,
                            onPressed: _busy ? null : (_isViewer
                                ? _joinFromLink
                                : _startSharing),
                            variant: BuraqPillVariant.primary,
                            fullWidth: true,
                            large: true,
                            busy: _busy,
                          )
                        : const SizedBox(
                            key: ValueKey('starting'),
                            height: 56,
                            child: Center(child: CircularProgressIndicator()),
                          )),
            ),
            if (!_live && _busy) ...[
              const SizedBox(height: 8),
              Text(
                _isViewer
                    ? 'Joining…'
                    : 'Starting… Android asks for permission first.',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12),
              ),
            ],
            // v1.7.6 — the link card fades in when the session
            // exists instead of popping into the layout.
            if (_live && !_isViewer)
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 250),
                child: _service.session != null
                    ? Padding(
                        key: ValueKey('link-${_service.session!.roomId}'),
                        padding: const EdgeInsets.only(top: 12),
                        child: Card(
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                const Text(
                                  'Share link — opens in any browser, no app needed.',
                                  style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                  ),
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
                                    SizedBox(
                                      width: Responsive.wPct(context, 0.022),
                                    ),
                                    BuraqPillButton(
                                      icon: Icons.share_rounded,
                                      label: 'Share…',
                                      onPressed: () => Share.share(
                                        _service.session!.link,
                                        subject: _shareSubject,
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
                      )
                    : const SizedBox.shrink(key: ValueKey('no-link')),
              ),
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

  /// v1.7.6 — MICROPHONE panel (host + viewer). There is NO video
  /// box here on purpose: a black video rectangle for an audio
  /// share would read as "broken video". Instead: a pulsing mic
  /// icon, the live level bars (host: the REAL mic level from
  /// ShareService.micLevel; viewer: a gentle idle animation —
  /// there is no remote level stat to read, so the viewer bars
  /// never pretend to be a meter), and the LIVE badge + timer.
  Widget _micPanel() {
    final barHeight = Responsive.hPct(context, 0.055).clamp(28.0, 44.0);
    return Container(
      height: Responsive.hPct(context, 0.38),
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(20),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _PulsingMicIcon(
                  size: Responsive.wPct(context, 0.22).clamp(64.0, 96.0),
                  active: _live,
                ),
                SizedBox(height: Responsive.hPct(context, 0.02)),
                SizedBox(
                  height: barHeight,
                  width: Responsive.wPct(context, 0.62),
                  child: _live && !_isViewer
                      // Host: real level, ~10 updates/second.
                      ? _MicLevelBars(
                          level: _service.micLevel,
                          maxHeight: barHeight,
                        )
                      // Viewer: listening animation, not a meter.
                      : _IdleMicBars(maxHeight: barHeight),
                ),
                SizedBox(height: Responsive.hPct(context, 0.015)),
                Text(
                  _waitingForMedia
                      ? 'Connecting…'
                      : _live
                      ? _isViewer
                            ? 'Listening live'
                            : 'Microphone live — speak to test it'
                      : _isViewer
                      ? 'No live audio yet — join a share below.'
                      : 'Your mic level shows here once sharing starts.',
                  style: const TextStyle(color: Colors.white54),
                  textAlign: TextAlign.center,
                ),
                if (_waitingForMedia) ...[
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
              child: _LiveBadge(connecting: _waitingForMedia),
            ),
        ],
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
        _live && _isViewer && _service.renderersReady && !_waitingForMedia;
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
                      _waitingForMedia
                          ? 'Connecting…'
                          : _isViewer
                          ? 'No live video yet — join a share below.'
                          : 'Preview appears here once sharing starts.',
                      style: const TextStyle(color: Colors.white54),
                      textAlign: TextAlign.center,
                    ),
                    if (_waitingForMedia) ...[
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
                child: _LiveBadge(connecting: _waitingForMedia),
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

/// v1.7.6 — the LIVE badge with a PULSING red dot (the old badge
/// was a static red pill). One short repeating scale pulse on the
/// dot only — the text is a ValueListenableBuilder on the elapsed
/// time, so the badge never rebuilds the page. Red + white reads
/// in both themes; the dot is the only animated part.
class _LiveBadge extends StatefulWidget {
  const _LiveBadge({required this.connecting});
  final bool connecting;

  @override
  State<_LiveBadge> createState() => _LiveBadgeState();
}

class _LiveBadgeState extends State<_LiveBadge>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.red,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ScaleTransition(
            scale: Tween<double>(
              begin: 1.0,
              end: 1.45,
            ).animate(CurvedAnimation(parent: _pulse, curve: Curves.easeInOut)),
            child: Container(
              width: 7,
              height: 7,
              decoration: const BoxDecoration(
                color: Colors.white,
                shape: BoxShape.circle,
              ),
            ),
          ),
          const SizedBox(width: 6),
          ValueListenableBuilder<Duration>(
            valueListenable: ShareService.instance.elapsed,
            builder: (context, elapsed, _) {
              final m = elapsed.inMinutes.toString().padLeft(2, '0');
              final s = (elapsed.inSeconds % 60).toString().padLeft(2, '0');
              return Text(
                widget.connecting ? 'CONNECTING' : 'LIVE · $m:$s',
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w700,
                  fontSize: 12,
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

/// v1.7.6 — the mic icon with a slow breathing ring while live.
/// The ring is a single repeating scale+fade — cheap, and it
/// reads as "the mic is on" even in silence (when the level bars
/// sit at their floor).
class _PulsingMicIcon extends StatefulWidget {
  const _PulsingMicIcon({required this.size, required this.active});
  final double size;
  final bool active;

  @override
  State<_PulsingMicIcon> createState() => _PulsingMicIconState();
}

class _PulsingMicIconState extends State<_PulsingMicIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ring = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _ring.repeat();
  }

  @override
  void didUpdateWidget(_PulsingMicIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !_ring.isAnimating) {
      _ring.repeat();
    } else if (!widget.active && _ring.isAnimating) {
      _ring.stop();
    }
  }

  @override
  void dispose() {
    _ring.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ringColor = AppColors.ownBubble;
    return SizedBox(
      width: widget.size * 1.6,
      height: widget.size * 1.6,
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (widget.active)
            AnimatedBuilder(
              animation: _ring,
              builder: (context, _) {
                final t = _ring.value;
                return Container(
                  width: widget.size * (1.0 + 0.55 * t),
                  height: widget.size * (1.0 + 0.55 * t),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: ringColor.withValues(alpha: 0.55 * (1 - t)),
                      width: 2,
                    ),
                  ),
                );
              },
            ),
          Container(
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: widget.active
                  ? AppColors.ownBubble
                  : Colors.white.withValues(alpha: 0.16),
            ),
            child: Icon(
              Icons.mic_rounded,
              size: widget.size * 0.5,
              color: Colors.white,
            ),
          ),
        ],
      ),
    );
  }
}

/// v1.7.6 — HOST mic level bars, driven by the REAL mic level
/// ([ShareService.micLevel], ~10 updates/second). 24 bars; each
/// bar's height is the level scaled by its own fixed phase, so
/// speech makes the row dance and silence lets it fall to its
/// floor. Only this row rebuilds on a level tick — the rest of
/// the screen never hears it.
class _MicLevelBars extends StatelessWidget {
  const _MicLevelBars({required this.level, required this.maxHeight});
  final ValueNotifier<double> level;

  /// The bars never grow taller than the box holding them.
  final double maxHeight;

  static const int _bars = 24;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: level,
      builder: (context, levelValue, _) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            for (var i = 0; i < _bars; i++)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 1.5),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 100),
                    // Per-bar phase (0.35 … 1.0) so the row is a
                    // wave, not a flat block; floor 12% so
                    // silence still shows a faint row.
                    height:
                        (0.12 +
                                levelValue *
                                    (0.35 +
                                        0.65 *
                                            (0.5 +
                                                0.5 *
                                                    math.sin(i * 1.7)))) *
                            maxHeight,
                    decoration: BoxDecoration(
                      color: AppColors.ownBubble,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// v1.7.6 — VIEWER mic bars. There is no remote audio-level stat
/// in WebRTC for the receiver, so these bars never pretend to be
/// a meter: a slow travelling wave that says "audio is flowing".
/// One repeating controller, no per-tick rebuilds of the page.
class _IdleMicBars extends StatefulWidget {
  const _IdleMicBars({required this.maxHeight});

  /// The bars never grow taller than the box holding them.
  final double maxHeight;

  @override
  State<_IdleMicBars> createState() => _IdleMicBarsState();
}

class _IdleMicBarsState extends State<_IdleMicBars>
    with SingleTickerProviderStateMixin {
  static const int _bars = 24;
  late final AnimationController _wave = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat();

  @override
  void dispose() {
    _wave.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _wave,
      builder: (context, _) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            for (var i = 0; i < _bars; i++)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 1.5),
                  child: Container(
                    height:
                        (0.2 +
                                0.55 *
                                    (0.5 +
                                        0.5 *
                                            math.sin(
                                              i * 0.9 - _wave.value * 2 * math.pi,
                                            ))) *
                            widget.maxHeight,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.75),
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
