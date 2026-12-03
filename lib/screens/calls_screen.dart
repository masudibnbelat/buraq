// Location: lib/screens/calls_screen.dart
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../services/api_client.dart';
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
  String? _peerAvatarUrl;
  bool _peerHasAvatar = false;

  /// Tap the video area to hide / show the top bar + controls
  /// (v1.1.36, WhatsApp-style). Hidden controls ignore taps.
  bool _controlsVisible = true;

  /// Camera-switch spin: half a turn per tap, animated (v1.1.36).
  double _switchTurns = 0;

  /// Double-tap camera-switch feedback (v1.4.12): a brief
  /// "Camera switched" chip in the middle of the video.
  bool _cameraFlash = false;

  /// Draggable mini self-view + tap-to-swap (v1.6.6).
  /// [_swapped] puts my camera full-screen and the peer in the
  /// mini. [_miniPos] is the mini's top-left corner (null =
  /// default top-right); [_miniDragging] kills the snap
  /// animation while the finger is down so the view follows it
  /// exactly, with no jump on grab ([_miniGrabOffset] is the
  /// finger's offset inside the mini when the drag started).
  /// [_miniDragDistance] tells a tap apart from a drag.
  bool _swapped = false;
  Offset? _miniPos;
  bool _miniDragging = false;
  Offset _miniGrabOffset = Offset.zero;
  double _miniDragDistance = 0;

  static const _miniWidth = 108.0;
  static const _miniHeight = 144.0;
  static const _miniMargin = 12.0;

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
    // Picture-in-picture (v1.4.13): MainActivity reports PiP
    // entry/exit over the "burak/pip" channel — rebuild so the
    // screen drops to the video-only PiP layout.
    _svc.isInPip.addListener(_onMediaReady);
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat();
    if (_svc.status.value == CallStatus.ended) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _leave());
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
  /// [isActive] = the "off / on" state (muted, camera off) — shown
  /// as a solid white button with a black icon so it reads at a
  /// glance. [spinTurns] rotates the icon (camera switch).
  Widget _roundButton({
    required IconData icon,
    required VoidCallback? onPressed,
    Color? background,
    Color? iconColor,
    double size = 56,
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
  /// (Mute / Video / Switch / Speaker ...).
  Widget _controlWithLabel({
    required IconData icon,
    required String label,
    required VoidCallback? onPressed,
    bool isActive = false,
    double spinTurns = 0,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _roundButton(
          icon: icon,
          onPressed: onPressed,
          size: 56,
          isActive: isActive,
          spinTurns: spinTurns,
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
      backgroundColor: const Color(0xFF242424),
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
              subtitle: btName ??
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

  /// The in-call controls (v1.1.36): row 1 is Mute, Video on/off
  /// + Camera switch (video only) and the Audio-output button;
  /// row 2 is the big red End button, centred on its own. Every
  /// button animates (press scale + icon cross-fade, see
  /// [_CallControlButton]).
  Widget _buildInCallControls({required bool video}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            ValueListenableBuilder<bool>(
              valueListenable: _svc.isMuted,
              builder: (_, muted, _) => _controlWithLabel(
                icon: muted ? Icons.mic_off_rounded : Icons.mic_rounded,
                label: muted ? 'Unmute' : 'Mute',
                isActive: muted,
                onPressed: _svc.toggleMute,
              ),
            ),
            if (video) ...[
              const SizedBox(width: 20),
              ValueListenableBuilder<bool>(
                valueListenable: _svc.isVideoOn,
                builder: (_, videoOn, _) => _controlWithLabel(
                  icon: videoOn
                      ? Icons.videocam_rounded
                      : Icons.videocam_off_rounded,
                  label: videoOn ? 'Video' : 'Video off',
                  isActive: !videoOn,
                  onPressed: _svc.toggleVideo,
                ),
              ),
              const SizedBox(width: 20),
              _controlWithLabel(
                icon: Icons.cameraswitch_rounded,
                label: 'Switch',
                spinTurns: _switchTurns,
                onPressed: () {
                  setState(() => _switchTurns += 0.5);
                  unawaited(_svc.switchCamera());
                },
              ),
            ],
            const SizedBox(width: 20),
            ValueListenableBuilder<AudioOutput>(
              valueListenable: _svc.audioOutput,
              builder: (_, output, _) => _controlWithLabel(
                icon: _audioIcon(output),
                label: _audioLabel(output),
                onPressed: _showAudioSheet,
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),
        _labelledButton(
          icon: Icons.call_end_rounded,
          label: 'End',
          background: Colors.red,
          onPressed: () => _svc.hangup(),
        ),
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
    CallScreen._openCount--;
    _pulse.dispose();
    _svc.status.removeListener(_onStatus);
    _svc.isInPip.removeListener(_onMediaReady);
    _svc.renderersReadyNotifier.removeListener(_onMediaReady);
    _svc.peerRinging.removeListener(_onMediaReady);
    _svc.preAnswerPreviewNotifier.removeListener(_onMediaReady);
    // v1.6.3, bug 2: give the status bar back to the theme.
    SystemChrome.setSystemUIOverlayStyle(
      _themeStatusBarStyle(_restoreDark),
    );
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
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _onPopped();
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF1B1B1B),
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
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 32),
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
    // Rebuilds when the camera is turned off/on mid-ring, so the
    // full-screen self view swaps for the avatar at once (v1.1.36).
    return ValueListenableBuilder<bool>(
      valueListenable: _svc.isVideoOn,
      builder: (_, videoOn, _) {
        final showSelfFullScreen = _svc.isVideo &&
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
                    // Outgoing call: mute / video / switch / audio are
                    // live while it rings (v1.1.36) — the local stream
                    // already exists, so these work before answer.
                    // Incoming keeps only Receive / Decline: there is
                    // no local stream yet to mute.
                    if (!accept) ...[
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          ValueListenableBuilder<bool>(
                            valueListenable: _svc.isMuted,
                            builder: (_, muted, _) => _roundButton(
                              icon: muted
                                  ? Icons.mic_off_rounded
                                  : Icons.mic_rounded,
                              isActive: muted,
                              size: 48,
                              onPressed: _svc.toggleMute,
                            ),
                          ),
                          if (_svc.isVideo) ...[
                            const SizedBox(width: 16),
                            _roundButton(
                              icon: videoOn
                                  ? Icons.videocam_rounded
                                  : Icons.videocam_off_rounded,
                              isActive: !videoOn,
                              size: 48,
                              onPressed: _svc.toggleVideo,
                            ),
                            const SizedBox(width: 16),
                            _roundButton(
                              icon: Icons.cameraswitch_rounded,
                              size: 48,
                              spinTurns: _switchTurns,
                              onPressed: () {
                                setState(() => _switchTurns += 0.5);
                                unawaited(_svc.switchCamera());
                              },
                            ),
                          ],
                          const SizedBox(width: 16),
                          ValueListenableBuilder<AudioOutput>(
                            valueListenable: _svc.audioOutput,
                            builder: (_, output, _) => _roundButton(
                              icon: _audioIcon(output),
                              size: 48,
                              onPressed: _showAudioSheet,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 20),
                    ],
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
      },
    );
  }

  /// Mini self-view geometry (v1.6.6). Default spot: top-right,
  /// below the name/timer header (the old fixed spot).
  Offset _miniPosFor(BuildContext context) {
    if (_miniPos != null) return _miniPos!;
    final size = MediaQuery.sizeOf(context);
    final safeTop = MediaQuery.paddingOf(context).top;
    return Offset(
      size.width - _miniMargin - _miniWidth,
      math.max(76.0, safeTop + 8),
    );
  }

  /// Keep the mini fully on-screen, above the bottom controls
  /// (~180 tall: two button rows + padding).
  Offset _clampMiniPos(Offset pos, Size size, EdgeInsets padding) {
    final bottomLimit = size.height - padding.bottom - 180 - _miniHeight;
    return Offset(
      pos.dx.clamp(_miniMargin, size.width - _miniMargin - _miniWidth),
      pos.dy.clamp(
        padding.top + 8,
        math.max(padding.top + 8, bottomLimit),
      ),
    );
  }

  /// Nearest of the four corners (same margins) for the snap
  /// on release — judged by the mini's centre.
  Offset _snapMiniPos(Offset pos, Size size, EdgeInsets padding) {
    final top = padding.top + 8;
    final bottom = math.max(
      top,
      size.height - padding.bottom - 180 - _miniHeight,
    );
    final left = _miniMargin;
    final right = size.width - _miniMargin - _miniWidth;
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
    return Container(
      key: const ValueKey('mini-local-off'),
      color: const Color(0xFF2B2B2B),
      child: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.videocam_off_rounded,
              color: Colors.white,
              size: 28,
            ),
            SizedBox(height: 6),
            Text(
              'Camera off',
              style: TextStyle(
                color: Colors.white,
                fontSize: 11,
              ),
            ),
          ],
        ),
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
        // Tap the mini to swap (v1.6.6): my camera goes
        // full-screen (mirrored) and the peer drops into the
        // mini. RTCVideoView is a stateless Texture widget, so
        // swapping the renderer argument is cheap; the
        // AnimatedSwitcher fade hides the cut.
        if (video)
          Positioned.fill(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 250),
              child: RTCVideoView(
                key: ValueKey('full-${_swapped ? 'local' : 'remote'}'),
                _swapped ? _svc.localRenderer : _svc.remoteRenderer,
                objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                mirror: _swapped,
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
                    colors: [
                      Color.fromRGBO(0, 0, 0, 0.55),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
          ),
        // Tap the video area to hide / show the top bar +
        // controls (v1.1.36). Translucent so it never blocks the
        // buttons sitting above it in the stack. Double-tap
        // switches the camera (v1.4.12) — a single tap still
        // toggles the controls, the double-tap is a separate
        // gesture and does not fire the single tap.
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
        // Name + timer on top.
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: SafeArea(
            child: AnimatedOpacity(
              opacity: _controlsVisible ? 1 : 0,
              duration: const Duration(milliseconds: 250),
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
        ),
        // Local preview, video calls only — DRAGGABLE (v1.6.6).
        // The finger follows it with no jump on grab (the grab
        // offset inside the mini is subtracted), it snaps with
        // an animation to the nearest corner on release, stays
        // clamped on-screen (safe area + above the bottom
        // controls), and a TAP swaps it with the full-screen
        // video. A drag never triggers the swap: the gesture
        // arena separates pan from tap, and onTap is also
        // guarded by the dragged distance.
        if (video)
          AnimatedPositioned(
            duration: _miniDragging
                ? Duration.zero
                : const Duration(milliseconds: 250),
            curve: Curves.easeOut,
            left: _miniPosFor(context).dx,
            top: _miniPosFor(context).dy,
            width: _miniWidth,
            height: _miniHeight,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: (details) {
                final pos = _miniPosFor(context);
                setState(() {
                  _miniDragging = true;
                  _miniDragDistance = 0;
                  _miniGrabOffset = details.globalPosition - pos;
                });
              },
              onPanUpdate: (details) {
                final size = MediaQuery.sizeOf(context);
                final padding = MediaQuery.paddingOf(context);
                setState(() {
                  _miniDragDistance += details.delta.distance;
                  _miniPos = _clampMiniPos(
                    details.globalPosition - _miniGrabOffset,
                    size,
                    padding,
                  );
                });
              },
              onPanEnd: (_) {
                final size = MediaQuery.sizeOf(context);
                final padding = MediaQuery.paddingOf(context);
                setState(() {
                  _miniDragging = false;
                  _miniPos = _snapMiniPos(_miniPosFor(context), size, padding);
                });
              },
              onPanCancel: () {
                if (!_miniDragging) return;
                final size = MediaQuery.sizeOf(context);
                final padding = MediaQuery.paddingOf(context);
                setState(() {
                  _miniDragging = false;
                  _miniPos = _snapMiniPos(_miniPosFor(context), size, padding);
                });
              },
              onTap: () {
                // Tap, not drag: the arena already separates
                // them; the distance guard covers a slow drag
                // that never passed the pan slop.
                if (_miniDragDistance < 12) {
                  setState(() => _swapped = !_swapped);
                }
              },
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: ValueListenableBuilder<bool>(
                  valueListenable: _svc.isVideoOn,
                  builder: (_, videoOn, _) => AnimatedSwitcher(
                    duration: const Duration(milliseconds: 250),
                    child: _miniChild(videoOn: videoOn),
                  ),
                ),
              ),
            ),
          ),
        // Controls at the bottom (v1.1.36): Mute / Video / Switch
        // / Audio on row 1, big red End on row 2. Fades out with
        // the top bar when the video area is tapped.
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: SafeArea(
            child: AnimatedOpacity(
              opacity: _controlsVisible ? 1 : 0,
              duration: const Duration(milliseconds: 250),
              child: IgnorePointer(
                ignoring: !_controlsVisible,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 24, top: 12),
                  child: _buildInCallControls(video: video),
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
    this.isActive = false,
    this.activeBackground,
    this.spinTurns = 0,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final Color? background;
  final Color? iconColor;
  final double size;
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
                  size: 26,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
