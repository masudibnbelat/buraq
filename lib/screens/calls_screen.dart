// Location: lib/screens/calls_screen.dart
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../services/api_client.dart';
import '../theme/app_theme.dart';
import '../services/call_service.dart';
import '../services/local_db.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';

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
/// Drag state for the mini self-view (v1.6.13): its top-left
/// corner ([pos], null = default top-right) and whether the
/// finger is down ([dragging], which kills the snap animation
/// while dragging so the view follows the finger exactly).
/// Held in a ValueNotifier so dragging rebuilds ONLY the mini
/// subtree instead of the whole call screen.
class _MiniDragState {
  const _MiniDragState(this.pos, this.dragging);
  final Offset? pos;
  final bool dragging;
}

class CallScreen extends StatefulWidget {
  const CallScreen({super.key});

  /// True while a CallScreen is on the navigation stack (v1.4.15).
  /// Home / main.dart use this to avoid pushing a second CallScreen
  /// on top of the live one when the app returns from PiP / a
  /// relaunch — and to know when the live call has NO screen open,
  /// so one must be pushed. Set in initState, cleared in dispose.
  static bool get isOpen => _openCount > 0;
  static int _openCount = 0;

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen>
    with SingleTickerProviderStateMixin {
  final _svc = CallService.instance;
  late final AnimationController _pulse;
  // Hard 3 s leave fallback (v1.6.19) — see _armEndedLeave.
  Timer? _endedLeaveTimer;
  bool _forceLeaving = false;
  String? _peerAvatarUrl;
  bool _peerHasAvatar = false;

  /// Tap the video area to hide / show the top bar + controls
  /// (v1.1.36, WhatsApp-style). Hidden controls ignore taps.
  /// v1.9.2: video calls only — audio calls keep their controls
  /// always visible (see [_connectedBody]). The hide/show
  /// animates fade + a slight slide, 280 ms (see below).
  bool _controlsVisible = true;

  /// Camera-switch spin: half a turn per tap, animated (v1.1.36).
  double _switchTurns = 0;

  /// Double-tap camera-switch feedback (v1.4.12): a brief
  /// "Camera switched" chip in the middle of the video.
  bool _cameraFlash = false;

  /// Draggable mini self-view + tap-to-swap (v1.6.6).
  /// [_swapped] puts my camera full-screen and the peer in the
  /// mini. [_miniDrag] holds the mini's top-left corner (null =
  /// default top-right) and whether the finger is down; it is a
  /// ValueNotifier so dragging rebuilds ONLY the mini subtree
  /// (v1.6.13 — the old code called setState on the whole call
  /// screen, full video + top bar + controls, on every pointer
  /// move). [_miniGrabOffset] is the finger's offset inside the
  /// mini when the drag started, so the view follows it with no
  /// jump on grab. [_miniTapDownPos] tells a tap apart from a
  /// drag (v1.6.13): the finger's position on press, compared
  /// with the release position in onTapUp — the old
  /// _miniDragDistance guard was dead code (it only grew in
  /// onPanUpdate, which never runs when the tap wins the
  /// gesture arena, so it was always 0 where it was checked).
  ///
  /// v1.6.9 bounds + tuck: the mini may go flush to either side
  /// (x 0 / width - miniWidth). Pushing it past a side edge
  /// parks it [_miniTuckFraction] off-screen: only ~10% stays
  /// visible as a peek strip, and that is the last point — it
  /// never goes further out. A tap on a tucked mini un-tucks it
  /// first and never swaps; a tap on a fully-visible mini swaps.
  /// v1.6.13: the old bottom-0 snap is gone — the mini's lowest
  /// spot is now just above the in-call control row (see
  /// [_controlsHeightFor]), because the row is flush at the
  /// safe-area bottom and the two must never overlap.
  bool _swapped = false;
  final _miniDrag = ValueNotifier<_MiniDragState>(
    const _MiniDragState(null, false),
  );
  Offset _miniGrabOffset = Offset.zero;
  Offset? _miniTapDownPos;

  static const _miniWidth = 108.0;
  static const _miniHeight = 144.0;

  /// Tuck fraction (v1.6.9): 90% of the mini off-screen when
  /// parked past a side edge — ~11 px stays visible.
  static const _miniTuckFraction = 0.9;

  /// Swap animation (v1.6.13): combined fade + scale, 300 ms
  /// easeInOut in, 180 ms easeOut out so the outgoing view
  /// clears fast and the two videos overlap as briefly as
  /// possible.
  static const _swapDuration = Duration(milliseconds: 300);
  static const _swapReverseDuration = Duration(milliseconds: 180);

  /// Control-row sizing (v1.6.18, the user's rule: USE % FOR
  /// SIZES): the button diameter is 15% of the screen width and
  /// the gap between buttons is 2% of the screen width — no
  /// fixed dp anywhere in the row. The diameter is clamped to
  /// 48-64 px so narrow phones stay tappable and wide screens
  /// (tablets) do not get dinner-plate buttons. On a 360 px
  /// screen that is a 54 px button with a ~7 px gap; on a
  /// 320 px screen a 48 px button with a ~6 px gap. The icon
  /// inside scales with the button (46% of the diameter). The
  /// label under each button stays 12 pt text.
  /// v1.9.9: the gap was 5% — on a 360 px phone the 5-button
  /// row filled 358 of 360 px, edge to edge, and the user
  /// asked to squeeze the row together so empty space stays
  /// on both sides. At 2% the video row is ~315 px on a
  /// 360 px screen, centred with ~22 px free on each side
  /// (~20 px on a 320 px screen).
  static double _controlButtonSize(double screenWidth) =>
      (screenWidth * 0.15).clamp(48.0, 64.0);
  static double _controlButtonGap(double screenWidth) => screenWidth * 0.02;
  static double _controlIconSize(double buttonSize) => buttonSize * 0.46;

  /// End button size (v1.9.2, the user's ask: the red End
  /// button must be clearly BIGGER than the other controls):
  /// 1.3x the normal button, clamped 62-84 px. 1.3x stays as
  /// chosen in v1.9.2 — on a 360 px screen the row is now
  /// 4x54 + 70 + 4x7 = ~315 px (gap 2% since v1.9.9), so it
  /// fits with room to spare. The icon inside scales with
  /// the button (46% of the diameter, see
  /// [_controlIconSize]), so End reads bigger at a glance.
  static double _endButtonSize(double buttonSize) =>
      (buttonSize * 1.3).clamp(62.0, 84.0);

  /// In-call control row height (v1.6.13, % sized v1.6.18): 12
  /// top padding + button + 6 gap + ~14 label. The button here
  /// is the END button (v1.9.2) — it is the tallest in the
  /// row, so the row height follows it. The mini's bottom snap
  /// sits this far above the screen bottom (plus the safe-area
  /// inset and [_miniControlsGap]) so it never covers the
  /// control row now that the row is flush at the safe-area
  /// bottom.
  static double _controlsHeightFor(double screenWidth) =>
      _endButtonSize(_controlButtonSize(screenWidth)) + 33.0;
  static const _miniControlsGap = 8.0;

  /// Tap-vs-drag (v1.6.13): a press that travels this far (or
  /// more) between down and up is a drag, not a tap — no swap.
  static const _miniTapSlop = 12.0;

  /// Status-bar style (v1.6.3, bug 2 — REAL fix v1.6.6): the
  /// call screen is dark (#1B1B1B / camera video) but the
  /// status-bar icons followed the light app theme (dark icons)
  /// — invisible on black, unreadable over bright video. White
  /// icons for the whole call; [_restoreDark] remembers the
  /// theme so dispose can give the icons back (light theme →
  /// dark icons, dark theme → light icons).
  ///
  /// WHY v1.6.3 still failed (video frames 3:53:05 + 5:54:55
  /// show dark icons on the black call background, while one
  /// 3:53:20 voice-call frame shows white): the 1.6.3 fix was a
  /// one-shot SystemChrome.setSystemUIOverlayStyle in
  /// didChangeDependencies. But AppBar puts its own
  /// `AnnotatedRegion<SystemUiOverlayStyle>` in the layer tree
  /// (chat screen, light theme → dark icons), and the framework
  /// re-applies the region found under the status bar on EVERY
  /// frame — so the underlying route's dark icons win back over
  /// the one-shot call as soon as anything rebuilds. The real
  /// fix is the AnnotatedRegion in build(): declarative, it
  /// wins while this route is on top and restores the previous
  /// style automatically on pop. The imperative call is kept
  /// as a belt-and-braces (and the once-only guard is gone: a
  /// theme change mid-call must re-apply it too).
  bool _restoreDark = false;

  static const _callStatusBarStyle = SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    statusBarBrightness: Brightness.dark,
  );

