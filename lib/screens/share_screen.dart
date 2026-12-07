// Location: lib/screens/share_screen.dart
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../services/chat_service.dart';
import '../services/share_service.dart';
import '../theme/app_theme.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';

/// Screen Share + Camera Share from inside an inbox, WITHOUT a
/// call.
///
/// Relay share (ShareService, v2.8.0 — encrypted JPEG frames
/// over Tabut's own relay, no LiveKit). v1.7.9: BOTH shares carry a mic
/// audio track as well as video — the mic is an opt-in toggle
/// (OFF by default) on both shares, for host and viewer. The
/// old separate Microphone kind (v1.7.6) is gone: it lives
/// inside the two shares now, as Camera/Mic on/off toggles. The
/// host gets a share link (room id + password) that works until
/// the host stops sharing. The viewer pastes the link here (Join
/// tab) and sees the live video / hears the live audio.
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
///   the video view on every elapsed tick. Only the timer text
///   rebuilds now (ValueListenableBuilder on ShareService.elapsed).
/// * Animated: fade+slide entry (see [route]), a pulsing LIVE
///   dot, a viewer-joined/left chip that slides in and out, and
///   a Start↔Stop crossfade. All cheap, % sizes, both themes.
/// * Mic toggles (v1.7.9): camera shares get Camera on/off +
///   Mic on/off pills; screen shares get the Mic on/off pill.
///   Mic is OFF by default in both.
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
  /// camera permission (+ mic when the host turns the mic on);
  /// Screen Share asks Android for MediaProjection every time
  /// (system rule) and the mic when the host turns it on. The
  /// viewer side ignores this until the join answer says the
  /// real kind (see [_effectiveKind]).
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
  bool _fullscreen = false;

  bool get _isViewer => _joinMode;
  bool get _live => _service.state.value == ShareState.live;
  bool get _starting => _service.state.value == ShareState.starting;

  /// v1.7.6 — the kind actually on screen. The host tab always
  /// uses [widget.kind] (it is the kind being started). The
  /// viewer tab uses the kind the server answered in /share/join
  /// once joined — the chat "Join share" button can only guess
  /// "screen" (a link carries no kind), so without this a camera
  /// link opened as a screen share with the wrong title, icon
  /// and preview. Before the join lands, the widget kind is the
  /// fallback (the invite banner already passes the real kind
  /// from the invite).
  ShareKind get _effectiveKind =>
      _isViewer ? (_service.kind ?? widget.kind) : widget.kind;

  bool get _isCamera => _effectiveKind == ShareKind.camera;

  /// Viewer is live but no remote frame has arrived yet — the old
  /// black box. Shows "Connecting…" instead of pretending it works.
  bool get _waitingForMedia => _live && _isViewer && !_service.remoteTrackSeen;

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
        'Sharing my screen with you (live video, mic off by default — tap Mic to speak): ${session.link}',
      ShareKind.camera =>
        'Sharing my camera with you (live video, mic off by default — tap Mic to speak): ${session.link}',
    };
    ChatService.instance.send(toUsername: peer, text: inviteText);
    if (mounted) {
      showInfoSnack(context, 'Invite sent in the chat.');
    }
  }

  String get _title => switch (_effectiveKind) {
    ShareKind.screen => 'Screen Share',
    ShareKind.camera => 'Camera Share',
  };

  String get _startLabel => switch (widget.kind) {
    ShareKind.screen => 'Start screen sharing',
    ShareKind.camera => 'Start camera sharing',
  };

  String get _shareSubject => 'Tabut ${widget.kind.noun} share';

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
                  ? 'Watching ${widget.chatName} · $time'
                  : widget.peerUsername == null
                  ? 'Sharing to anyone with the link · $time'
                  : 'Sharing to ${widget.chatName} · $time'
            : _starting
            ? 'Starting…'
            : _isViewer
            ? 'Paste a share link to watch.'
            : 'Live · anyone with the link can watch — in the app or any browser.';
        return Text(
          text,
          style: Theme.of(context).textTheme.titleMedium,
          textAlign: TextAlign.center,
        );
      },
    );
  }

  /// v1.9.2 — auto-reconnect banner (host + viewer, while live):
  /// "Reconnecting…" in request amber while the share recovers
  /// from a network drop. Hidden otherwise. Theme colours only,
  /// % sizes via [Responsive].
  Widget _reconnectBanner() {
    return ValueListenableBuilder<bool>(
      valueListenable: _service.reconnecting,
      builder: (context, reconnecting, _) {
        if (!reconnecting || !_live) return const SizedBox.shrink();
        return Padding(
          padding: EdgeInsets.only(top: Responsive.hPct(context, 0.012)),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: Responsive.wPct(context, 0.045),
                height: Responsive.wPct(context, 0.045),
                child: const CircularProgressIndicator(
                  strokeWidth: 2,
                  color: AppColors.requestAmber,
                ),
              ),
              SizedBox(width: Responsive.wPct(context, 0.02)),
              Text(
                'Reconnecting…',
                style: Theme.of(
                  context,
                ).textTheme.titleSmall?.copyWith(color: AppColors.requestAmber),
              ),
            ],
          ),
        );
      },
    );
  }

  /// One relay JPEG frame as an image (v2.8.0 — replaces
  /// RTCVideoView). [mirror] flips my own camera preview like
  /// a selfie mirror; the other side always sees the true
  /// frame. gaplessPlayback keeps the previous frame on screen
  /// while the next JPEG decodes, so the picture never blinks.
  Widget _frameImage(Uint8List frame, {bool mirror = false}) {
    final image = Image.memory(
      frame,
      fit: BoxFit.contain,
      gaplessPlayback: true,
    );
    if (!mirror) return image;
    return Transform.scale(scaleX: -1, child: image);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // FULLSCREEN (v1.4.14): only the video, edge to edge. Tap
    // anywhere to come back to the controls. Video kinds only.
    if (_fullscreen && _live) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: GestureDetector(
          onTap: _toggleFullscreen,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ValueListenableBuilder<Uint8List?>(
                valueListenable: _isViewer
                    ? _service.remoteFrame
                    : _service.localFrame,
                builder: (context, frame, _) {
                  if (frame == null) {
                    return const Center(
                      child: Text(
                        'Connecting…',
                        style: TextStyle(color: Colors.white54),
                      ),
                    );
                  }
                  return _frameImage(
                    frame,
                    mirror: !_isViewer && widget.kind == ShareKind.camera,
                  );
                },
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
    // v2.0.6: a VIEWER who goes back leaves the share — the
    // old code popped the screen and left the singleton live
    // (timer still counting, no video), so the next Join tap
    // failed as "already joined" and the user saw a stuck
    // CONNECTING screen. The HOST keeps sharing in the
    // background (foreground service) when they go back.
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop && _isViewer && _live) {
          unawaited(_service.stopShare());
        }
      },
      child: Scaffold(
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
              _previewBox(scheme, widget.kind == ShareKind.screen),
              const SizedBox(height: 12),
              // One short status line per state — only this line
              // rebuilds on the elapsed tick (v1.7.6).
              Center(child: _statusLine()),
              // v1.9.2 — auto-reconnect: "Reconnecting…" while the
              // relay socket reconnects after a network drop.
              _reconnectBanner(),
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
                      return ValueListenableBuilder<int>(
                        valueListenable: _service.webViewerCount,
                        builder: (context, web, _) {
                          // v2.8.1: browser-link viewers (e.g. a
                          // PC preview) count as watching too —
                          // before this the host kept saying
                          // "Waiting for a viewer…" while the PC
                          // was already live.
                          final watching = viewer.isNotEmpty || web > 0;
                          final label = viewer.isNotEmpty
                              ? (web > 0
                                  ? '@$viewer is watching · $web on browser'
                                  : '@$viewer is watching')
                              : (web == 1
                                  ? '1 viewer watching on browser'
                                  : '$web viewers watching on browser');
                          return AnimatedSwitcher(
                            duration: const Duration(milliseconds: 250),
                            transitionBuilder: (child, animation) =>
                                FadeTransition(
                              opacity: animation,
                              child: SlideTransition(
                                position: Tween<Offset>(
                                  begin: const Offset(0, 0.3),
                                  end: Offset.zero,
                                ).animate(animation),
                                child: child,
                              ),
                            ),
                            child: !watching
                                ? Text(
                                    'Waiting for a viewer…',
                                    key: const ValueKey('waiting'),
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  )
                                : Row(
                                    key: ValueKey('watching-$viewer-$web'),
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.visibility_rounded,
                                        size: 16,
                                        color: AppColors.onlineGreen,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        label,
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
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
              // v1.7.9 — HOST toggles (mic lives inside both shares
              // now, OFF by default). Camera shares: Camera on/off
              // + Mic on/off + Switch camera. Screen shares: Mic
              // on/off only. The mic pill + level strip listen to
              // micMuted, so button + meter follow the real state
              // at once. Tapping Mic on the first time captures
              // the mic (permission prompt) and starts sending.
              if (!_isViewer && _live) ...[
                const SizedBox(height: 12),
                Center(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      if (_isCamera)
                        ValueListenableBuilder<bool>(
                          valueListenable: _service.cameraEnabled,
                          builder: (context, camOn, _) {
                            return BuraqPillButton(
                              icon: camOn
                                  ? Icons.videocam_rounded
                                  : Icons.videocam_off_rounded,
                              label: camOn ? 'Camera on' : 'Camera off',
                              onPressed: _service.toggleCamera,
                              variant: camOn
                                  ? BuraqPillVariant.neutral
                                  : BuraqPillVariant.danger,
                            );
                          },
                        ),
                      ValueListenableBuilder<bool>(
                        valueListenable: _service.micMuted,
                        builder: (context, muted, _) {
                          return BuraqPillButton(
                            icon: muted
                                ? Icons.mic_off_rounded
                                : Icons.mic_rounded,
                            label: muted ? 'Mic off' : 'Mic on',
                            // v1.9.2 — the toggle is honest now: if
                            // the mic could not be shared the pill
                            // stays off and we say so (see
                            // ShareService.toggleMicMute).
                            onPressed: () async {
                              final ok = await _service.toggleMicMute();
                              if (!context.mounted) return;
                              if (!ok && muted) {
                                showInfoSnack(
                                  context,
                                  _service.lastError.isNotEmpty
                                      ? _service.lastError
                                      : 'Mic could not be shared. '
                                            'Tap Mic again.',
                                );
                              }
                            },
                            variant: muted
                                ? BuraqPillVariant.neutral
                                : BuraqPillVariant.success,
                          );
                        },
                      ),
                      if (_isCamera)
                        ActionChip(
                          label: const Text('Switch camera'),
                          onPressed: () => _service.switchCamera(),
                        ),
                    ],
                  ),
                ),
                // Live mic level, only while the mic is on — the
                // real level from ShareService.micLevel.
                ValueListenableBuilder<bool>(
                  valueListenable: _service.micMuted,
                  builder: (context, muted, _) {
                    if (muted) return const SizedBox.shrink();
                    return Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: SizedBox(
                        height: 20,
                        width: Responsive.wPct(context, 0.55),
                        child: _MicLevelBars(
                          level: _service.micLevel,
                          maxHeight: 20,
                        ),
                      ),
                    );
                  },
                ),
              ],
              // v1.7.8/1.7.9 — VIEWER mute (both shares carry audio
              // now): mutes what they HEAR, the host keeps sharing.
              // v1.9.1 — two-way viewer: Camera on/off + Mic on/off
              // publish the viewer's own camera/mic back to the
              // host (off by default; first tap captures). The Mute
              // pill is unchanged — it only controls hearing.
              if (_isViewer && _live) ...[
                const SizedBox(height: 12),
                Center(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      ValueListenableBuilder<bool>(
                        valueListenable: _service.joinCameraEnabled,
                        builder: (context, camOn, _) {
                          return BuraqPillButton(
                            icon: camOn
                                ? Icons.videocam_rounded
                                : Icons.videocam_off_rounded,
                            label: camOn ? 'Camera on' : 'Camera off',
                            onPressed: () => _service.toggleJoinCamera(),
                            variant: camOn
                                ? BuraqPillVariant.success
                                : BuraqPillVariant.neutral,
                          );
                        },
                      ),
                      ValueListenableBuilder<bool>(
                        valueListenable: _service.joinMicEnabled,
                        builder: (context, micOn, _) {
                          return BuraqPillButton(
                            icon: micOn
                                ? Icons.mic_rounded
                                : Icons.mic_off_rounded,
                            label: micOn ? 'Mic on' : 'Mic off',
                            onPressed: () => _service.toggleJoinMic(),
                            variant: micOn
                                ? BuraqPillVariant.success
                                : BuraqPillVariant.neutral,
                          );
                        },
                      ),
                      ValueListenableBuilder<bool>(
                        valueListenable: _service.micMuted,
                        builder: (context, muted, _) {
                          return BuraqPillButton(
                            icon: muted
                                ? Icons.mic_off_rounded
                                : Icons.mic_rounded,
                            label: muted ? 'Unmute' : 'Mute',
                            onPressed: () => _service.toggleMicMute(),
                            variant: muted
                                ? BuraqPillVariant.danger
                                : BuraqPillVariant.neutral,
                          );
                        },
                      ),
                    ],
                  ),
                ),
                ValueListenableBuilder<bool>(
                  valueListenable: _service.micMuted,
                  builder: (context, muted, _) {
                    if (!muted) return const SizedBox.shrink();
                    return const Padding(
                      padding: EdgeInsets.only(top: 6),
                      child: Text(
                        'Muted — tap Unmute to listen again.',
                        style: TextStyle(fontSize: 12),
                        textAlign: TextAlign.center,
                      ),
                    );
                  },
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
                              onPressed: _busy
                                  ? null
                                  : (_isViewer ? _joinFromLink : _startSharing),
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
      ),
    );
  }

  /// v1.9.1 — two-way viewer: small picture-in-picture for the
  /// other side's camera (host: the watching viewer's video;
  /// viewer: my own camera). The frame notifier rebuilds the
  /// PiP on every relay frame, so video arriving after the PiP
  /// appears still shows. [mirror] is true for my own camera
  /// (selfie), false for the other side (like a call).
  /// [showMic] adds the viewer's mic dot on the host PiP.
  Widget _pip(
    ValueNotifier<Uint8List?> frameNotifier, {
    bool mirror = false,
    bool showMic = false,
  }) {
    return Container(
      width: Responsive.wPct(context, 0.28),
      height: Responsive.hPct(context, 0.16),
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white24),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ValueListenableBuilder<Uint8List?>(
            valueListenable: frameNotifier,
            builder: (context, frame, _) {
              if (frame == null) {
                return const Center(
                  child: Icon(
                    Icons.videocam_rounded,
                    size: 28,
                    color: Colors.white54,
                  ),
                );
              }
              return _frameImage(frame, mirror: mirror);
            },
          ),
          if (showMic)
            Positioned(
              right: 6,
              bottom: 6,
              child: ValueListenableBuilder<bool>(
                valueListenable: _service.viewerMicOn,
                builder: (context, micOn, _) {
                  return Container(
                    padding: const EdgeInsets.all(4),
                    decoration: const BoxDecoration(
                      color: Colors.black54,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      micOn ? Icons.mic_rounded : Icons.mic_off_rounded,
                      size: 14,
                      color: Colors.white,
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _previewBox(ColorScheme scheme, bool isScreen) {
    // v2.8.0 relay: the preview is the latest JPEG frame from
    // ShareService (localFrame on the host, remoteFrame on the
    // viewer), rebuilt per frame by ValueListenableBuilder.
    // v1.4.18: contain fit (whole frame visible, no crop) +
    // tap to go fullscreen + an explicit fullscreen button.
    final showLocal = _live && !_isViewer;
    final showRemote = _live && _isViewer && !_waitingForMedia;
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
              ValueListenableBuilder<Uint8List?>(
                valueListenable: _service.localFrame,
                builder: (context, frame, _) {
                  if (frame == null) {
                    return const Center(
                      child: Text(
                        'Connecting…',
                        style: TextStyle(color: Colors.white54),
                      ),
                    );
                  }
                  return _frameImage(
                    frame,
                    mirror: widget.kind == ShareKind.camera,
                  );
                },
              )
            else if (showRemote)
              ValueListenableBuilder<Uint8List?>(
                valueListenable: _service.remoteFrame,
                builder: (context, frame, _) {
                  if (frame == null) {
                    return const Center(
                      child: Text(
                        'Connecting…',
                        style: TextStyle(color: Colors.white54),
                      ),
                    );
                  }
                  return _frameImage(frame);
                },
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
            // v1.7.9: host turned the camera off — no frames
            // arrive, so say so plainly instead of looking
            // broken. Audio keeps flowing.
            if (_live && !_isViewer && _isCamera)
              ValueListenableBuilder<bool>(
                valueListenable: _service.cameraEnabled,
                builder: (context, camOn, _) {
                  if (camOn) return const SizedBox.shrink();
                  return const Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.videocam_off_rounded,
                          size: 48,
                          color: Colors.white54,
                        ),
                        SizedBox(height: 8),
                        Text(
                          'Camera off — audio only',
                          style: TextStyle(color: Colors.white54),
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  );
                },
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
            // v1.9.1 — two-way viewer PiP, bottom-right: the host
            // sees the watching viewer's camera, the viewer sees
            // their own camera there.
            if (_live && !_isViewer)
              Positioned(
                right: 12,
                bottom: 12,
                child: ValueListenableBuilder<bool>(
                  valueListenable: _service.viewerVideoOn,
                  builder: (context, videoOn, _) {
                    if (!videoOn) return const SizedBox.shrink();
                    return _pip(_service.viewerFrame, showMic: true);
                  },
                ),
              ),
            if (_live && _isViewer)
              Positioned(
                right: 12,
                bottom: 12,
                child: ValueListenableBuilder<bool>(
                  valueListenable: _service.joinCameraEnabled,
                  builder: (context, camOn, _) {
                    if (!camOn) return const SizedBox.shrink();
                    return _pip(_service.guestFrame, mirror: true);
                  },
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
                                    0.65 * (0.5 + 0.5 * math.sin(i * 1.7)))) *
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