  static SystemUiOverlayStyle _themeStatusBarStyle(bool isDark) =>
      SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
        statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _restoreDark = Theme.of(context).brightness == Brightness.dark;
    SystemChrome.setSystemUIOverlayStyle(_callStatusBarStyle);
  }

  @override
  void initState() {
    super.initState();
    CallScreen._openCount++;
    // v1.6.13, task 6: this screen is the PiP authority — mounting
    // arms PiP for a live video call (the call may already be
    // running, e.g. returning via the Home banner), and dispose
    // below disarms it. Call state alone used to arm it, so Home
    // from chat / home / settings with a live call behind them
    // shrank the WHOLE app into a PiP window. Audio calls never
    // arm it (see CallService._syncPipEnabled).
    _svc.setCallScreenOpen(true);
    // v1.6.10: safety net — the screen stays on while the call
    // screen is open. CallService already enables the wakelock on
    // every call entry; this covers any path that opens the screen
    // without one. Deliberately NO disable in dispose: the service
    // owns the disable (in _cleanup/_resetState on every end
    // path), so a dispose / PiP / activity recreation can never
    // switch the screen off while the call is still live.
    unawaited(WakelockPlus.enable());
    _svc.status.addListener(_onStatus);
    // Rebuild when the renderers become ready or the peer starts
    // ringing (v1.1.34): both are state the status builder would
    // otherwise never see change.
    _svc.renderersReadyNotifier.addListener(_onMediaReady);
    _svc.peerRinging.addListener(_onMediaReady);
    // Weak-connection pill (v1.6.13, task 2): rebuild the moment
    // the network-health verdict flips, so the pill appears /
    // disappears without waiting for another state change.
    _svc.weakConnection.addListener(_onMediaReady);
    // Pre-answer self preview (v1.1.35): rebuild the moment the
    // receiver's camera goes live, so the full-screen self view
    // appears while the call still rings.
    _svc.preAnswerPreviewNotifier.addListener(_onMediaReady);
    // Picture-in-picture (v1.4.13): MainActivity reports PiP
    // entry/exit over the "burak/pip" channel — rebuild so the
    // screen drops to the video-only PiP layout.
    _svc.isInPip.addListener(_onMediaReady);
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat();
    // v1.6.19: the ended screen must leave by itself within 3 s —
    // arm the hard fallback when the screen mounts already ended
    // (or already idle, which shows the same "Call ended" text
    // with no timer behind it), and keep the fast 900 ms leave
    // for the ended case.
    if (_svc.status.value == CallStatus.ended) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _leave();
        _armEndedLeave();
      });
    } else if (_svc.status.value == CallStatus.idle) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _armEndedLeave());
    }
    // v1.4.15: returning to the call after PiP was dismissed (or
    // the activity was recreated) can leave both videos black even
    // though the PeerConnection never died — the native textures
    // behind the renderers are gone with the old view. Re-bind the
    // live local + remote streams to the renderers now.
    if (_svc.status.value == CallStatus.calling ||
        _svc.status.value == CallStatus.connected) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(_svc.reattachRenderers()),
      );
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
    final s = _svc.status.value;
    if (s == CallStatus.ended) {
      // v1.6.13: drop the swap — a fresh CallScreen starts
      // unswapped anyway (dispose), this covers the 900 ms ended
      // window so no swapped layout can linger into it.
      _swapped = false;
      Future.delayed(const Duration(milliseconds: 900), () {
        if (mounted) _leave();
      });
      // v1.6.19: hard 3 s fallback (see _armEndedLeave) — the
      // 900 ms maybePop above is fire-and-forget and can silently
      // pop the wrong route, so this is the guarantee.
      _armEndedLeave();
    } else if (s == CallStatus.idle) {
      // v1.6.19: the idle branch shows the same "Call ended" text
      // (the 1.5 s service auto-reset can fire before the 900 ms
      // leave, or a stacked duplicate can be sitting on idle) and
      // nothing else ever leaves it — arm the same fallback.
      _armEndedLeave();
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

  /// Hard 3 s leave fallback (v1.6.19) — THE FIX for the stuck
  /// "Call ended" / "Failed" screen.
  ///
  /// Why the old code stuck: [_leave] is one fire-and-forget
  /// maybePop() with no retry, and maybePop() acts on whatever
  /// route is on TOP — not on this screen — and returns true even
  /// when it does not pop (verified in the Flutter SDK source).
  /// So if a sheet / dialog / second stacked CallScreen was on
  /// top when the 900 ms timer fired, maybePop() popped THAT
  /// route, the single leave attempt was spent, and this screen
  /// stayed. Worse, the idle branch renders the same "Call ended"
  /// text but had NO leave trigger at all (initState and _onStatus
  /// only handled `ended`), so any screen reaching idle while
  /// mounted — the 1.5 s service auto-reset firing first, or a
  /// stacked duplicate sitting on idle — was stuck forever, with
  /// only a manual back able to leave it. Duplicate screens are
  /// possible: the accept-retry path re-fires `incoming` while
  /// this screen is open (call_service.dart ~1073), and the
  /// socket-down double-tap window in startCall can push twice.
  ///
  /// This timer is armed whenever the ended / idle screen first
  /// shows (initState when already ended/idle, _onStatus on both
  /// transitions). The 900 ms [_leave] stays the fast path; this
  /// is the guarantee: at 3 s the screen leaves FORCIBLY.
  void _armEndedLeave() {
    _endedLeaveTimer?.cancel();
    _endedLeaveTimer = Timer(const Duration(seconds: 3), _forceLeave);
  }

  /// Forced leave, escalating until this screen is gone:
  /// maybePop() first, then popUntil the first route (the app
  /// root is always HomeScreen, i.e. the inbox), then — only if
  /// this screen somehow IS the first route, which cannot happen
  /// in this app (home: HomeScreen(...), every CallScreen push
  /// goes on top of it) — one more popUntil attempt. The 350 ms
  /// waits are the pop-transition time: `mounted` only turns
  /// false once the popped route's animation finishes and it is
  /// disposed, so the check must run after it.
  Future<void> _forceLeave() async {
    if (!mounted || _forceLeaving) return;
    _forceLeaving = true;
    final navigator = Navigator.of(context);
    _svc.reset();
    await navigator.maybePop();
    await Future.delayed(const Duration(milliseconds: 350));
    if (!mounted) return;
    // maybePop() failed or popped something else on top — go
    // back to the first route (HomeScreen = inbox) for sure.
    navigator.popUntil((route) => route.isFirst);
    await Future.delayed(const Duration(milliseconds: 350));
    if (!mounted) return;
    // Still here: this screen IS the first route (unreachable in
    // this app — the root is always HomeScreen, and HomeScreen
    // cannot be rebuilt from here: its constructor needs the
    // app's ThemeController + logout callbacks from main.dart).
    // One last popUntil attempt; nothing more to escalate to.
    navigator.popUntil((route) => route.isFirst);
  }

  /// Back / leaving the call screen (v1.4.12): "App theke ber hole
  /// call kete jay" — the old code hung up here, so pressing Back,
  /// swiping away, or the app backgrounding (which drops this route
  /// under the lock screen) ENDED the call. Now leaving the screen
  /// only leaves the screen: the call keeps running (foreground
  /// service + Home banner) and the user taps the banner to come
  /// back. Only the red End button, a remote hangup, a decline of
  /// an INCOMING call, or a timeout/error ends it.
  void _onPopped() {
    final s = _svc.status.value;
    if (s == CallStatus.incoming) {
      _svc.declineIncoming();
    } else if (s == CallStatus.ended) {
      _svc.reset();
    }
    // calling / connected: deliberately NO hangup — the call lives on.
  }

  /// Double-tap the video to switch camera (v1.4.12): same path as
  /// the Switch button, plus a brief on-screen flash so the user
  /// knows the tap did something.
  void _onDoubleTapVideo() {
    if (!_svc.isVideo) return;
    setState(() {
      _switchTurns += 0.5;
      _cameraFlash = true;
    });
    unawaited(_svc.switchCamera());
    Future.delayed(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _cameraFlash = false);
    });
  }

  String _format(Duration d) {
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  /// Round call button with smooth animations (v1.1.36): a press
  /// shrinks it to 88% and springs back, the background colour
  /// cross-fades when the state flips (muted / camera off), and the
  /// icon itself cross-fades + scales instead of snapping.
  /// [isActive] = the "off" state — shown as a solid white button
  /// with a black icon so it reads at a glance. v1.6.12: ONLY the
  /// video button uses it (camera off); mute keeps its icon/label
  /// toggle but stays neutral. [spinTurns] rotates the icon
  /// (camera switch).
  Widget _roundButton({
    required IconData icon,
    required VoidCallback? onPressed,
    Color? background,
    Color? iconColor,
    double size = 56,
    double iconSize = 26,
    bool isActive = false,
    Color? activeBackground,
    double spinTurns = 0,
  }) {
    return _CallControlButton(
      icon: icon,
      onPressed: onPressed,
      background: background,
      iconColor: iconColor,
      size: size,
      iconSize: iconSize,
      isActive: isActive,
      activeBackground: activeBackground,
      spinTurns: spinTurns,
    );
  }

  /// A round call button with a label underneath it, so the action
  /// is readable at a glance (Receive / Decline / End / Mute ...).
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

  /// Small control button + label for the in-call grid
  /// (Mute / Video / Switch / Speaker ...). [background] tints
  /// the button — the red End button (v1.6.13) uses it.
  /// [size] is the % -sized button diameter (v1.6.18).
  Widget _controlWithLabel({
    required IconData icon,
    required String label,
    required VoidCallback? onPressed,
    required double size,
    bool isActive = false,
    double spinTurns = 0,
    Color? background,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _roundButton(
          icon: icon,
          onPressed: onPressed,
          size: size,
          iconSize: _controlIconSize(size),
          isActive: isActive,
          spinTurns: spinTurns,
          background: background,
        ),
        const SizedBox(height: 6),
        Text(
          label,
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.85),
            fontSize: 12,
          ),
        ),
      ],
    );
  }

  IconData _audioIcon(AudioOutput output) {
    switch (output) {
      case AudioOutput.speaker:
        return Icons.volume_up_rounded;
      case AudioOutput.bluetooth:
        return Icons.bluetooth_rounded;
      case AudioOutput.wired:
        return Icons.headset_rounded;
      case AudioOutput.earpiece:
        return Icons.phone_iphone_rounded;
    }
  }

  String _audioLabel(AudioOutput output) {
    switch (output) {
      case AudioOutput.speaker:
        return 'Speaker';
      case AudioOutput.bluetooth:
        return 'Bluetooth';
      case AudioOutput.wired:
        return 'Headset';
      case AudioOutput.earpiece:
        return 'Earpiece';
    }
  }

  /// Audio-output sheet (v1.1.36): Earpiece / Speaker / Bluetooth.
  /// Refreshes the device scan first so the Bluetooth row can say
  /// whether a device was actually found.
  Future<void> _showAudioSheet() async {
    final outputs = await _svc.refreshAudioOutputs();
    if (!mounted) return;
    final current = _svc.audioOutput.value;
    String? btName;
    for (final d in outputs) {
      if (d.label.toLowerCase().contains('bluetooth')) {
        btName = d.label;
        break;
      }
    }
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.sheetDark,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 12),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Audio output',
              style: TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            _audioSheetRow(
              sheetContext: sheetContext,
              icon: Icons.phone_iphone_rounded,
              title: 'Earpiece',
              subtitle: 'Phone earpiece',
              selected: current == AudioOutput.earpiece,
              onTap: () => _svc.setAudioOutput(AudioOutput.earpiece),
            ),
            _audioSheetRow(
              sheetContext: sheetContext,
              icon: Icons.volume_up_rounded,
              title: 'Speaker',
              subtitle: 'Loudspeaker',
              selected: current == AudioOutput.speaker,
              onTap: () => _svc.setAudioOutput(AudioOutput.speaker),
            ),
            _audioSheetRow(
              sheetContext: sheetContext,
              icon: Icons.bluetooth_rounded,
              title: 'Bluetooth',
              subtitle:
                  btName ??
                  (_svc.bluetoothAvailable.value
                      ? 'Bluetooth device found'
                      : 'No Bluetooth device found — connects automatically when one pairs'),
              selected: current == AudioOutput.bluetooth,
              onTap: () => _svc.setAudioOutput(AudioOutput.bluetooth),
            ),
            // Wired headset row (v1.4.21): shown when a wired
            // headset was seen in the last scan — the call routes
            // to it automatically when plugged in.
            if (_svc.wiredAvailable.value)
              _audioSheetRow(
                sheetContext: sheetContext,
                icon: Icons.headset_rounded,
                title: 'Headset',
                subtitle: 'Wired headset connected',
                selected: current == AudioOutput.wired,
                onTap: () => _svc.setAudioOutput(AudioOutput.wired),
              ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  Widget _audioSheetRow({
    required BuildContext sheetContext,
    required IconData icon,
    required String title,
    required String subtitle,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: selected
              ? Theme.of(context).colorScheme.primary
              : Colors.white.withValues(alpha: 0.12),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, color: Colors.white, size: 22),
      ),
      title: Text(
        title,
        style: const TextStyle(color: Colors.white, fontSize: 15),
      ),
      subtitle: Text(
        subtitle,
        style: TextStyle(
          color: Colors.white.withValues(alpha: 0.6),
          fontSize: 12,
        ),
      ),
      trailing: selected
          ? Icon(
              Icons.check_rounded,
              color: Theme.of(context).colorScheme.primary,
            )
          : null,
      onTap: () {
        onTap();
        Navigator.of(sheetContext).pop();
      },
    );
  }

  /// The in-call controls (v1.6.13): ONE row — Mute | Video |
  /// End (red, centre) | Switch | Audio-output — flush at the
  /// safe-area bottom (the Positioned below no longer adds a
  /// 24 px bottom pad). v1.6.18: sizes are % of screen width
  /// (button 15%, gap 2% since v1.9.9 — see
  /// [_controlButtonSize]) instead of the old fixed 56 dp
  /// buttons / LayoutBuilder gaps, so the row scales to the
  /// phone instead of being tuned for one width. The audio-output button is the "bluetooth"
  /// button: its icon already shows the current output
  /// (bluetooth icon when on BT) and it opens the same output
  /// sheet as before. v1.6.12 still holds: only the video
  /// button carries active/passive styling.
  Widget _buildInCallControls({required bool video}) {
    final width = MediaQuery.sizeOf(context).width;
    final buttonSize = _controlButtonSize(width);
    final gap = _controlButtonGap(width);
    final buttons = <Widget>[
      ValueListenableBuilder<bool>(
        valueListenable: _svc.isMuted,
        builder: (_, muted, _) => _controlWithLabel(
          icon: muted ? Icons.mic_off_rounded : Icons.mic_rounded,
          label: muted ? 'Unmute' : 'Mute',
          // v1.6.12: mute keeps the icon/label toggle but stays
          // neutral — ONLY the video button carries an
          // active/passive look.
          size: buttonSize,
          onPressed: _svc.toggleMute,
        ),
      ),
      if (video)
        ValueListenableBuilder<bool>(
          valueListenable: _svc.isVideoOn,
          builder: (_, videoOn, _) => _controlWithLabel(
            icon: videoOn ? Icons.videocam_rounded : Icons.videocam_off_rounded,
            label: videoOn ? 'Video' : 'Video off',
            isActive: !videoOn,
            size: buttonSize,
            onPressed: _svc.toggleVideo,
          ),
        ),
      // End, red, centre (middle of 5 on video, middle of 3
      // on voice) — v1.9.2: clearly BIGGER than the other
      // buttons (1.3x, see [_endButtonSize]).
      _controlWithLabel(
        icon: Icons.call_end_rounded,
        label: 'End',
        background: Colors.red,
        size: _endButtonSize(buttonSize),
        onPressed: () => _svc.hangup(),
      ),
      if (video)
        _controlWithLabel(
          icon: Icons.cameraswitch_rounded,
          label: 'Switch',
          spinTurns: _switchTurns,
          size: buttonSize,
          onPressed: () {
            setState(() => _switchTurns += 0.5);
            unawaited(_svc.switchCamera());
          },
        ),
      ValueListenableBuilder<AudioOutput>(
        valueListenable: _svc.audioOutput,
        builder: (_, output, _) => _controlWithLabel(
          icon: _audioIcon(output),
          label: _audioLabel(output),
          size: buttonSize,
          onPressed: _showAudioSheet,
        ),
      ),
    ];
    final children = <Widget>[];
    for (var i = 0; i < buttons.length; i++) {
      if (i > 0) children.add(SizedBox(width: gap));
      children.add(buttons[i]);
    }
    return Row(mainAxisAlignment: MainAxisAlignment.center, children: children);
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
      avatarKey: _svc.peerUsername,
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

  /// Back button at the top-left of a video call (v1.6.12):
  /// tapping it enters PiP at once — the call stays live,
  /// audio + video keep running. Circular and translucent
  /// like the other in-call chrome; opaque hit test so the
  /// tap never falls through to the video-area detector
  /// underneath (which would just hide the controls).
  Widget _pipBackButton() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => unawaited(_svc.enterPip()),
      child: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.35),
          shape: BoxShape.circle,
        ),
        child: const Icon(
          Icons.arrow_back_rounded,
          color: Colors.white,
          size: 24,
        ),
      ),
    );
  }

  static const _bgGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [AppColors.pageDark, AppColors.gradientBlack],
  );

  @override
  void dispose() {
    // v1.6.19: the 3 s ended-leave fallback must never fire after
    // the screen is gone (the normal 900 ms leave disposes first).
    _endedLeaveTimer?.cancel();
    CallScreen._openCount--;
    // v1.6.13, task 6: the screen going away disarms PiP at once
    // (isOpen is the surviving count — a second stacked
    // CallScreen, if any, keeps it armed). A stale true flag must
    // never survive the call screen: without this, Home from
    // chat / home / settings with a live call behind them PiP'd
    // the whole app. Entering PiP itself never disposes this
    // screen, so a live PiP window is untouched by this.
    _svc.setCallScreenOpen(CallScreen.isOpen);
    _pulse.dispose();
    _miniDrag.dispose();
    _svc.status.removeListener(_onStatus);
    _svc.isInPip.removeListener(_onMediaReady);
    _svc.renderersReadyNotifier.removeListener(_onMediaReady);
    _svc.peerRinging.removeListener(_onMediaReady);
    _svc.weakConnection.removeListener(_onMediaReady);
    _svc.preAnswerPreviewNotifier.removeListener(_onMediaReady);
    // v1.6.3, bug 2: give the status bar back to the theme.
    SystemChrome.setSystemUIOverlayStyle(_themeStatusBarStyle(_restoreDark));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // PICTURE-IN-PICTURE (v1.4.13): the window is tiny — show ONLY
    // the remote video (or the self preview while it connects), no
    // buttons, no text. Tapping the PiP window brings the full
    // call screen back (Android handles that); the call itself is
    // untouched by this layout switch.
    if (_svc.isInPip.value && _svc.isVideo) {
      return AnnotatedRegion<SystemUiOverlayStyle>(
        value: _callStatusBarStyle,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: _svc.renderersReady
              ? RTCVideoView(
                  _svc.remoteRenderer.srcObject != null
                      ? _svc.remoteRenderer
                      : _svc.localRenderer,
                  mirror: _svc.remoteRenderer.srcObject == null,
                )
              : const SizedBox.shrink(),
        ),
      );
    }
    return ValueListenableBuilder<CallStatus>(
      valueListenable: _svc.status,
      builder: (context, status, _) {
        // Android back during an active VIDEO call (v1.6.12)
        // goes to PiP instead of leaving the screen — the same
        // as the top-left back button. Audio calls, ringing
        // and ended keep the old behaviour (pop; _onPopped
        // decides what the pop means — incoming declines,
        // ended resets, calling/connected audio just leaves
        // the screen and the call lives on via the banner).
        final videoPip =
            _svc.isVideo &&
            (status == CallStatus.calling || status == CallStatus.connected);
        return PopScope(
          canPop: !videoPip,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) {
              _onPopped();
            } else if (videoPip) {
              unawaited(_svc.enterPip());
            }
          },
          child: Scaffold(
            backgroundColor: AppColors.pageDark,
            // v1.6.6 (see the _callStatusBarStyle comment): the
            // AnnotatedRegion is what actually keeps the white
            // status-bar icons — it wins over the underlying
            // route's AppBar region while this route is on top,
            // and the style restores itself on pop.
            body: AnnotatedRegion<SystemUiOverlayStyle>(
              value: _callStatusBarStyle,
              child: ValueListenableBuilder<CallStatus>(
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
                            : (_svc.peerRinging.value
                                  ? 'Ringing…'
                                  : 'Calling…'),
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
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 32,
                                  ),
                                  child: Text(
                                    _svc.lastError,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      color: Colors.white.withValues(
                                        alpha: 0.7,
                                      ),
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
          ),
        );
      },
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
    // Rebuilds when the camera is turned off/on mid-ring, so the
    // full-screen self view swaps for the avatar at once (v1.1.36).
    return ValueListenableBuilder<bool>(
      valueListenable: _svc.isVideoOn,
      builder: (_, videoOn, _) {
        final showSelfFullScreen =
            _svc.isVideo &&
            videoOn &&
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
                    // v1.4.20: the name + ringing text must NOT
                    // bounce. The avatar used to appear/disappear
                    // here when the self camera became ready, which
                    // shoved the name up/down on every toggle. The
                    // avatar now lives in a FIXED-height slot, so
                    // the name below never moves. The pulsing rings
                    // around the avatar are untouched (user asked
                    // to keep that animation). No scale/bounce
                    // animation on the name or the status pill —
                    // both are plain static text.
                    // No @username on the call screen (v1.4.20).
                    SizedBox(
                      height: 112,
                      child: showSelfFullScreen
                          ? const SizedBox.shrink()
                          : _pulsingAvatar(56),
                    ),
                    const SizedBox(height: 20),
                    Text(
                      name,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 26,
                        fontWeight: FontWeight.w700,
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
                    // Outgoing call (v1.6.18): the SAME one row as
                    // the connected screen — mute | video | End
                    // (red, centre) | switch | audio — flush at
                    // bottom 0. The old two-row layout (four
                    // buttons + a separate End row below) is gone;
                    // that was the gap in v1.6.13, which only
                    // arranged the connected screen. Mute / video
                    // / switch / audio are live while it rings
                    // (v1.1.36) — the local stream already exists,
                    // so these work before answer.
                    // Incoming keeps only Receive / Decline: there is
                    // no local stream yet to mute.
                    if (!accept) _buildInCallControls(video: _svc.isVideo),
                    if (accept)
                      ValueListenableBuilder<bool>(
                        valueListenable: _svc.accepting,
                        builder: (_, accepting, _) => Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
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
                            _labelledButton(
                              icon: Icons.call_end_rounded,
                              label: 'Decline',
                              background: Colors.red,
                              onPressed: () => _svc.declineIncoming(),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Mini self-view geometry (v1.6.6, bounds v1.6.9, bottom
  /// reserve v1.6.13). Default spot: top-right, flush to the
  /// top-right corner.
  Offset _miniPosFor(BuildContext context) {
    final pos = _miniDrag.value.pos;
    if (pos != null) return pos;
    final size = MediaQuery.sizeOf(context);
    final safeTop = MediaQuery.paddingOf(context).top;
    return Offset(size.width - _miniWidth, safeTop);
  }

  /// Lowest top-edge the mini may sit at (v1.6.13): just above
  /// the in-call control row — the row is flush at the
  /// safe-area bottom, so the mini's bottom edge stops
  /// [_miniControlsGap] above the row's top edge instead of at
  /// screen bottom 0 (v1.6.9). The dragged position itself is
  /// untouched by a swap: [_miniDrag] is independent of
  /// [_swapped], so the mini keeps its spot across swaps.
  double _miniBottomLimit(Size size, EdgeInsets padding) => math.max(
    padding.top,
    size.height -
        _miniHeight -
        padding.bottom -
        _controlsHeightFor(size.width) -
        _miniControlsGap,
  );

  /// Drag limits (v1.6.9, bottom v1.6.13): the mini may go flush
  /// to either side (x 0 / width - miniWidth) and down to just
  /// above the call controls — and, when pushed past a side,
  /// out to the tuck limit (-90% left / +90% right). Top stays
  /// under the status bar (padding.top).
  Offset _clampMiniPos(Offset pos, Size size, EdgeInsets padding) {
    final tuckLeft = -_miniWidth * _miniTuckFraction;
    final tuckRight = size.width - _miniWidth * (1 - _miniTuckFraction);
    return Offset(
      pos.dx.clamp(tuckLeft, tuckRight),
      pos.dy.clamp(padding.top, _miniBottomLimit(size, padding)),
    );
  }

  /// Snap on release (v1.6.9, bottom v1.6.13): past a side edge
  /// (top-left x < 0 or x > width - miniWidth) → park tucked at
  /// that edge, same height (vertically clamped); otherwise the
  /// nearest of the four corners, flush to the screen edges
  /// (0 side margins, bottom just above the controls). The tuck
  /// decision uses the top-left corner; the corner choice uses
  /// the mini's centre.
  Offset _snapMiniPos(Offset pos, Size size, EdgeInsets padding) {
    final top = padding.top;
    final bottom = _miniBottomLimit(size, padding);
    final y = pos.dy.clamp(top, bottom);
    final tuckLeft = -_miniWidth * _miniTuckFraction;
    final tuckRight = size.width - _miniWidth * (1 - _miniTuckFraction);
    if (pos.dx < 0) return Offset(tuckLeft, y);
    if (pos.dx > size.width - _miniWidth) return Offset(tuckRight, y);
    const left = 0.0;
    final right = size.width - _miniWidth;
    final corners = <Offset>[
      Offset(left, top),
      Offset(right, top),
      Offset(left, bottom),
      Offset(right, bottom),
    ];
    final center = pos + const Offset(_miniWidth / 2, _miniHeight / 2);
    var best = corners.first;
    var bestD = double.infinity;
    for (final corner in corners) {
      final d =
          (corner + const Offset(_miniWidth / 2, _miniHeight / 2) - center)
              .distanceSquared;
      if (d < bestD) {
        bestD = d;
        best = corner;
      }
    }
    return best;
  }

  /// True when the mini is parked tucked past a side edge (v1.6.9).
  bool _isMiniTucked(Offset pos, Size size) =>
      pos.dx < 0 || pos.dx > size.width - _miniWidth;

  /// Un-tuck (v1.6.9, bottom v1.6.13): back to the nearest
  /// fully-visible edge position at the same height — left tuck
  /// → x 0, right tuck → x width - miniWidth. Never a swap.
  Offset _untuckMiniPos(Offset pos, Size size, EdgeInsets padding) {
    final top = padding.top;
    final bottom = _miniBottomLimit(size, padding);
    return Offset(
      pos.dx < 0 ? 0.0 : size.width - _miniWidth,
      pos.dy.clamp(top, bottom),
    );
  }

  /// Swap transition (v1.6.13): combined fade + scale, 300 ms
  /// easeInOut in, 180 ms easeOut out (see [_swapDuration] /
  /// [_swapReverseDuration]). The old default was a bare
  /// cross-fade — two opaque full-screen textures blended for
  /// 250 ms, which reads as a ghost/flash and costs a saveLayer
  /// per texture. The scale (94% → 100%) turns the cut into a
  /// small zoom and masks the cover-crop jump between the 3:4
  /// mini and the full-screen frame (same source, different
  /// crop — the jump itself is inherent to BoxFit.cover at
  /// different aspect ratios, the animation is what hides it).
  /// Used by BOTH switchers so the full view and the mini
  /// change in the same beat.
  static Widget _swapTransition(Widget child, Animation<double> animation) {
    return FadeTransition(
      opacity: animation,
      child: ScaleTransition(
        scale: Tween<double>(begin: 0.94, end: 1.0).animate(animation),
        child: child,
      ),
    );
  }

  /// "Camera off" tile — the mini's version (v1.1.36) and the
  /// full-screen version (v1.6.13) share this; [large] is the
  /// full-screen one.
  Widget _cameraOffTile({required Key key, required bool large}) {
    return Container(
      key: key,
      color: AppColors.surfaceDark,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.videocam_off_rounded,
              color: Colors.white,
              size: large ? 64 : 28,
            ),
            SizedBox(height: large ? 12 : 6),
            Text(
              'Camera off',
              style: TextStyle(color: Colors.white, fontSize: large ? 16 : 11),
            ),
          ],
        ),
      ),
    );
  }

  /// What the mini shows (v1.6.6): my camera normally — with
  /// the Camera-off tile when the camera is off (v1.1.36) — and
  /// the peer's video once swapped. The peer has no camera-off
  /// state here; it just shows black until its frames arrive,
  /// exactly like the full-screen view while connecting.
  Widget _miniChild({required bool videoOn}) {
    if (_swapped) {
      return RTCVideoView(
        key: const ValueKey('mini-remote'),
        _svc.remoteRenderer,
        objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
      );
    }
    if (videoOn) {
      return RTCVideoView(
        key: const ValueKey('mini-local-on'),
        _svc.localRenderer,
        objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
        mirror: true,
      );
    }
    return _cameraOffTile(key: const ValueKey('mini-local-off'), large: false);
  }

  /// What the full-screen view shows (v1.6.13): the peer
  /// normally, my camera once swapped. Swapped + camera off is
  /// the trap the old code fell into: [CallService.toggleVideo]
  /// only disables the track, so the local renderer keeps its
  /// srcObject and the Texture shows the last frame FROZEN —
  /// full screen, with no sign the camera is off. Show the
  /// camera-off tile instead, like the mini does unswapped.
  Widget _fullChild({required bool videoOn}) {
    if (_swapped && !videoOn) {
      return _cameraOffTile(key: const ValueKey('full-local-off'), large: true);
    }
    return RTCVideoView(
      key: ValueKey('full-${_swapped ? 'local' : 'remote'}'),
      _swapped ? _svc.localRenderer : _svc.remoteRenderer,
      objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
      mirror: _swapped,
    );
  }

  Widget _connectedBody({
    required ColorScheme scheme,
    required String name,
    bool connecting = false,
  }) {
    final video = _svc.isVideo;
    // v1.9.2: tap-to-hide is VIDEO only — on voice calls the
    // controls stay always visible (no detector below, and the
    // animations below are forced visible).
    final hideControls = video && !_controlsVisible;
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
        // Tap the mini to swap (v1.6.6): my camera goes
        // full-screen (mirrored) and the peer drops into the
        // mini. RTCVideoView is a stateless Texture widget, so
        // swapping the renderer argument is cheap; the v1.6.13
        // fade + scale ([_swapTransition], 300 ms easeInOut)
        // hides the cut. The full view also listens to isVideoOn
        // now (v1.6.13): swapped + camera off shows the
        // camera-off tile instead of a frozen last frame.
        if (video)
          Positioned.fill(
            child: ValueListenableBuilder<bool>(
              valueListenable: _svc.isVideoOn,
              builder: (_, videoOn, _) => AnimatedSwitcher(
                duration: _swapDuration,
                reverseDuration: _swapReverseDuration,
                switchInCurve: Curves.easeInOut,
                switchOutCurve: Curves.easeOut,
                transitionBuilder: _swapTransition,
                child: _fullChild(videoOn: videoOn),
              ),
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
                    // v1.4.20: no @username on the call screen.
                    // Name is plain static text — no bounce.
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
        // v1.6.3, bug 2: top gradient scrim behind the status
        // bar — white icons stay readable over any camera frame,
        // however bright. Video only; the audio layout is already
        // black so light icons are enough there. % height (12%
        // of screen height, capped at 96). IgnorePointer so the
        // tap-to-hide-controls detector below still gets taps.
        if (video)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: math.min(Responsive.hPct(context, 0.12), 96.0),
            child: IgnorePointer(
              child: Container(
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color.fromRGBO(0, 0, 0, 0.55), Colors.transparent],
                  ),
                ),
              ),
            ),
          ),
        // Tap the video area to hide / show the top bar +
        // controls (v1.1.36, WhatsApp-style). Translucent so it
        // never blocks the buttons sitting above it in the
        // stack. Double-tap switches the camera (v1.4.12) — a
        // single tap still toggles the controls, the double-tap
        // is a separate gesture and does not fire the single
        // tap. v1.9.2: VIDEO only — voice calls keep their
        // controls always visible, so no detector here.
        if (video)
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () => setState(() => _controlsVisible = !_controlsVisible),
              onDoubleTap: _onDoubleTapVideo,
            ),
          ),
        // Double-tap camera-switch flash (v1.4.12).
        if (_cameraFlash)
          Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(24),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.switch_camera_rounded,
                    color: Colors.white,
                    size: 20,
                  ),
                  SizedBox(width: 8),
                  Text(
                    'Camera switched',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        // Name + timer on top, with a back button at the
        // top-left on video calls (v1.6.12): tapping it shrinks
        // the call into the PiP window — the call keeps running.
        // The Row keeps the name + timer centred: back button
        // (or an equal spacer on audio calls) on the left, the
        // same-width spacer on the right.
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: SafeArea(
            // v1.9.2: hide/show is fade + a slight slide up,
            // 280 ms easeInOut — the old code was fade-only.
            child: AnimatedSlide(
              offset: hideControls ? const Offset(0, -0.25) : Offset.zero,
              duration: const Duration(milliseconds: 280),
              curve: Curves.easeInOut,
              child: AnimatedOpacity(
                opacity: hideControls ? 0 : 1,
                duration: const Duration(milliseconds: 280),
                curve: Curves.easeInOut,
                child: Column(
                  children: [
                    const SizedBox(height: 8),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (video)
                          IgnorePointer(
                            ignoring: hideControls,
                            child: _pipBackButton(),
                          )
                        else
                          const SizedBox(width: 44),
                        Expanded(
                          child: Column(
                            children: [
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
                              // Weak-connection pill (v1.6.13, task 2):
                              // SMALL amber pill under the timer, top
                              // area, non-blocking — it shows while
                              // the network is weak (RTT > 400 ms,
                              // loss > 5%, or inbound video < 80 kbps)
                              // and clears ~10 s after recovery. It
                              // lives in the same top bar as the
                              // timer, so it hides with the controls
                              // on tap, exactly like the timer does.
                              ValueListenableBuilder<bool>(
                                valueListenable: _svc.weakConnection,
                                builder: (_, weak, _) {
                                  if (!weak) return const SizedBox.shrink();
                                  return Padding(
                                    padding: const EdgeInsets.only(top: 6),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.amber.withValues(
                                          alpha: 0.9,
                                        ),
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      child: const Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.signal_wifi_bad_rounded,
                                            color: Colors.black,
                                            size: 13,
                                          ),
                                          SizedBox(width: 4),
                                          Text(
                                            'Weak connection',
                                            style: TextStyle(
                                              color: Colors.black,
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 44),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        // Local preview, video calls only — DRAGGABLE (v1.6.6,
        // bounds + tuck v1.6.9, bottom reserve v1.6.13). The
        // finger follows it with no jump on grab (the grab offset
        // inside the mini is subtracted), it snaps with an
        // animation on release — nearest corner, flush to the
        // edges (sides 0, bottom just above the control row) —
        // or parks tucked 90% off-screen when pushed past a
        // side edge. A TAP on a tucked mini brings it back
        // fully on-screen and never swaps; a tap on a
        // fully-visible mini swaps it with the full-screen
        // video. A drag never triggers the swap: the gesture
        // arena separates pan from tap, and onTapUp also checks
        // the finger's measured travel (see below).
        //
        // v1.6.13: the drag position lives in [_miniDrag], and
        // the AnimatedPositioned rebuilds through this
        // ValueListenableBuilder only — dragging no longer
        // rebuilds the full video, top bar and controls on every
        // pointer move. The GestureDetector is passed as the
        // builder's `child`, so it is not even rebuilt on drag
        // frames; the drag handlers only write the notifier
        // (no setState), the swap tap still uses setState.
        if (video)
          ValueListenableBuilder<_MiniDragState>(
            valueListenable: _miniDrag,
            builder: (context, drag, child) {
              final pos = _miniPosFor(context);
              return AnimatedPositioned(
                duration: drag.dragging
                    ? Duration.zero
                    : const Duration(milliseconds: 250),
                curve: Curves.easeOut,
                left: pos.dx,
                top: pos.dy,
                width: _miniWidth,
                height: _miniHeight,
                child: child!,
              );
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: (details) {
                final pos = _miniPosFor(context);
                _miniGrabOffset = details.globalPosition - pos;
                _miniDrag.value = _MiniDragState(pos, true);
              },
              onPanUpdate: (details) {
                final size = MediaQuery.sizeOf(context);
                final padding = MediaQuery.paddingOf(context);
                _miniDrag.value = _MiniDragState(
                  _clampMiniPos(
                    details.globalPosition - _miniGrabOffset,
                    size,
                    padding,
                  ),
                  true,
                );
              },
              onPanEnd: (_) {
                final size = MediaQuery.sizeOf(context);
                final padding = MediaQuery.paddingOf(context);
                _miniDrag.value = _MiniDragState(
                  _snapMiniPos(_miniPosFor(context), size, padding),
                  false,
                );
              },
              onPanCancel: () {
                if (!_miniDrag.value.dragging) return;
                final size = MediaQuery.sizeOf(context);
                final padding = MediaQuery.paddingOf(context);
                _miniDrag.value = _MiniDragState(
                  _snapMiniPos(_miniPosFor(context), size, padding),
                  false,
                );
              },
              onTapDown: (details) {
                _miniTapDownPos = details.globalPosition;
              },
              onTapCancel: () {
                _miniTapDownPos = null;
              },
              onTapUp: (details) {
                // Tap, not drag (v1.6.13): the arena already
                // separates a real pan from a tap, but a slow
                // drag under the pan slop still wins the tap —
                // so measure the finger's travel between down
                // and up and only swap when it barely moved.
                final down = _miniTapDownPos;
                _miniTapDownPos = null;
                if (down == null ||
                    (details.globalPosition - down).distance >= _miniTapSlop) {
                  return;
                }
                // v1.6.9: a tucked mini un-tucks FIRST — tap
                // brings it back fully on-screen at the same
                // height and never swaps. A fully-visible mini
                // swaps with the full-screen video, as in 1.6.6.
                // The dragged position is kept across the swap:
                // [_miniDrag] is independent of [_swapped].
                final size = MediaQuery.sizeOf(context);
                final padding = MediaQuery.paddingOf(context);
                final pos = _miniPosFor(context);
                if (_isMiniTucked(pos, size)) {
                  _miniDrag.value = _MiniDragState(
                    _untuckMiniPos(pos, size, padding),
                    false,
                  );
                } else {
                  setState(() => _swapped = !_swapped);
                }
              },
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: ValueListenableBuilder<bool>(
                  valueListenable: _svc.isVideoOn,
                  builder: (_, videoOn, _) => AnimatedSwitcher(
                    duration: _swapDuration,
                    reverseDuration: _swapReverseDuration,
                    switchInCurve: Curves.easeInOut,
                    switchOutCurve: Curves.easeOut,
                    transitionBuilder: _swapTransition,
                    child: _miniChild(videoOn: videoOn),
                  ),
                ),
              ),
            ),
          ),
        // Controls at the bottom (v1.1.36, one row + flush at
        // the safe-area bottom v1.6.13): Mute / Video / End /
        // Switch / Audio in a single row, no gap below it — the
        // old 24 px bottom pad is gone. Hides with the top bar
        // when the video area is tapped — v1.9.2: fade + a
        // slight slide down, 280 ms easeInOut (the old code
        // was fade-only), video calls only.
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: SafeArea(
            child: AnimatedSlide(
              offset: hideControls ? const Offset(0, 0.35) : Offset.zero,
              duration: const Duration(milliseconds: 280),
              curve: Curves.easeInOut,
              child: AnimatedOpacity(
                opacity: hideControls ? 0 : 1,
                duration: const Duration(milliseconds: 280),
                curve: Curves.easeInOut,
                child: IgnorePointer(
                  ignoring: hideControls,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: _buildInCallControls(video: video),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Animated round call button (v1.1.36) — press scale + background
/// cross-fade + icon cross-fade/scale + optional icon rotation.
/// Stateful so the press scale lives on the button itself and does
/// not rebuild the whole call screen on every tap-down.
class _CallControlButton extends StatefulWidget {
  const _CallControlButton({
    required this.icon,
    required this.onPressed,
    this.background,
    this.iconColor,
    this.size = 56,
    this.iconSize = 26,
    this.isActive = false,
    this.activeBackground,
    this.spinTurns = 0,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final Color? background;
  final Color? iconColor;
  final double size;
  final double iconSize;
  final bool isActive;
  final Color? activeBackground;
  final double spinTurns;

  @override
  State<_CallControlButton> createState() => _CallControlButtonState();
}

class _CallControlButtonState extends State<_CallControlButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final activeBg = widget.activeBackground ?? Colors.white;
    return GestureDetector(
      onTapDown: (_) => setState(() => _pressed = true),
      onTapUp: (_) => setState(() => _pressed = false),
      onTapCancel: () => setState(() => _pressed = false),
      onTap: widget.onPressed,
      child: AnimatedScale(
        scale: _pressed ? 0.88 : 1.0,
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            color: widget.isActive
                ? activeBg
                : widget.background ?? Colors.white.withValues(alpha: 0.15),
            shape: BoxShape.circle,
          ),
          child: Center(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              transitionBuilder: (child, animation) => ScaleTransition(
                scale: animation,
                child: FadeTransition(opacity: animation, child: child),
              ),
              child: AnimatedRotation(
                key: ValueKey(widget.icon),
                turns: widget.spinTurns,
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeInOut,
                child: Icon(
                  widget.icon,
                  color: widget.isActive
                      ? Colors.black
                      : widget.iconColor ?? Colors.white,
                  size: widget.iconSize,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
