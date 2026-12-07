import 'dart:async';
import 'dart:convert';

import 'package:audioplayers/audioplayers.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/models.dart';
import 'auth_service.dart';
import 'chat_service.dart';
import 'chat_store.dart';
import 'local_db.dart';
import 'notification_service.dart';
import 'pending_incoming_call.dart';
import 'turn_credentials.dart';

enum CallStatus { idle, calling, incoming, connected, ended }

/// Audio output route (v1.1.36): earpiece / speaker / Bluetooth.
/// `wired` (v1.4.21) is a plugged-in wired headset — a separate
/// route, not Bluetooth, so the sheet can show it as "Headset".
enum AudioOutput { earpiece, speaker, bluetooth, wired }

/// 1-1 voice/video calls (Phase 3, WebRTC).
///
/// Signaling rides the existing WebSocket: the server relays `signal`
/// frames live (SDP/ICE are opaque to it, never stored) — see ws.rs.
/// Media is peer-to-peer. Google's free STUN is tried first; the
/// free OpenRelay TURN (openrelayproject) is the fallback for
/// symmetric NATs and mobile data, where STUN-only calls never
/// connect. No paid TURN anywhere.
///
/// One call at a time. The service is a singleton; CallScreen reads
/// everything from here, and Home listens to `incoming` so an incoming
/// call shows even while the user is inside a chat. The mic/camera
/// permission prompt comes from the WebRTC plugin on the first call.
/// Backgrounded incoming calls also raise a persistent full-screen
/// notification (NotificationService) — it stays until the call is
/// answered, declined, or the 30 s no-answer timer fires.
///
/// ENDED AUTO-RESET (v1.1.7): any transition to `ended` schedules a
/// return to `idle` after ~1.5s. Before this, a call that ended while
/// no CallScreen was open (e.g. no-answer on a backgrounded call)
/// left the status stuck at `ended` forever, so the next incoming
/// offer was auto-declined and startCall returned false.
///
/// RINGTONE + MISSED CALL (v1.1.24): incoming calls ring in-app
/// (assets/ringtone.wav, looped) and outgoing calls play a ringback
/// (assets/ringback.wav) — the notification sound alone never rang
/// while the app was open. The caller sends a 'missed-call'
/// envelope when a call is never answered (30 s timeout, decline,
/// or hang-up while ringing); the server still covers the
/// offline-callee case, so the two never double.
///
/// MISSED-CALL GUARDS (v1.1.35): the server stores the pending call
/// at offer time (push-to-ring) and can deliver its missed-call row
/// / push WHILE the phone is still ringing — and replay it on
/// every reconnect. So a missed-call envelope is NEVER written on
/// invite receipt: Home/ChatScreen route it through
/// [recordMissedCall], which drops it while the call still rings,
/// drops it when the call was answered, and dedups re-deliveries.
/// The callee also writes its own missed row locally when the call
/// actually ends unanswered (decline / no-answer timeout / caller
/// hang-up while ringing), through [_writeCallHistoryRow] — so the
/// row exists even if the caller's envelope is lost, and the
/// envelope arriving later dedups against it instead of doubling.
/// An answered call writes 'Incoming/Outgoing video|voice call •
/// mm:ss' instead — never 'Missed'.
class CallService {
  CallService._() {
    // PiP state comes back from MainActivity (onPictureInPicture-
    // ModeChanged) over the "burak/pip" channel — CallScreen
    // listens to this and renders the video-only PiP layout.
    _pipChannel.setMethodCallHandler((call) async {
      if (call.method == 'pipChanged') {
        isInPip.value = call.arguments as bool? ?? false;
      } else if (call.method == 'pipDismissed') {
        // v1.4.15: the PiP window was closed/dismissed (the activity
        // is finishing) — NOT a hangup. Keep the whole call alive.
        unawaited(onPipDismissed());
      }
      return null;
    });
    // v2.6.4: native headset plug/unplug pushes (see
    // [_audioChannel] above). Debounced like the webrtc hook —
    // one plug fires several events in a row.
    _audioChannel.setMethodCallHandler((call) async {
      if (call.method == 'headsetChanged') {
        _deviceChangeTimer?.cancel();
        _deviceChangeTimer = Timer(
          const Duration(milliseconds: 300),
          () => unawaited(_onAudioDevicesChanged()),
        );
      }
      return null;
    });
  }
  static final CallService instance = CallService._();

  /// ICE servers come from [TurnCredentials] (v1.4.39): Google STUN
  /// first, then Metered static-auth TURN on
  /// staticauth.openrelay.metered.ca (time-limited HMAC credentials
  /// computed at setup — the old static `openrelayproject` pair on
  /// openrelay.metered.ca is no longer documented by Metered and
  /// stopped allocating, which is why calls stuck on
  /// "Connecting…" after accept and then failed), plus the legacy
  /// OpenRelay entries as a fallback. Built fresh per call so the
  /// 24 h credential is never stale.

  static const _noAnswerTimeout = Duration(seconds: 30);

  /// Answered-but-still-connecting timeout (v1.6.0): 45 s, longer
  /// than the 30 s no-answer window. TURN gathering over mobile
  /// data — TCP/TLS allocation, then DTLS — routinely takes
  /// longer than 30 s, so the old shared 30 s timer could kill a
  /// call (or spend its one ICE restart) while the first gather
  /// was still in flight. The no-answer case keeps 30 s.
  static const _connectingTimeout = Duration(seconds: 45);

  final ValueNotifier<CallStatus> status = ValueNotifier(CallStatus.idle);

  // SCREEN WAKELOCK (v1.6.10): the screen timed out and went dark
  // mid-call (audio AND video) because nothing ever held a
  // wakelock — no package, no FLAG_KEEP_SCREEN_ON anywhere. The
  // wakelock is tied to the ACTIVE CALL, not to one widget: it is
  // enabled on every entry into a live call (outgoing, incoming
  // offer, adopted pending call, rejoin) and disabled in _cleanup
  // and _resetState, which run on EVERY end path — so it can never
  // leak past a call and the phone's normal timeout returns after
  // hangup. No proximity-sensor auto-off: the user wants the
  // screen ON during audio calls too. The guard flag makes
  // enable/disable idempotent and safe to call twice; every call
  // is best-effort (a missing platform channel must never break
  // the call itself).
  bool _wakelockOn = false;

  Future<void> _enableWakelock() async {
    if (_wakelockOn) return;
    _wakelockOn = true;
    try {
      await WakelockPlus.enable();
    } catch (_) {}
  }

  Future<void> _disableWakelock() async {
    if (!_wakelockOn) return;
    _wakelockOn = false;
    try {
      await WakelockPlus.disable();
    } catch (_) {}
  }

  /// True when an offer arrived while idle. Home shows the call
  /// screen for it; cleared once the screen is shown or the call is
  /// declined.
  final ValueNotifier<bool> incoming = ValueNotifier(false);

  final ValueNotifier<bool> isMuted = ValueNotifier(false);
  final ValueNotifier<bool> isSpeakerOn = ValueNotifier(false);

  /// Audio output route (v1.1.36): earpiece / speaker / bluetooth /
  /// wired headset (v1.4.21). The old code only had a speaker on/off
  /// bool — there was no way to pick Bluetooth at all. The UI shows
  /// this as one button that opens a sheet with the choices.
  final ValueNotifier<AudioOutput> audioOutput = ValueNotifier(
    AudioOutput.earpiece,
  );

  /// True when a Bluetooth audio device was seen in the last
  /// enumerateDevices() scan (v1.1.36). The sheet shows it so the
  /// user can tell before tapping Bluetooth.
  final ValueNotifier<bool> bluetoothAvailable = ValueNotifier(false);

  /// True when a wired headset was seen in the last
  /// enumerateDevices() scan (v1.4.21). The sheet shows a Headset
  /// row for it, same as Bluetooth.
  final ValueNotifier<bool> wiredAvailable = ValueNotifier(false);

  /// Camera on/off (v1.1.36): false = my video track is disabled,
  /// the peer sees a frozen/black frame and my PiP shows
  /// "Camera off". The track is NOT stopped, so turning it back on
  /// is instant and needs no renegotiation.
  final ValueNotifier<bool> isVideoOn = ValueNotifier(true);

  final ValueNotifier<Duration> elapsed = ValueNotifier(Duration.zero);

  /// True while the activity is in Android picture-in-picture
  /// (v1.4.13). Set from MainActivity over the "burak/pip" channel;
  /// CallScreen renders a video-only layout while this is true.
  final ValueNotifier<bool> isInPip = ValueNotifier(false);

  static const _pipChannel = MethodChannel('burak/pip');

  /// Native headset truth (v2.6.4, channel "burak/audio"): the
  /// OS (AudioManager.getDevices) says whether a wired or
  /// Bluetooth headset is REALLY connected. Installed in the
  /// constructor: MainActivity pushes "headsetChanged" on every
  /// plug/unplug (wired + Bluetooth), so Dart hears it even
  /// while ringing — flutter_webrtc's ondevicechange alone
  /// missed plugs then, because its AudioSwitch is not started
  /// until the first getUserMedia.
  static const _audioChannel = MethodChannel('burak/audio');

  /// The ring sound currently looping ('ringtone.wav' /
  /// 'ringback.wav'), or null when nothing rings (v2.6.4). A
  /// headset plug/unplug mid-ring restarts it (see
  /// [_onAudioDevicesChanged]) so the ring moves to the new
  /// route instead of staying on the old one.
  String? _ringAsset;

  /// Whether a CallScreen is currently mounted (v1.6.13, task 6).
  /// Set by CallScreen in initState/dispose — the screen is the
  /// authority for PiP, not the call state alone. A live video
  /// call can outlive its screen (leaving the screen never hangs
  /// up, the lock screen can drop the route, PiP dismiss tears
  /// the activity down, a notification can push another screen
  /// on top), and while no screen is mounted the user is on chat
  /// / home / settings — Home from there must just background
  /// the app, never shrink it into a PiP window. [_syncPipEnabled]
  /// reads this, so every call-state sync (start / answer /
  /// connect / resume / rejoin) can only arm PiP while the call
  /// screen is actually up. Audio calls never arm it (see there).
  bool _callScreenOpen = false;

  /// CallScreen mounted / unmounted (v1.6.13, task 6). Re-syncs
  /// PiP at once: mounting re-arms it for a live video call
  /// (e.g. returning via the Home banner), unmounting disarms it
  /// so a stale true flag can never survive the screen going
  /// away. Safe to call with no call live — the sync just sends
  /// false. Never throws; never touches the call itself.
  void setCallScreenOpen(bool open) {
    _callScreenOpen = open;
    unawaited(_syncPipEnabled());
  }

  /// Persisted active call (v1.4.13, swipe-away survival): the
  /// peer / call id / kind / who called, written on start, answer
  /// and connect, cleared on every real end. If Android kills the
  /// app process while a call is live, the next launch reads this
  /// and rejoins the SAME call (see tryRejoinPersistedCall) instead
  /// of the other side getting a hangup. `savedAtMs` is refreshed
  /// on every save, so the rejoin window runs from the last time
  /// the call was known alive, not from when the call started.
  ///
  /// v1.6.0 (item 10): the window is 10 minutes, not 2. The peer
  /// never ends the call when this side's socket drops (the server
  /// sends no hangup on disconnect, and ICE `disconnected` after
  /// `connected` never ends a call here either), so a longer
  /// window is safe — and 2 minutes was too short for a real
  /// kill: unlock the phone, find the notification, reopen the
  /// app, wait for the socket, and the window was already gone.
  /// A rejoin to a call the peer already ended is ignored by the
  /// peer (its status is idle) and fails locally on the connecting
  /// timeout, so a stale window costs one failed rejoin, never a
  /// ghost call.
  static const _persistedCallKey = 'active_call_v1';
  static const _rejoinWindow = Duration(minutes: 10);

  final RTCVideoRenderer localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer remoteRenderer = RTCVideoRenderer();

  String peerUsername = '';
  String peerDisplayName = '';
  bool isVideo = true;

  /// Why the last call ended ('Call ended', 'No answer', ...).
  String endReason = '';

  /// Why the last call failed to start / be answered ('' = no error).
  /// Screens can show this instead of failing silently.
  String lastError = '';

  RTCPeerConnection? _pc;
  MediaStream? _localStream;

  /// The peer's stream, kept (v1.4.15) so the remote video can be
  /// re-bound after the FlutterView is recreated (PiP dismiss /
  /// activity relaunch). onTrack used to set the renderer and drop
  /// the stream — after a view recreation there was then no way to
  /// re-attach it, so the returning call could show a black remote
  /// video even though the PeerConnection was still alive.
  MediaStream? _remoteStream;
  Map<String, dynamic>? _pendingOffer;

  /// True while an incoming call adopted from the stored pending
  /// call (v1.6.0, item 9) is ringing WITHOUT its offer SDP yet:
  /// the FCM push woke the app, but the socket has not forwarded
  /// the stored offer. [acceptIncoming] waits briefly for the
  /// offer instead of failing at once, and the offer handler
  /// fills [_pendingOffer] in instead of declining as "busy".
  /// Cleared on every end path (see [_resetState]/[_cleanup]).
  bool _awaitingOffer = false;

  /// Auto-answer requested from the notification's green Answer
  /// action (v1.6.0, item 9): the user already said "answer",
  /// so when the forwarded offer lands the call is answered at
  /// once instead of waiting for a second tap on Receive. Only
  /// valid for [_autoAnswerPeer] and only until
  /// [_autoAnswerUntil] (30 s, the server's pending-call
  /// lifetime) — a stale flag must never answer a later call.
  /// Cleared on every end path.
  String _autoAnswerPeer = '';
  DateTime? _autoAnswerUntil;

  /// ICE candidates that arrived before the remote description was
  /// set (very common: candidates trickle in while the offer/answer
  /// is still being processed). The old code called addCandidate
  /// straight away, it threw, and the candidate was silently lost
  /// — often the one candidate that would have connected the call.
  final List<Map<String, dynamic>> _pendingIce = [];
  bool _remoteDescriptionSet = false;

  Future<void> _flushPendingIce() async {
    if (_pc == null || _pendingIce.isEmpty) return;
    final queued = List<Map<String, dynamic>>.of(_pendingIce);
    _pendingIce.clear();
    for (final c in queued) {
      try {
        await _pc!.addCandidate(
          RTCIceCandidate(
            c['candidate'] as String?,
            c['sdpMid'] as String?,
            c['sdpMLineIndex'] as int?,
          ),
        );
      } catch (_) {}
    }
  }

  StreamSubscription<Map<String, dynamic>>? _signalSub;
  StreamSubscription<String>? _offlineSub;
  StreamSubscription<String>? _peerRingingSub;
  Timer? _noAnswerTimer;
  Timer? _iceDisconnectedTimer;
  Timer? _elapsedTimer;
  Timer? _autoResetTimer;

  /// Renderers initialised — a ValueNotifier (v1.1.34) so
  /// CallScreen rebuilds the moment they are ready. The old plain
  /// bool was read once at build time: a screen built before
  /// _setupPeerConnection finished kept showing the avatar and
  /// never switched to the self camera.
  final ValueNotifier<bool> renderersReadyNotifier = ValueNotifier(false);

  /// In-app ringing (v1.1.24): one AudioPlayer, looped. Incoming
  /// calls play assets/ringtone.wav (two-tone ring) from the offer
  /// until accept/decline/timeout/hangup; outgoing calls play
  /// assets/ringback.wav (soft 440 Hz beeps) while status==calling.
  /// The notification sound is NOT enough — when the app is open
  /// CallScreen shows but nothing rang. Stopped on EVERY end path
  /// via _cleanup/_resetState; _stopRing is safe to call twice.
  ///
  /// ASSET PATH (verified v1.1.26 against audioplayers 6.8.1):
  /// AssetSource takes the name WITHOUT the 'assets/' prefix —
  /// AudioCache's default prefix IS 'assets/', so 'ringtone.wav'
  /// loads 'assets/ringtone.wav'. Passing 'assets/ringtone.wav'
  /// would look for 'assets/assets/ringtone.wav' and fail. The
  /// ringtone silence was the offer never arriving (listener only
  /// started in Home), not this path — do not "fix" it again.
  final AudioPlayer _ringPlayer = AudioPlayer();

  /// True while acceptIncoming() is running (getUserMedia +
  /// answer). CallScreen shows a spinner and blocks double taps —
  /// the old code ran it synchronously with no loading state, so
  /// a slow camera start felt like a dead Receive button.
  final ValueNotifier<bool> accepting = ValueNotifier(false);

  /// True once the peer's answer arrived (caller side). A missed
  /// call is only sent when the call was never answered — no-answer
  /// timeout, decline, or hang-up while still ringing.
  bool _wasAnswered = false;

  /// True once the peer answered (caller) or I answered (callee):
  /// the call is past ringing and is connecting. CallScreen shows
  /// "Connecting…" instead of "Calling…" for this state.
  bool get wasAnswered => _wasAnswered;

  /// True when I placed this call (startCall) rather than received
  /// it (offer). Decides 'Outgoing' vs 'Incoming' in the
  /// call-history row. Reset in [_resetState]/[_cleanup].
  bool _iAmCaller = false;
  bool get iAmCaller => _iAmCaller;

  /// When the current incoming offer arrived. The premature-
  /// missed-call gate ([isRingingIncomingFrom]) needs it: a
  /// missed-call row arriving less than 25 s after the offer is
  /// premature (the real no-answer row can only exist >= 30 s
  /// after the offer, and a decline row only arrives after this
  /// phone already left `incoming`).
  DateTime? _incomingSince;

  /// Stable id for this call attempt, set in startCall / on offer.
  /// Call-history rows use `callhist-<id>` as their message id, so
  /// every end path writing the same call's row upserts the SAME
  /// row instead of stacking duplicates.
  String _callId = '';

  /// True once the call reached `connected` (media flowed).
  /// Only then does the call get a duration row; an answered call
  /// that never connected gets no row — but IS recorded in
  /// [_answeredCalls], so a stale missed row for it is suppressed.
  bool _wasConnected = false;

  /// Answered calls, by peer username — in-memory (also persisted
  /// to SharedPreferences, see [_answeredCallsKey], so a stale
  /// server-stored missed row replayed after a restart is still
  /// recognised as an answered call, not a missed one).
  final Map<String, _AnsweredCall> _answeredCalls = {};
  static const _answeredCallsKey = 'answered_calls_v1';

  /// Pre-answer self preview (v1.1.35): true once the receiver's
  /// front camera is live for an incoming video call. CallScreen
  /// listens to this to show the self camera full-screen while
  /// the call still rings. Voice calls never set it.
  final ValueNotifier<bool> preAnswerPreviewNotifier = ValueNotifier(false);
  bool get preAnswerPreviewReady => preAnswerPreviewNotifier.value;

  /// Call-history rows written locally (connected-call rows and
  /// callee-side missed rows). Home + ChatScreen listen so the
  /// inbox preview and the open chat update at once, instead of
  /// only on the next reload.
  final StreamController<ChatMessage> _callHistoryController =
      StreamController<ChatMessage>.broadcast();
  Stream<ChatMessage> get callHistoryRows => _callHistoryController.stream;

  /// 'mm:ss' for a call duration (00:15, never 0:15).
  static String formatCallDuration(Duration d) {
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  /// True when the server rang the peer via push (v1.1.30,
  /// 'signal_ringing'): the pending call is stored server-side, so
  /// on no-answer timeout / hangup-before-answer the caller sends
  /// 'cancel' and the server turns it into the missed-call row —
  /// sending a missed-call envelope as well would double it.
  /// Reset in startCall and in _resetState/_cleanup.
  bool _peerRangViaPush = false;

  /// ICE restart (v1.4.39): an ICE failure / connecting timeout
  /// after accept used to end the call at once — "Connecting…"
  /// then "Call failed" with no retry, even when a fresh ICE
  /// gather (new ufrag, new TURN allocation) would have paired.
  /// One restart per call: the caller re-offers with
  /// iceRestart, the callee renegotiates in place. The callee
  /// cannot re-offer itself (role reversal), so it asks the
  /// caller with 'ice-restart-request' instead.
  /// Reset in startCall and in _resetState/_cleanup.
  bool _iceRestartTried = false;
  bool _iceRestartRequested = false;

  /// ICE gathering counts (v1.4.39): logged once at end of
  /// gathering so a failed call can be diagnosed from the log —
  /// 0 relay candidates = the TURN server refused allocation,
  /// which is the prime suspect for "stuck on Connecting…".
  /// Reset in _setupPeerConnection and in _doIceRestart, so the
  /// counts (and _iceFailureReason) always describe the LATEST
  /// gather, not the first failed one.
  int _iceHostCount = 0;
  int _iceSrflxCount = 0;
  int _iceRelayCount = 0;

  /// True once ICE gathering finished for the CURRENT gather
  /// (v1.6.6): the null-candidate end-of-gathering event in
  /// onIceCandidate sets it. Reset with the counts in
  /// _setupPeerConnection / _doIceRestart / the ICE-restart
  /// re-offer handler, so it always describes the latest
  /// gather. It lets _iceFailureReason tell a STALLED gather
  /// (network too slow / blocked — gathering never finished)
  /// apart from a FINISHED gather with no relay (the TURN
  /// server was reached and refused the allocation, or was
  /// unreachable). libwebrtc exposes no allocation error to
  /// Flutter, so this is the finest distinction available.
  bool _iceGatheringComplete = false;

  /// When the one ICE restart was last SENT (v1.6.6, semantics
  /// tightened v2.7.4): the failure that spends it arrives TWICE
  /// — libwebrtc fires onIceConnectionState `failed` AND
  /// onConnectionState `failed` for the same ICE failure,
  /// milliseconds apart — and both handlers call
  /// _tryIceRestartOrEnd. Without this the second call sees
  /// _iceRestartTried / _iceRestartRequested already set and
  /// ends the call at once, so the restart never gets its 45 s
  /// window: exactly the "Receive → Connecting… ~15 s → Call
  /// failed — no relay server reached" in the 1.6.6 video. A
  /// retry within 2 s of the last attempt is the same failure
  /// event, not a failed restart — ignore it. The connecting
  /// timeout (45 s) and the disconnected grace timer (10 s)
  /// both fire well after this window, so a real second failure
  /// still ends the call. Reset in startCall / _resetState /
  /// _cleanup.
  ///
  /// v2.7.4: stamped ONLY when the restart signal was actually
  /// handed to a live socket (see _doIceRestart / the callee
  /// branch of _tryIceRestartOrEnd) — never at the start of an
  /// attempt. The old stamp-on-attempt let a restart spent on
  /// a dead socket / dead network block the FIRST good retry
  /// after a half-up network: the 2 s debounce in
  /// _onNetworkHandover swallowed the handover event, the
  /// flags stayed spent, and the 45 s window ended the call.
  DateTime? _iceRestartAttemptedAt;

  /// True while the ICE layer is in `disconnected` (v1.6.0): the
  /// 10 s grace timer in onIceConnectionState only spends the one
  /// restart if ICE is STILL disconnected when it fires — if the
  /// checks recovered to `checking`/`connected` meanwhile, the
  /// restart must not interrupt the recovering pair.
  bool _iceDisconnected = false;

  /// Network handover (v1.6.9): Wi-Fi → mobile data (or the reverse)
  /// mid-call used to drop the call instead of continuing it.
  /// Root cause: there was NO connectivity listener in this service
  /// at all, and the ICE restart was single-use per call — so a
  /// switch after any earlier restart, or a switch the ICE layer
  /// noticed too late, had no recovery left. And the restart
  /// machinery only ran while `calling`: a CONNECTED call whose ICE
  /// died just hung on frozen video, because _tryIceRestartOrEnd
  /// and both ICE-state handlers returned early for `connected`.
  /// [_connectivitySub] watches the network for the whole live
  /// call (started in _setupPeerConnection, so outgoing, accept
  /// and rejoin all get it; cancelled in _cleanup/_resetState —
  /// never leaked past the call). [_lastConnectivity] is the
  /// baseline the first event is compared against, so subscribing
  /// never fires a spurious restart for the network the call
  /// already runs on. [_handoverTimer] is the 45 s recovery
  /// window for a CONNECTED call (the _armConnectingTimeout
  /// window only acts while `calling`): it ends a call whose ICE
  /// never recovers after a handover restart, and is cancelled
  /// the moment ICE reports connected again.
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  List<ConnectivityResult> _lastConnectivity = const [];
  Timer? _handoverTimer;

  /// In-flight ICE-restart guard (v2.7.4): [_tryIceRestartOrEnd]
  /// is awaited now (it waits up to 15 s for the signaling
  /// socket), so the two `failed` handlers firing milliseconds
  /// apart — or a connectivity event landing mid-wait — must
  /// not start a second restart on top of the first. Set when
  /// a restart attempt starts, cleared when it finishes (sent
  /// OR deferred). The 2 s debounce below is the second layer;
  /// this is the concurrent-call layer.
  bool _iceRestartInFlight = false;

  /// When the call last lost ALL networks (v2.7.4): the
  /// handover window must not count down while there is no
  /// network to recover onto (see [_armHandoverTimeout]).
  /// Set when connectivity goes all-`none` (or the first time
  /// a check notices we are offline), cleared on any online
  /// event. Absolute cap: [_maxOfflineWait] of continuous
  /// offline still ends the call, so a dead call never hangs
  /// forever.
  DateTime? _offlineSince;
  static const _maxOfflineWait = Duration(seconds: 180);

  /// How long a restart attempt waits for the signaling socket
  /// to come back (v2.7.4): a fresh mobile-data handshake plus
  /// a sleeping Render wake-up is far longer than the old 4 s
  /// signal retry. The wait is bounded and only as long as
  /// needed — a live socket returns at once, so fast switches
  /// stay fast.
  static const _signalSocketWait = Duration(seconds: 15);

  /// MEDIA HEALTH POLL — ADAPTIVE QUALITY + WATCHDOG (v1.6.13,
  /// tasks 2 + 7). ONE 5 s timer, shared by both tasks — never
  /// two timers. Runs only while status == connected, started
  /// from the onConnectionState `connected` handler, stopped in
  /// _cleanup / _resetState on every end path.
  ///
  /// TASK 2 (adaptive quality + warning): each tick reads
  /// `_pc.getStats()` (flutter_webrtc 1.7.0:
  /// `Future<List<StatsReport>> getStats([MediaStreamTrack?])`;
  /// each report has `type` + `values` — the native side puts
  /// the standard WebRTC stat names in `values`, e.g.
  /// candidate-pair `currentRoundTripTime` (seconds),
  /// inbound-rtp `bytesReceived` / `framesReceived` /
  /// `packetsLost` / `packetsReceived`). Network health for the
  /// tick is weak when ANY of these holds — RTT > 400 ms,
  /// packet loss > 5% over the poll interval, or (video call,
  /// peer actually sending video) inbound video < 80 kbps.
  /// The pill latches on the FIRST weak tick and clears after
  /// 2 consecutive good ticks (10 s); the video sender steps
  /// DOWN only after 2 consecutive weak ticks (10 s sustained
  /// weak: 300 kbps / 15 fps) and steps back UP after 3
  /// consecutive good ticks (15 s good: 850 kbps / 30 fps, the
  /// 1.6.11 ceiling — never above it). MAINTAIN_FRAMERATE is
  /// kept on every step, audio is never touched, and voice
  /// calls get the pill but no sender change (no video sender).
  ///
  /// TASK 7 (watchdog): the same tick tracks inbound media —
  /// audio + video `bytesReceived` and video `framesReceived`.
  /// If NONE of them grows for 2 consecutive ticks (~10 s)
  /// while status is still `connected`, the media is dead even
  /// though ICE never reported a failure (that is the 5–8 min
  /// freeze: no stats were ever read, so nothing could notice).
  /// The watchdog then resets the ICE-restart flags and fires
  /// the 1.6.6/1.6.9 restart path (fresh TURN allocation via
  /// _doIceRestart) — at most ONE watchdog restart per call.
  /// If media is still dead 45 s after that restart (the
  /// _connectingTimeout recovery window), the call ENDS with
  /// 'Connection lost' — a frozen call with a running timer
  /// never hangs forever. The handover timer armed by the
  /// restart also ends with that reason while a watchdog
  /// recovery is pending (see _armHandoverTimeout).
  ///
  /// FALSE-POSITIVE GUARD: a muted peer still sends Opus
  /// silence frames (no DTX in this stack) and a camera-off
  /// peer still sends audio, so "no inbound growth at all"
  /// means the peer's media really stopped — not that they
  /// muted. The video-bitrate weak rule only applies while
  /// video frames are actually arriving, for the same reason.
  ///
  /// SOCKET KEEPALIVE (7c): NOT a second ping timer — ChatService
  /// already pings every 15 s and force-reconnects after 45 s of
  /// silence (v1.1.30, _startPing), and _sendSignalWithRetry
  /// already reconnects + retries once. The poll only nudges
  /// `reconnectIfNeeded()` when the socket is down mid-call, so
  /// a restart offer can actually be exchanged.
  ///
  /// TURN REFRESH (7, checked): there is NO allocation-refresh
  /// API in flutter_webrtc 1.7.0 / libwebrtc-as-shipped — the
  /// native stack refreshes TURN allocations itself and exposes
  /// no refresh failure to Dart, so there is nothing to fix
  /// there. The watchdog + fresh-allocation restart above is
  /// the mitigation when a refresh (or the NAT mapping under
  /// it) silently dies mid-call, which is what the 5–8 min
  /// timing points at.
  Timer? _mediaHealthTimer;
  bool _mediaHealthPollRunning = false;
  RTCRtpSender? _videoSender;
  final ValueNotifier<bool> weakConnection = ValueNotifier(false);
  static const _healthPollInterval = Duration(seconds: 5);
  static const _weakRttMs = 400.0;
  static const _weakLossFraction = 0.05;
  static const _weakVideoKbps = 80.0;
  static const _videoBitrateFull = 850000;
  static const _videoFramerateFull = 30;
  static const _videoBitrateLow = 300000;
  static const _videoFramerateLow = 15;
  static const _stepDownAfterWeakPolls = 2;
  static const _stepUpAfterGoodPolls = 3;
  static const _mediaDeadAfterStallPolls = 2;
  static const _watchdogMaxRestarts = 1;
  int _weakPolls = 0;
  int _goodPolls = 0;
  bool _videoSteppedDown = false;
  int _prevAudioBytes = -1;
  int _prevVideoBytes = -1;
  int _prevVideoFrames = -1;
  int _prevAudioLost = -1;
  int _prevAudioRecv = -1;
  int _prevVideoLost = -1;
  int _prevVideoRecv = -1;
  DateTime? _prevPollAt;
  int _stallPolls = 0;
  int _watchdogRestarts = 0;
  DateTime? _watchdogRestartAt;
  DateTime? _watchdogRecoveryDeadline;

  /// True once the user picked an audio route by hand in this
  /// call (audio sheet / speaker toggle, v1.4.11): the
  /// connect-time default below must not undo their choice.
  /// Reset in startCall and in _resetState.
  bool _routeManuallySet = false;

  /// Headset tracking (v1.4.21): the deviceId of the headset the
  /// call is currently routed to ('wired-headset' / 'bluetooth'),
  /// or null when no headset is connected. A plug/unplug mid-call
  /// is detected by comparing the fresh scan against this.
  String? _lastHeadsetDeviceId;

  /// The route the call was on before a headset took over
  /// (v1.4.21). Unplugging restores it, so a manual speaker
  /// choice made before plugging in is not lost. Null when the
  /// headset took over from the connect-time default.
  AudioOutput? _routeBeforeHeadset;

  /// Debounce for the ondevicechange burst (v1.4.21): one
  /// plug/unplug fires the event several times in a row.
  Timer? _deviceChangeTimer;
  bool _deviceChangeListening = false;

  /// Route re-assert timers (v2.6.5): after the route is applied
  /// at setup / connect, the flutter_webrtc AudioSwitch can still
  /// re-select its preferred default (speakerphone) while it
  /// finishes enumerating devices — the re-asserts re-apply the
  /// same route at ~400 ms and ~1200 ms. Cancelled in _cleanup /
  /// _resetState, so they can never fire into the next call.
  Timer? _routeReassertTimerA;
  Timer? _routeReassertTimerB;

  /// Second pass of the post-call audio reset (v2.7.3): the
  /// plugin's AudioSwitch deactivate is posted to a Handler and
  /// can land AFTER the synchronous reset in [_resetAudioAfterCall],
  /// restoring the mode it saved at activation. One delayed
  /// re-reset (~500 ms) is the last word. Cancelled in
  /// [_setupPeerConnection] — a new call starting inside the
  /// window must never have its route reset — and in
  /// [_resetAudioAfterCall] before re-scheduling, so end paths
  /// never stack timers.
  Timer? _postCallAudioResetTimer;

  /// True once the callee's phone started ringing (v1.1.34
  /// 'ringing' signal): CallScreen shows "Ringing…" instead of
  /// "Calling…" so the caller can see the call actually went
  /// through. Reset in startCall and in _resetState/_cleanup.
  final ValueNotifier<bool> peerRinging = ValueNotifier(false);

  /// Why getUserMedia failed, when it did ('' = no failure yet).
  /// Set inside _setupPeerConnection so startCall/acceptIncoming
  /// can surface a clear message instead of the generic one.
  String _mediaError = '';

  String get _myUsername => AuthService.instance.username ?? '';

  /// True once the video renderers are initialised (CallScreen
  /// must not build an RTCVideoView before this).
  bool get renderersReady => renderersReadyNotifier.value;

  /// True when a local camera track exists (video calls) — the
  /// self-preview can be shown.
  bool get hasLocalVideo =>
      _localStream != null && _localStream!.getVideoTracks().isNotEmpty;

  /// Start listening for incoming calls. Called by Home at login and
  /// by startCall; safe to call twice.
  void ensureListening() {
    // Headset plug/unplug, live (v1.4.21): flutter_webrtc fires
    // navigator.mediaDevices.ondevicechange from its native event
    // channel whenever an audio device appears or disappears.
    // Installed once — ensureListening runs at login and on every
    // startCall, so a second install would double-route.
    if (!_deviceChangeListening) {
      _deviceChangeListening = true;
      try {
        navigator.mediaDevices.ondevicechange = (_) {
          _deviceChangeTimer?.cancel();
          _deviceChangeTimer = Timer(
            const Duration(milliseconds: 300),
            () => unawaited(_onAudioDevicesChanged()),
          );
        };
      } catch (_) {}
    }
    _signalSub ??= ChatService.instance.signals.listen(_onSignal);
    // Server says the peer I signalled is offline (new frame — an
    // old server never sends it, so this is purely defensive):
    // end a still-ringing call at once instead of ringing into the
    // void for 30 s. No missed-call envelope here — the server
    // already stores one for offline callees.
    _offlineSub ??= ChatService.instance.peerOffline.listen((to) {
      if (status.value == CallStatus.calling && to == peerUsername) {
        unawaited(_endLocally('User is offline'));
      }
    });
    // Server rang the peer via push (v1.1.30): the peer was offline
    // at offer time, the pending call is stored server-side, and
    // the 30 s no-answer timer keeps running — the call still ends
    // at the timeout, but as a 'cancel' (server makes the
    // missed-call row), never as a missed-call envelope.
    _peerRingingSub ??= ChatService.instance.peerRinging.listen((to) {
      if (status.value == CallStatus.calling && to == peerUsername) {
        _peerRangViaPush = true;
        // The server rang the peer via push (v1.4.5): their phone
        // IS ringing, so show "Ringing…" like the direct signal.
        peerRinging.value = true;
      }
    });
    // v2.7.3: app-start safety net — a call killed mid-call
    // (app killed / swiped away / crash) leaves
    // MODE_IN_COMMUNICATION + SCO stuck with nothing left to
    // clean up. ensureListening runs at login, so the next app
    // open resets the audio once. Only when truly idle: never
    // while a call is live or ringing — a reset mid-ring would
    // knock the ring off the headset for a moment (the ring
    // re-forces the mode itself right after, but stay out
    // entirely then).
    if (status.value == CallStatus.idle &&
        !incoming.value &&
        _ringAsset == null) {
      unawaited(_resetAudioAfterCall());
    }
  }

  /// Loop one of the bundled ring sounds until _stopRing. A failure
  /// is logged (print — release-visible) instead of swallowed silently — the old
  /// silent catch is why a missing/failed ringtone could never be
  /// diagnosed. A silent call is still better than a crashed one.
  ///
  /// v1.4.14 — NATIVE FIRST, asset fallback. The user hears NO
  /// ringback at all in testing, although the code has called
  /// _playRing('ringback.wav') since v1.1.24 and the asset itself
  /// is fine (2 s loop, 88% peak). The remaining suspect is the
  /// audioplayers path: it plays through an AudioPlayer whose
  /// audio-focus request loses to WebRTC's MODE_IN_COMMUNICATION
  /// session (started by getUserMedia before the ring starts), so
  /// the player is ducked/paused into silence — and nothing in
  /// the code could ever see it, because audioplayers reports no
  /// error for a focus-ducked player. The fix plays the sound
  /// natively instead: MainActivity's "burak/ringtone" channel
  /// uses android.media.MediaPlayer, which is not subject to that
  /// focus dance — incoming calls play the DEVICE's own ringtone
  /// (what the user picked in the phone's settings), outgoing
  /// calls play the bundled ringback.wav, both looped, both loud
  /// on the speaker, both audible backgrounded/locked. When the
  /// native player fails (no default ringtone, old build), the
  /// audioplayers path below is the fallback — never silence by
  /// default. Both paths stop on EVERY end path via _stopRing.
  ///
  /// Both sounds play loud on the speaker (v1.4.11) — UNLESS a
  /// headset is connected (v1.4.21), when the speaker stays off
  /// and the ring is heard in the headphone instead. The old code
  /// routed the outgoing ringback through the call's audio route
  /// — earpiece for a voice call — but while the phone rings the
  /// user holds it in front of them, not at their ear, so a
  /// voice-call ringback through the earpiece was inaudible (and
  /// the old ringback.wav was quiet too: peak 28% of full scale).
  /// For video calls the audioplayers speaker flag alone never
  /// moved the route while WebRTC owns MODE_IN_COMMUNICATION
  /// after getUserMedia, so the caller heard nothing there either.
  /// The route is therefore forced through flutter_webrtc's own
  /// Helper.setSpeakerphoneOn — the same call that already works
  /// for the in-call speaker — before playing (on when no headset,
  /// off when one is connected), and the AudioContext asks for
  /// the speaker as well. The in-call route (earpiece for voice,
  /// speaker for video, headset over both) is applied when the
  /// call connects instead (_applyCallRoute).
  static const _ringtoneChannel = MethodChannel('burak/ringtone');
  bool _nativeRingPlaying = false;

  Future<bool> _playNativeRing(String asset) async {
    // Headset first (v1.4.21): the native player used to force the
    // speaker on, so a plugged-in headphone never heard the ring.
    // The native side turns the speaker OFF when headset=true.
    final headset = await _connectedHeadsetDeviceId();
    // v2.6.5: apply the route NATIVELY before the player starts.
    // The player itself sets mode + speaker, but the WebRTC
    // AudioSwitch (started by getUserMedia right after the ring
    // starts) re-picks its preferred default (speakerphone) and
    // can steal the ring back to the speaker. The native
    // AudioManager call is synchronous, and the setup route +
    // re-asserts below keep it applied.
    await _nativeApplyRoute(
      headset: headset != null,
      bluetooth: headset?.contains('bluetooth') ?? false,
      speaker: headset == null ? true : null,
    );
    try {
      final ok = await _ringtoneChannel.invokeMethod<bool>(
        asset == 'ringtone.wav' ? 'playSystemRingtone' : 'playAssetRingback',
        {'headset': headset != null},
      );
      if (ok == true) {
        _nativeRingPlaying = true;
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<void> _stopNativeRing() async {
    if (!_nativeRingPlaying) return;
    _nativeRingPlaying = false;
    try {
      await _ringtoneChannel.invokeMethod<bool>('stopRingtone');
    } catch (_) {}
  }

  Future<void> _playRing(String asset) async {
    // v2.6.4: remember what is ringing so a headset plug/unplug
    // mid-ring can restart it on the new route (see
    // [_onAudioDevicesChanged]). Cleared in [_stopRing].
    _ringAsset = asset;
    // Native first (device ringtone / native ringback) — see above.
    if (await _playNativeRing(asset)) return;
    // Fallback path (v1.4.21): the old code forced the speaker on
    // here too. With a headset connected the ring goes to the
    // headphone instead — speaker off, no speaker flag.
    final headset = await _connectedHeadsetDeviceId();
    try {
      await _ringPlayer.stop();
      await _ringPlayer.setVolume(1.0);
      await _ringPlayer.setReleaseMode(ReleaseMode.loop);
      try {
        await Helper.setSpeakerphoneOn(headset == null);
      } catch (_) {}
      // v2.6.5: native last — the plugin call posts to a Handler
      // and can land after the player already started.
      await _nativeApplyRoute(
        headset: headset != null,
        bluetooth: headset?.contains('bluetooth') ?? false,
        speaker: headset == null ? true : null,
      );
      await _ringPlayer.setAudioContext(
        AudioContext(
          android: AudioContextAndroid(
            usageType: AndroidUsageType.voiceCommunicationSignalling,
            contentType: AndroidContentType.sonification,
            isSpeakerphoneOn: headset == null,
            audioFocus: AndroidAudioFocus.gainTransient,
          ),
        ),
      );
      await _ringPlayer.play(AssetSource(asset));
    } catch (e) {
      print('Buraq: ringtone failed ($asset): $e');
    }
  }

  Future<void> _stopRing() async {
    _ringAsset = null;
    // Stop the native player too (v1.4.14) — it loops on its own
    // and would otherwise ring forever after the call ends.
    unawaited(_stopNativeRing());
    try {
      await _ringPlayer.stop();
    } catch (_) {}
  }

  /// Outgoing call. Returns false when busy, when the socket is
  /// down (the signal would be silently dropped — refuse at once
  /// instead of opening a CallScreen that can never connect), or
  /// when the media setup failed (no mic/camera permission) — the
  /// caller must not open the call screen then.
  Future<bool> startCall({
    required String peerUsername,
    required String peerDisplayName,
    required bool isVideo,
  }) async {
    if (status.value != CallStatus.idle) {
      lastError = 'Already in a call.';
      return false;
    }
    // Socket down: the old code refused at once, so a call tapped
    // right after the app woke (socket still reconnecting) always
    // failed with "No connection" — the user saw "call jay e na".
    // Try to reconnect and wait up to ~5s for the handshake first.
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
    ensureListening();
    this.peerUsername = peerUsername;
    this.peerDisplayName = peerDisplayName;
    this.isVideo = isVideo;
    endReason = '';
    lastError = '';
    _wasAnswered = false;
    _wasConnected = false;
    _iAmCaller = true;
    _callId = 'out_${peerUsername}_${DateTime.now().millisecondsSinceEpoch}';
    _incomingSince = null;
    _peerRangViaPush = false;
    _iceRestartTried = false;
    _iceRestartRequested = false;
    _iceRestartAttemptedAt = null;
    _iceRestartInFlight = false;
    _offlineSince = null;
    _routeManuallySet = false;
    _lastHeadsetDeviceId = null;
    _routeBeforeHeadset = null;
    peerRinging.value = false;
    _mediaError = '';
    status.value = CallStatus.calling;
    // v1.6.10: screen stays on for the whole call, audio + video.
    unawaited(_enableWakelock());
    unawaited(_persistCallSession());
    unawaited(_syncPipEnabled());
    try {
      await _setupPeerConnection();
      final offer = await _pc!.createOffer();
      await _pc!.setLocalDescription(offer);
      _sendSignal({
        'kind': 'offer',
        'sdp': offer.toMap(),
        'from': _myUsername,
        'isVideo': isVideo,
      });
      // Ringback while it rings — "Calling…" is now audible.
      unawaited(_playRing('ringback.wav'));
      _armConnectingTimeout();
      return true;
    } catch (_) {
      lastError = _mediaError.isNotEmpty
          ? _mediaError
          : 'Could not start the call. Check mic/camera permission.';
      await _cleanup();
      status.value = CallStatus.idle;
      return false;
    }
  }

  /// Adopt a stored pending incoming call into a real ringing
  /// call (v1.6.0, item 9 — the closed-app path). The FCM push
  /// woke the app and [PendingIncomingCall] saved who is calling;
  /// this turns that record into status `incoming` with the
  /// ringtone, the persistent full-screen notification and the
  /// no-answer timer, so CallScreen opens with its green Receive
  /// / red Decline buttons and the forwarded offer completes it
  /// when the socket connects. Returns false when there is no
  /// call to adopt (busy, or the server's 30 s window is nearly
  /// gone — then the missed-call path owns it, not a ringing
  /// screen that can never be answered).
  ///
  /// The caller consumes (deletes) the stored record first; this
  /// method only reads the values it is given.
  bool adoptPendingIncomingCall({
    required String callerUsername,
    required String callerName,
    required bool isVideo,
    required DateTime receivedAt,
  }) {
    if (status.value != CallStatus.idle) return false;
    if (callerUsername.isEmpty) return false;
    // The server expires the pending call 30 s after the offer;
    // with under ~3 s left the offer cannot arrive and be
    // answered in time — do not ring for a call that is already
    // a missed call server-side.
    final remaining =
        const Duration(seconds: 30) - DateTime.now().difference(receivedAt);
    if (remaining < const Duration(seconds: 3)) return false;
    ensureListening();
    peerUsername = callerUsername;
    peerDisplayName = callerName;
    this.isVideo = isVideo;
    _pendingOffer = null;
    _awaitingOffer = true;
    endReason = '';
    _wasAnswered = false;
    _wasConnected = false;
    _iAmCaller = false;
    _callId = 'in_${callerUsername}_${receivedAt.millisecondsSinceEpoch}';
    _incomingSince = receivedAt;
    status.value = CallStatus.incoming;
    // v1.6.10: screen stays on while it rings, so the user can
    // see and answer it instead of the screen going dark.
    unawaited(_enableWakelock());
    incoming.value = true;
    unawaited(_playRing('ringtone.wav'));
    // Tell the caller the phone is ringing (v1.1.34): their
    // screen switches from "Calling…" to "Ringing…" while the
    // offer is still on its way to this phone.
    _sendSignal({'kind': 'ringing', 'from': _myUsername});
    // The notification may not be up yet on this path (a tap on
    // the FCM system notification, not on the local one): re-show
    // it so the ringing call has its Answer / Decline actions.
    // Same id as the FCM path, so this only updates it.
    unawaited(
      NotificationService.instance.showIncomingCall(
        callerName: callerName,
        callerUsername: callerUsername,
        isVideo: isVideo,
      ),
    );
    // No-answer timer for the time LEFT in the server's window,
    // not a fresh 30 s — the caller's 30 s started at the offer.
    _noAnswerTimer?.cancel();
    _noAnswerTimer = Timer(remaining, () {
      if (status.value == CallStatus.incoming && _awaitingOffer) {
        unawaited(_endLocally('No answer'));
      }
    });
    if (isVideo) unawaited(startPreAnswerPreview());
    return true;
  }

  /// The notification's green Answer action was tapped for [peer]
  /// (v1.6.0, item 9): answer as soon as the forwarded offer
  /// lands, instead of waiting for a second tap on Receive.
  /// Harmless when no offer ever arrives — the flag expires with
  /// the server's 30 s window and is cleared on every end path.
  void requestAutoAnswer(String peer) {
    if (peer.isEmpty) return;
    _autoAnswerPeer = peer;
    _autoAnswerUntil = DateTime.now().add(const Duration(seconds: 30));
  }

  /// Accept the pending incoming offer. Returns false on failure.
  /// While it runs, [accepting] is true (CallScreen spinner). On
  /// failure the screen stays up with [lastError] — the old code
  /// dropped status to idle, the screen died, and the user felt
  /// the Receive button did nothing.
  Future<bool> acceptIncoming() async {
    if (status.value != CallStatus.incoming) {
      lastError = 'No incoming call to answer.';
      return false;
    }
    // One accept at a time (v1.6.0, item 9): the notification
    // Answer action and the offer handler's auto-answer can both
    // trigger an accept for the same call — a second concurrent
    // accept would build a second peer connection and send a
    // second answer. CallScreen also disables Receive while
    // [accepting] is true, so this guards the button too.
    if (accepting.value) return false;
    accepting.value = true;
    try {
      // v1.6.0 (item 9): the call was adopted from the stored
      // pending call and its offer is still on its way from the
      // socket — the green Receive button must not fail at once
      // with "No incoming call to answer" for a call that is
      // visibly ringing. Wait briefly (the offer normally lands
      // 1–2 s after the socket connects); the spinner shows while
      // waiting, and only a real timeout fails with a retryable
      // message instead of killing the screen.
      if (_pendingOffer == null && _awaitingOffer) {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (_pendingOffer == null &&
            _awaitingOffer &&
            status.value == CallStatus.incoming &&
            DateTime.now().isBefore(deadline)) {
          await Future.delayed(const Duration(milliseconds: 200));
        }
      }
      if (_pendingOffer == null) {
        lastError = _awaitingOffer
            ? 'Still connecting — the call offer is on its way. Tap Receive again.'
            : 'No incoming call to answer.';
        return false;
      }
      return await _acceptIncomingInner();
    } finally {
      accepting.value = false;
    }
  }

  Future<bool> _acceptIncomingInner() async {
    incoming.value = false;
    lastError = '';
    _mediaError = '';
    // Answered — the ringtone and the persistent incoming-call
    // notification both go away.
    unawaited(_stopRing());
    unawaited(NotificationService.instance.cancelCall());
    try {
      await _setupPeerConnection();
      final offer = _pendingOffer!;
      await _pc!.setRemoteDescription(
        RTCSessionDescription(offer['sdp'] as String, offer['type'] as String),
      );
      final answer = await _pc!.createAnswer();
      await _pc!.setLocalDescription(answer);
      _sendSignal({
        'kind': 'answer',
        'sdp': answer.toMap(),
        'from': _myUsername,
      });
      // I answered: past ringing now, so the screen says
      // "Connecting…" and a timeout from here is a connection
      // failure, never a missed call.
      _wasAnswered = true;
      // ANSWERED (v1.1.14): the old code never changed `status` here,
      // so it stayed `incoming` until the 30s no-answer timer fired
      // and ended the call — the accept button looked dead and the
      // screen went black. Now the call moves to `calling`
      // (connecting) at once, so CallScreen shows progress, and the
      // no-answer timer becomes a connecting timeout instead.
      _remoteDescriptionSet = true;
      await _flushPendingIce();
      status.value = CallStatus.calling;
      unawaited(_persistCallSession());
      unawaited(_syncPipEnabled());
      // The pre-answer preview hands over to the in-call PiP now:
      // the SAME localRenderer feeds it, so there is no black
      // flash and no renderer re-creation.
      preAnswerPreviewNotifier.value = false;
      _armConnectingTimeout();
      return true;
    } catch (_) {
      lastError = _mediaError.isNotEmpty
          ? _mediaError
          : 'Could not answer the call. Check mic/camera permission.';
      // Keep the offer + incoming state so the user can tap
      // Receive again (and sees lastError on the screen). The old
      // code ran _cleanup() + status idle here, which blanked the
      // CallScreen while leaving it on the stack — the button
      // felt dead. Only tear down the half-built peer connection.
      // The local media is KEPT (v1.1.35): if the pre-answer
      // preview already started the camera, it stays live so the
      // user still sees themself while retrying, and the retry
      // reuses the same stream instead of re-acquiring it.
      try {
        await _pc?.close();
      } catch (_) {}
      // v1.9.5 — dispose too (see _cleanup): a half-built PC
      // left undisposed keeps the native audio session in
      // MODE_IN_COMMUNICATION even though the call never
      // connected; the retry builds a fresh PC anyway.
      try {
        await _pc?.dispose();
      } catch (_) {}
      _pc = null;
      // The call went away while answering (declined / timed out
      // mid-camera-start): _resetState already cleared the offer,
      // so do NOT resurrect the incoming state here.
      if (_pendingOffer == null) return false;
      status.value = CallStatus.incoming;
      incoming.value = true;
      return false;
    }
  }

  /// Decline an incoming call (tells the caller).
  void declineIncoming() {
    if (status.value != CallStatus.incoming) return;
    // Snapshot BEFORE _resetState clears the call identity.
    final peer = peerUsername;
    final callId = _callId;
    final video = isVideo;
    incoming.value = false;
    // v1.6.0 (item 9): the stored pending call for this caller
    // is consumed — a later launch must not re-adopt a call
    // that was just declined.
    unawaited(PendingIncomingCall.clearIfCaller(peer));
    unawaited(_stopRing());
    unawaited(NotificationService.instance.cancelCall());
    if (peerUsername.isNotEmpty) {
      ChatService.instance.sendSignal(
        toUsername: peerUsername,
        payload: {'kind': 'decline', 'from': _myUsername},
      );
    }
    // I declined: this call IS missed. Write the row locally at
    // once (v1.1.35) — the caller's missed-call envelope arriving
    // later dedups against it in recordMissedCall instead of
    // stacking a second row, and the row exists even if that
    // envelope is lost.
    if (peer.isNotEmpty && callId.isNotEmpty) {
      unawaited(
        _writeCallHistoryRow(
          peer: peer,
          callId: callId,
          isMine: false,
          label: 'Missed ${video ? 'video' : 'voice'} call',
          unreadDelta: 1,
        ),
      );
    }
    _resetState();
  }

  /// End an outgoing or connected call (tells the peer).
  Future<void> hangup() async {
    // Snapshot BEFORE _cleanup zeroes the timers and the elapsed
    // time: the history row needs the real duration, and the
    // answered registry needs to know this call was picked up.
    final wasConnected = _wasConnected;
    final answered = _wasAnswered || wasConnected;
    final duration = elapsed.value;
    final peer = peerUsername;
    final callId = _callId;
    final iAmCaller = _iAmCaller;
    final video = isVideo;
    final wasLive =
        status.value == CallStatus.calling ||
        status.value == CallStatus.connected;
    // Hanging up while still ringing, never answered: the callee
    // gets a missed-call row (same as no-answer / decline).
    final wasRingingUnanswered =
        status.value == CallStatus.calling && !_wasAnswered;
    if (wasLive && peerUsername.isNotEmpty) {
      ChatService.instance.sendSignal(
        toUsername: peerUsername,
        payload: {'kind': 'hangup', 'from': _myUsername},
      );
    }
    // Hanging up while still ringing, never answered: the callee
    // gets a missed-call row — UNLESS the peer rang via push
    // (v1.1.30): then send 'cancel' instead and let the server
    // make the row, or it would appear twice.
    if (wasRingingUnanswered) {
      if (_peerRangViaPush) {
        _sendSignal({'kind': 'cancel', 'from': _myUsername});
      } else {
        _sendMissedCall();
      }
      // MY side of the same call (v1.1.35, both-sides history):
      // the callee gets the missed row; my own chat gets
      // 'Outgoing … • No answer'. Same callId → one row even if
      // another end path fires for this call too.
      if (peer.isNotEmpty && callId.isNotEmpty) {
        unawaited(
          _writeCallHistoryRow(
            peer: peer,
            callId: callId,
            isMine: true,
            label: 'Outgoing ${video ? 'video' : 'voice'} call • No answer',
          ),
        );
      }
    }
    // Answered call ending: record it (never 'Missed') + remember
    // it was answered, so a stale server-stored missed row for
    // this call is suppressed when it is replayed later.
    if (answered && peer.isNotEmpty) {
      unawaited(_persistAnsweredCall(peer, video, duration));
      if (wasConnected && callId.isNotEmpty) {
        unawaited(
          _writeCallHistoryRow(
            peer: peer,
            callId: callId,
            isMine: iAmCaller,
            label:
                '${iAmCaller ? 'Outgoing' : 'Incoming'} ${video ? 'video' : 'voice'} call • ${formatCallDuration(duration)}',
          ),
        );
      } else if (callId.isNotEmpty) {
        // Answered but NEVER connected (accept → "Connecting…"
        // → failed, v1.4.39): the old code wrote NO row at all
        // here, so a chat full of failed calls showed nothing —
        // the user asked why no call appears in the inbox. Every
        // call attempt leaves a row: 'Failed', never 'Missed'
        // (it was answered) and never a duration (no media
        // flowed). Same callId → one row even if another end
        // path fires for this call too.
        unawaited(
          _writeCallHistoryRow(
            peer: peer,
            callId: callId,
            isMine: iAmCaller,
            label:
                '${iAmCaller ? 'Outgoing' : 'Incoming'} ${video ? 'video' : 'voice'} call • Failed',
          ),
        );
      }
    }
    await _cleanup();
    _finishEnded('Call ended');
  }

  /// Back to idle after the ended screen has been shown.
  void reset() {
    if (status.value == CallStatus.ended) {
      _resetState();
    }
  }

  /// Every path that lands on `ended` goes through here so the
  /// auto-reset (back to idle) is never forgotten. CallScreen pops
  /// at ~900ms and calls reset() itself; this 1.5s timer is the
  /// safety net for calls that end with no screen open.
  void _finishEnded(String reason) {
    status.value = CallStatus.ended;
    endReason = reason;
    _scheduleAutoReset();
  }

  void _scheduleAutoReset() {
    _autoResetTimer?.cancel();
    _autoResetTimer = Timer(const Duration(milliseconds: 1500), () {
      if (status.value == CallStatus.ended) _resetState();
    });
  }

  void _resetState() {
    // v1.6.10: the screen wakelock dies with the call — decline /
    // timeout / auto-reset must never leave it on, or the phone
    // would stay awake forever after the call ends.
    unawaited(_disableWakelock());
    // v1.6.3, bug 1: snapshot PiP BEFORE clearing the flag — the
    // window is exited at the end of this method (see below).
    // PiP cannot be active on the decline path (pipEnabled is
    // only set for calling/connected), but the auto-reset timer
    // can land here after a PiP call, so the exit is wired here
    // too. status is idle by then, so the `pipDismissed` signal
    // that finish() triggers no-ops in onPipDismissed().
    final wasInPip = isInPip.value;
    unawaited(_clearPersistedCallSession());
    isInPip.value = false;
    try {
      _pipChannel.invokeMethod<bool>('setPipEnabled', {'enabled': false});
    } catch (_) {}
    _autoResetTimer?.cancel();
    _autoResetTimer = null;
    _iceDisconnectedTimer?.cancel();
    _iceDisconnectedTimer = null;
    _iceDisconnected = false;
    // v2.6.5: the route re-assert timers die here too (decline
    // / timeout / auto-reset) — never fire into the next call.
    _cancelRouteReasserts();
    // v2.7.3: same as _cleanup — a stale plug/unplug debounce
    // firing after the call ended must never re-apply the route.
    _deviceChangeTimer?.cancel();
    _deviceChangeTimer = null;
    // v1.6.9: the network watch and any handover window die
    // with the call — never leak past it.
    unawaited(_connectivitySub?.cancel());
    _connectivitySub = null;
    _handoverTimer?.cancel();
    _handoverTimer = null;
    // v1.6.13: the media-health poll (tasks 2 + 7) dies here too.
    _stopMediaHealthPoll();
    _pendingIce.clear();
    _remoteDescriptionSet = false;
    _wasAnswered = false;
    _wasConnected = false;
    _iAmCaller = false;
    _callId = '';
    _incomingSince = null;
    _peerRangViaPush = false;
    _iceRestartTried = false;
    _iceRestartRequested = false;
    _iceRestartAttemptedAt = null;
    _iceRestartInFlight = false;
    _offlineSince = null;
    _routeManuallySet = false;
    peerRinging.value = false;
    _mediaError = '';
    isVideoOn.value = true;
    audioOutput.value = AudioOutput.earpiece;
    bluetoothAvailable.value = false;
    wiredAvailable.value = false;
    _lastHeadsetDeviceId = null;
    _routeBeforeHeadset = null;
    // v1.6.0 (item 9): an adopted call that never got its offer,
    // and a notification Answer tap, both die with the call —
    // a stale flag must never answer a later call.
    _awaitingOffer = false;
    _autoAnswerPeer = '';
    _autoAnswerUntil = null;
    unawaited(_stopRing());
    // The pre-answer camera (if it ever started) goes off here:
    // decline / timeout / auto-reset must never leave it running.
    unawaited(_stopLocalMedia());
    // v2.7.3: decline / timeout has no peer connection to
    // dispose, but the video pre-answer preview already started
    // the AudioSwitch and the ring forced MODE_IN_COMMUNICATION
    // — the native reset is what returns the phone to normal
    // audio here. Native callLive is already false on these
    // paths (the foreground service never started), so the
    // native guard lets it through.
    unawaited(_resetAudioAfterCall());
    status.value = CallStatus.idle;
    peerUsername = '';
    peerDisplayName = '';
    endReason = '';
    _pendingOffer = null;
    incoming.value = false;
    // v1.6.3, bug 1: LAST statement — status is already idle, so
    // the `pipDismissed` from finish() cannot resurrect anything.
    // Unanswered incoming calls never started the foreground
    // service, so native callLive is already false here.
    if (wasInPip) unawaited(_exitPipIfNeeded());
  }

  /// Caller-side missed call, sent as a normal 'missed-call'
  /// envelope through ChatService.send — it flows through the
  /// EXISTING Home/ChatScreen handling (system row + chat-list
  /// entry), exactly like the server-stored one for offline
  /// callees. Only the caller sends it; the callee never inserts
  /// anything locally (that would double the row), and the
  /// server-offline case is already covered by the server.
  /// Queued in the outbox if the socket is down, so it still
  /// arrives on reconnect.
  void _sendMissedCall() {
    if (peerUsername.isEmpty) return;
    ChatService.instance.send(
      toUsername: peerUsername,
      kind: 'missed-call',
      text: isVideo ? 'Missed video call' : 'Missed voice call',
    );
  }

  // -- call history (v1.1.35): one row per call, never 'Missed'
  // for an answered call, never written on invite receipt --------

  /// True while an incoming call from [peer] is still ringing AND
  /// it arrived less than 25 s ago. A missed-call row or
  /// notification for that peer inside this window is premature:
  /// the server stores the pending call at offer time and can
  /// deliver its missed row / push at once, and replay it on
  /// connect. The legitimate no-answer row can only exist >= 30 s
  /// after the offer (both sides' timers), and a decline row only
  /// arrives after this phone already left `incoming` — so the
  /// 25 s line separates a premature row from a real one.
  bool isRingingIncomingFrom(String peer) {
    if (status.value != CallStatus.incoming) return false;
    if (peer.isEmpty || peerUsername != peer) return false;
    final since = _incomingSince;
    if (since == null) return true;
    return DateTime.now().difference(since) < const Duration(seconds: 25);
  }

  /// Was the last call with [peer] answered? In-memory registry
  /// first, then the persisted one, so a server-stored missed row
  /// replayed after a restart is still recognised. [isVideo] must
  /// match the row's label (a missed video call is not an answered
  /// voice call). Only the last 10 minutes count: a stale row
  /// older than that is a genuinely separate event.
  Future<bool> hadAnsweredCall(String peer, bool isVideo) async {
    final m = _answeredCalls[peer];
    if (m != null &&
        m.isVideo == isVideo &&
        DateTime.now().difference(m.endedAt) < const Duration(minutes: 10)) {
      return true;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_answeredCallsKey);
      if (raw == null) return false;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final e = map[peer] as Map<String, dynamic>?;
      if (e == null) return false;
      if ((e['isVideo'] as bool?) != isVideo) return false;
      final endedAt = DateTime.fromMillisecondsSinceEpoch(
        (e['endedAtMs'] as num?)?.toInt() ?? 0,
      );
      return DateTime.now().difference(endedAt) < const Duration(minutes: 10);
    } catch (_) {
      return false;
    }
  }

  /// Remember that the call with [peer] was answered (in-memory +
  /// SharedPreferences). Called on every answered end path, before
  /// [_cleanup] clears the call state.
  Future<void> _persistAnsweredCall(
    String peer,
    bool isVideo,
    Duration duration,
  ) async {
    _answeredCalls[peer] = _AnsweredCall(
      isVideo: isVideo,
      endedAt: DateTime.now(),
      duration: duration,
    );
    try {
      final prefs = await SharedPreferences.getInstance();
      Map<String, dynamic> map = {};
      try {
        map = Map<String, dynamic>.from(
          jsonDecode(prefs.getString(_answeredCallsKey) ?? '{}') as Map,
        );
      } catch (_) {}
      map[peer] = {
        'isVideo': isVideo,
        'endedAtMs': DateTime.now().millisecondsSinceEpoch,
        'durationSec': duration.inSeconds,
      };
      await prefs.setString(_answeredCallsKey, jsonEncode(map));
    } catch (_) {}
  }

  /// Write one call-history row for a call into the local chat
  /// history (ChatStore) + the inbox preview (contacts table), and
  /// broadcast it so Home / the open chat update at once. The row
  /// id is `callhist-<callId>`: every end path for the same call
  /// writes the same id, so ChatStore.upsert (REPLACE) can never
  /// stack duplicates. All identity is passed in as parameters —
  /// callers snapshot it before [_cleanup]/[_resetState] clears
  /// the fields. Returns the row, or null when there is nothing
  /// to write.
  Future<ChatMessage?> _writeCallHistoryRow({
    required String peer,
    required String callId,
    required bool isMine,
    required String label,
    int unreadDelta = 0,
  }) async {
    if (peer.isEmpty || callId.isEmpty) return null;
    final chatId = 'live-$peer';
    final row = ChatMessage(
      id: 'callhist-$callId',
      chatId: chatId,
      text: label,
      isMine: isMine,
      time: DateTime.now(),
      kind: MessageKind.system,
    );
    try {
      await ChatStore.instance.upsert(chatId, row);
    } catch (_) {}
    try {
      if (_myUsername.isNotEmpty) {
        await LocalDb.instance.updateLastMessage(
          _myUsername,
          chatId,
          text: label,
          time: row.time,
          unreadDelta: unreadDelta,
          username: peer,
        );
      }
    } catch (_) {}
    _callHistoryController.add(row);
    return row;
  }

  /// Handle one incoming 'missed-call' envelope (called by Home
  /// and ChatScreen — the ONLY place an envelope becomes a row).
  /// Returns the row to display, or null when the envelope must
  /// NOT become a row:
  /// * the call is still ringing from this peer (< 25 s) —
  ///   premature (server stored the row at offer time / replayed
  ///   it on connect); the end paths write the authoritative row;
  /// * the call was answered (in-memory or persisted registry) —
  ///   the connected-call row already covers it, so a replayed
  ///   server row must never overwrite it with 'Missed';
  /// * a row with the same envelope id, or the same label within
  ///   the last 90 s, is already stored — a re-delivered stored
  ///   envelope (the ~5 stacked duplicates: each re-delivery used
  ///   to mint a fresh timestamp id and a fresh row).
  /// Otherwise inserts the row and updates the inbox preview. The
  /// fallback id is deterministic (`missed-<peer>-<video|voice>`)
  /// — a timestamp id would mint a new row on every re-delivery.
  /// [unreadDelta] is 1 from Home (chat not open) and 0 from an
  /// open ChatScreen.
  Future<ChatMessage?> recordMissedCall({
    required String peer,
    required String label,
    required String envelopeId,
    required DateTime time,
    required bool isVideo,
    int unreadDelta = 0,
  }) async {
    if (peer.isEmpty) return null;
    if (isRingingIncomingFrom(peer)) return null;
    if (await hadAnsweredCall(peer, isVideo)) return null;
    final chatId = 'live-$peer';
    List<ChatMessage> existing = [];
    try {
      existing = await ChatStore.instance.load(chatId);
    } catch (_) {}
    if (envelopeId.isNotEmpty && existing.any((m) => m.id == envelopeId)) {
      return null;
    }
    final now = DateTime.now();
    if (existing.any(
      (m) =>
          m.kind == MessageKind.system &&
          m.text == label &&
          now.difference(m.time) < const Duration(seconds: 90),
    )) {
      return null;
    }
    final row = ChatMessage(
      id: envelopeId.isNotEmpty
          ? envelopeId
          : 'missed-$peer-${isVideo ? 'video' : 'voice'}',
      chatId: chatId,
      text: label,
      isMine: false,
      time: time,
      kind: MessageKind.system,
    );
    try {
      await ChatStore.instance.upsert(chatId, row);
    } catch (_) {}
    try {
      if (_myUsername.isNotEmpty) {
        await LocalDb.instance.updateLastMessage(
          _myUsername,
          chatId,
          text: label,
          time: time,
          unreadDelta: unreadDelta,
          username: peer,
        );
      }
    } catch (_) {}
    _callHistoryController.add(row);
    return row;
  }

  void toggleMute() {
    final muted = !isMuted.value;
    for (final track
        in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !muted;
    }
    isMuted.value = muted;
  }

  /// Camera on/off (v1.1.36, video calls only). Disables the video
  /// track instead of stopping it, so toggling back on is instant.
  /// No-op on a voice call (no video track exists).
  void toggleVideo() {
    final tracks = _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    if (tracks.isEmpty) return;
    final on = !isVideoOn.value;
    for (final track in tracks) {
      track.enabled = on;
    }
    isVideoOn.value = on;
  }

  /// Scan the audio outputs and remember whether Bluetooth is
  /// around (v1.1.36). Best-effort: on Android enumerateDevices
  /// often only lists the default, so an empty list never means
  /// "no Bluetooth" — it just means "not seen". Returns the raw
  /// list for the sheet to show.
  Future<List<MediaDeviceInfo>> refreshAudioOutputs() async {
    try {
      final outputs = await Helper.audiooutputs;
      final btFound = outputs.any(
        (d) =>
            d.label.toLowerCase().contains('bluetooth') ||
            d.label.toLowerCase().contains('bt ') ||
            d.deviceId.toLowerCase().contains('bluetooth'),
      );
      final wiredFound = outputs.any(
        (d) => d.deviceId.toLowerCase().contains('wired'),
      );
      // v2.6.1: only UPDATE the flag to true — never reset to false
      // when enumeration returns an empty / incomplete list. Android
      // frequently omits the connected-but-inactive BT device from
      // the output list; resetting the flag here caused the sheet to
      // display "No Bluetooth device found" for a device that was
      // clearly connected. The flag resets to false only on call end.
      if (btFound) bluetoothAvailable.value = true;
      if (wiredFound) wiredAvailable.value = true;
      return outputs;
    } catch (_) {
      return <MediaDeviceInfo>[];
    }
  }

  /// OS-level headset check (v2.6.4, "burak/audio"): asks
  /// MainActivity's AudioManager.getDevices, which lists every
  /// CONNECTED output device whether or not it is the active
  /// route. Returns (wired, bluetooth), or null when the native
  /// channel is unavailable (old build) so the caller can fall
  /// back to the webrtc scan. Never throws.
  ///
  /// v2.6.8 — the bluetooth half of this answer is empty on
  /// API 31+ until the BLUETOOTH_CONNECT runtime permission is
  /// granted (see [_requestBluetoothConnect]): getDevices hides
  /// BT devices without it. So a call that starts without the
  /// grant can never see a Bluetooth headset here, however the
  /// native channel is asked.
  Future<(bool, bool)?> _nativeHeadset() async {
    try {
      final result = await _audioChannel
          .invokeMethod<Map<dynamic, dynamic>>('isHeadsetConnected');
      if (result == null) return null;
      return (result['wired'] == true, result['bluetooth'] == true);
    } catch (_) {
      return null;
    }
  }

  /// Ask the OS for BLUETOOTH_CONNECT (v2.6.8, "burak/audio").
  /// API 31+ only — native no-ops below 31, when already
  /// granted, or when already asked this run, so this is safe
  /// to call on every call setup. Without the grant the BT
  /// headset is invisible to getDevices and its broadcast never
  /// arrives, so the headset-wins routing could never fire for
  /// Bluetooth. Never throws; the answer is fire-and-forget.
  Future<void> _requestBluetoothConnect() async {
    try {
      await _audioChannel.invokeMethod<bool>('requestBluetoothConnect');
    } catch (_) {}
  }

  /// Which headset is connected right now (v1.4.21), or null.
  /// Returns the plugin deviceId: 'wired-headset' or 'bluetooth'.
  /// Wired wins when both are connected — it is the physically
  /// attached device. Also refreshes bluetoothAvailable /
  /// wiredAvailable so the audio sheet stays truthful.
  ///
  /// v2.6.4 — NATIVE FIRST, NOTHING STICKY. The old code read
  /// only Helper.audiooutputs and then trusted the sticky
  /// availability flags (`wiredKnown = wired ||
  /// wiredAvailable.value`, flags only ever set true, reset on
  /// call end). That broke BOTH directions, and it is the root
  /// cause of this report:
  /// * Missed plug: audiooutputs often lists only the ACTIVE
  ///   output, and it is empty before the first getUserMedia —
  ///   i.e. exactly while the phone rings. A headset plugged
  ///   in while the speaker was forced on (video calls,
  ///   ringback) never appeared in the list, so the call kept
  ///   blasting on the loudspeaker.
  /// * Missed unplug: once a headset had EVER been seen, the
  ///   sticky flag kept saying "connected" forever, so
  ///   [_onAudioDevicesChanged] never fired the restore and
  ///   the call stayed routed to a headset that was gone.
  /// The native getDevices answer is authoritative and fresh
  /// on every call, so the flags are now DISPLAY ONLY: they
  /// are set from the fresh native answer (cleared when the
  /// native says the headset is gone) and are never used as
  /// presence evidence. Only the old-build fallback (no native
  /// channel) still trusts a fresh scan, then the flags.
  Future<String?> _connectedHeadsetDeviceId() async {
    final native = await _nativeHeadset();
    if (native != null) {
      final (wired, bluetooth) = native;
      wiredAvailable.value = wired;
      bluetoothAvailable.value = bluetooth;
      if (wired) return 'wired-headset';
      if (bluetooth) return 'bluetooth';
      return null;
    }
    try {
      final outputs = await Helper.audiooutputs;
      var wired = false;
      var bt = false;
      for (final d in outputs) {
        final id = d.deviceId.toLowerCase();
        final label = d.label.toLowerCase();
        if (id.contains('wired')) wired = true;
        if (id.contains('bluetooth') || label.contains('bluetooth') ||
            label.contains('bt ')) {
          bt = true;
        }
      }
      // Update availability flags from this fresh scan.
      if (wired) wiredAvailable.value = true;
      if (bt) bluetoothAvailable.value = true;
      if (wired) return 'wired-headset';
      if (bt) return 'bluetooth';
      return null;
    } catch (_) {
      // Scan failed — trust whatever the flags already hold.
      if (wiredAvailable.value) return 'wired-headset';
      if (bluetoothAvailable.value) return 'bluetooth';
      return null;
    }
  }

  /// Route the call to a connected headset (v1.4.21). Tries the
  /// plugin's device selection first; the fallback is speaker off
  /// for wired (Android routes to the plugged headset on its own)
  /// and prefer-Bluetooth for BT (the established v1.1.36 path).
  /// Never turns the speaker on — that is exactly what used to
  /// steal the call from the headphone.
  ///
  /// v2.6.5 — NATIVE LAST + VERIFY + ONE RETRY. The plugin
  /// select alone is not proof: selectAudioOutput posts to a
  /// Handler and silently no-ops when the AudioSwitch has not
  /// enumerated the headset yet, so the call stayed on the
  /// speaker with no error anywhere. The native apply below is
  /// synchronous (mode + speakerphone flag + SCO for BT), and
  /// the readback says what the hardware actually did. If the
  /// speaker is still on (or the route still reads "speaker")
  /// the whole thing is retried once after 500 ms — by then
  /// the AudioSwitch has usually finished enumerating.
  Future<void> _routeToHeadset(String deviceId) async {
    final isBt = deviceId.contains('bluetooth');
    var routed = false;
    try {
      await Helper.selectAudioOutput(deviceId);
      routed = true;
    } catch (_) {}
    if (!routed) {
      try {
        if (isBt) {
          await Helper.setSpeakerphoneOnButPreferBluetooth();
        } else {
          await Helper.setSpeakerphoneOn(false);
        }
      } catch (_) {}
    }
    await _nativeApplyRoute(headset: true, bluetooth: isBt);
    isSpeakerOn.value = false;
    audioOutput.value = isBt ? AudioOutput.bluetooth : AudioOutput.wired;
    _lastHeadsetDeviceId = deviceId;
    // Verify with a FRESH readback (v2.6.5): the apply's own
    // return value only proves the flags were set, not that the
    // route settled there.
    final verify = await _nativeAudioState();
    final route = verify?['route'] as String?;
    if (verify?['speakerphoneOn'] == true || route == 'speaker') {
      // Lost the first race — one retry after the AudioSwitch
      // has had time to enumerate. Guarded: a call that ended
      // in the meantime must never be re-routed.
      await Future.delayed(const Duration(milliseconds: 500));
      final live =
          status.value == CallStatus.calling ||
          status.value == CallStatus.incoming ||
          status.value == CallStatus.connected;
      if (!live) return;
      try {
        await Helper.selectAudioOutput(deviceId);
      } catch (_) {}
      await _nativeApplyRoute(headset: true, bluetooth: isBt);
      final retryState = await _nativeAudioState();
      print(
        'Buraq: route headset retry device=$deviceId '
        'speakerphoneOn=${retryState?['speakerphoneOn']} '
        'route=${retryState?['route']}',
      );
    }
  }

  /// Native route apply (v2.6.5, channel "burak/audio"): the
  /// AUTHORITY for the call route. AudioManager is driven
  /// directly and synchronously on the main thread — mode,
  /// speakerphone flag, BT SCO — and the returned map is the
  /// hardware readback {'wired', 'bluetooth', 'speakerphoneOn',
  /// 'mode', 'route'}. [speaker] is the explicit choice when
  /// one was made (true = speaker, false = earpiece); null
  /// means the call-type default (video -> speaker, audio ->
  /// earpiece). A headset always wins over [speaker]. Returns
  /// null when the native channel is unavailable (old build) —
  /// the caller then relies on the plugin calls alone. Never
  /// throws. Prints the readback (release-visible) so one
  /// logcat line proves what the OS reported.
  Future<Map<String, dynamic>?> _nativeApplyRoute({
    required bool headset,
    required bool bluetooth,
    bool? speaker,
  }) async {
    try {
      final result = await _audioChannel
          .invokeMethod<Map<dynamic, dynamic>>('applyCallRoute', {
            'headset': headset,
            'bluetooth': bluetooth,
            'isVideo': isVideo,
            'speaker': speaker,
          });
      if (result == null) return null;
      final state = Map<String, dynamic>.from(result);
      print(
        'Buraq: route native headset=$headset bt=$bluetooth '
        'speakerphoneOn=${state['speakerphoneOn']} '
        'mode=${state['mode']} route=${state['route']}',
      );
      return state;
    } catch (_) {
      return null;
    }
  }

  /// Native audio-state readback (v2.6.5): the same map as
  /// [_nativeApplyRoute] returns, without changing anything.
  /// Used to verify a route after the plugin layer ran. Never
  /// throws; null when the native channel is unavailable.
  Future<Map<String, dynamic>?> _nativeAudioState() async {
    try {
      final result = await _audioChannel.invokeMethod<Map<dynamic, dynamic>>(
        'getAudioState',
      );
      if (result == null) return null;
      return Map<String, dynamic>.from(result);
    } catch (_) {
      return null;
    }
  }

  /// Apply the call route (v2.6.5) — the ONE place the
  /// setup-time and connect-time defaults are decided.
  /// [speaker] is the manual choice when the user picked one
  /// (true = speaker, false = earpiece); null = call-type
  /// default (audio -> earpiece, video -> speaker). A connected
  /// headset beats everything. Order matters: the plugin call
  /// runs FIRST (it posts to a Handler and can be silently
  /// lost or later re-selected), the synchronous native call
  /// runs LAST so it is the final word.
  Future<void> _applyRoute({bool? speaker}) async {
    // v2.7.3: a route apply that started while the call was live
    // must never land after the call ended — the awaits below
    // (device enumeration) are long enough for a hangup to slip
    // in between, and a late native apply would re-force
    // MODE_IN_COMMUNICATION + SCO after the post-call reset.
    // Checked twice: once now, once after the await.
    final liveNow =
        status.value == CallStatus.calling ||
        status.value == CallStatus.incoming ||
        status.value == CallStatus.connected;
    if (!liveNow) return;
    final headsetId = await _connectedHeadsetDeviceId();
    final liveAfterAwait =
        status.value == CallStatus.calling ||
        status.value == CallStatus.incoming ||
        status.value == CallStatus.connected;
    if (!liveAfterAwait) return;
    if (headsetId != null) {
      await _routeToHeadset(headsetId);
      return;
    }
    _lastHeadsetDeviceId = null;
    final wantSpeaker = speaker ?? isVideo;
    try {
      await Helper.setSpeakerphoneOn(wantSpeaker);
    } catch (_) {}
    await _nativeApplyRoute(headset: false, bluetooth: false, speaker: speaker);
    isSpeakerOn.value = wantSpeaker;
    audioOutput.value = wantSpeaker
        ? AudioOutput.speaker
        : AudioOutput.earpiece;
  }

  /// Arm the route re-asserts (v2.6.5): re-apply the same route
  /// at ~400 ms and ~1200 ms after setup / connect. The
  /// AudioSwitch enumerates devices asynchronously after the
  /// first getUserMedia, and a late re-selection re-picks its
  /// preferred default (speakerphone) — the re-assert is what
  /// holds the earpiece/headset route through that window.
  void _armRouteReasserts() {
    _cancelRouteReasserts();
    _routeReassertTimerA = Timer(
      const Duration(milliseconds: 400),
      () => unawaited(_reassertRoute('400ms')),
    );
    _routeReassertTimerB = Timer(
      const Duration(milliseconds: 1200),
      () => unawaited(_reassertRoute('1200ms')),
    );
  }

  /// Cancel both re-assert timers. Called in _cleanup /
  /// _resetState and before re-arming.
  void _cancelRouteReasserts() {
    _routeReassertTimerA?.cancel();
    _routeReassertTimerA = null;
    _routeReassertTimerB?.cancel();
    _routeReassertTimerB = null;
  }

  /// Post-call audio reset (v2.7.3) — the ONE place that undoes
  /// everything a call forced on the audio system, and the fix
  /// for the Bluetooth regression (calls work, then BT media is
  /// dead until the app is killed):
  ///
  /// * The v1.9.5 restore (peer-connection dispose) is not
  ///   enough since v2.6.5: the native `applyCallRoute` sets
  ///   MODE_IN_COMMUNICATION and, on API 31+, the SCO
  ///   communication device DIRECTLY, and nothing ever undid
  ///   the native side — `stopBluetoothSco()` only ran inside
  ///   `applyCallRoute` branches and `clearCommunicationDevice()`
  ///   nowhere. A stuck SCO device suspends A2DP, so BT media
  ///   goes silent while BT calls still work.
  /// * The plugin's deactivate restores the mode it saved at
  ///   activation — for incoming calls the ring had already
  ///   forced MODE_IN_COMMUNICATION, so the "restore" can
  ///   restore call mode — and it is posted to a Handler, so it
  ///   can land after the dispose returns.
  ///
  /// So the reset is done HERE, natively, after the dispose:
  /// MODE_NORMAL + stop SCO + clear the communication device +
  /// speakerphone off (+ best-effort focus abandon — the real
  /// focus is the plugin's, released by its deactivate).
  /// Guarded natively by `callLive` (MainActivity): it never
  /// runs while a call is live. Called from [_cleanup] (every
  /// answered-call end path) and [_resetState] (decline /
  /// timeout — no peer connection exists there, but the video
  /// pre-answer preview already started the AudioSwitch and
  /// the ring forced the mode, so those paths need it too).
  /// Idempotent and safe to call twice.
  Future<void> _resetAudioAfterCall() async {
    _cancelPostCallAudioReset();
    try {
      await _audioChannel.invokeMethod<bool>('resetAudioAfterCall');
    } catch (_) {
      // Old build without the native method (or the channel is
      // down): the plugin dispose above is still the fallback.
    }
    _schedulePostCallAudioReset();
  }

  /// Delayed second pass of the reset (see
  /// [_resetAudioAfterCall]): the plugin's async deactivate can
  /// land after the synchronous reset and re-force call mode,
  /// so NORMAL is re-asserted once more ~500 ms later. Fires
  /// ONLY when no call is live or ringing by then — a new call
  /// that started in the meantime is never touched.
  void _schedulePostCallAudioReset() {
    _postCallAudioResetTimer?.cancel();
    _postCallAudioResetTimer = Timer(
      const Duration(milliseconds: 500),
      () async {
        _postCallAudioResetTimer = null;
        final idle =
            status.value != CallStatus.calling &&
            status.value != CallStatus.incoming &&
            status.value != CallStatus.connected;
        if (!idle || incoming.value || _ringAsset != null) return;
        try {
          await _audioChannel.invokeMethod<bool>('resetAudioAfterCall');
        } catch (_) {}
      },
    );
  }

  void _cancelPostCallAudioReset() {
    _postCallAudioResetTimer?.cancel();
    _postCallAudioResetTimer = null;
  }

  /// One re-assert firing (v2.6.5). A route the user picked by
  /// hand is NEVER overridden — only the automatic default is
  /// re-applied, and it re-reads the headset state fresh, so a
  /// headset plugged in after connect still wins. No live call
  /// (declined / ended in the meantime) means no-op.
  Future<void> _reassertRoute(String when) async {
    if (status.value != CallStatus.calling &&
        status.value != CallStatus.incoming &&
        status.value != CallStatus.connected) {
      return;
    }
    if (_routeManuallySet) {
      print('Buraq: route re-assert $when skipped (manual route)');
      return;
    }
    print('Buraq: route re-assert $when');
    await _applyRoute();
  }

  /// Headset plug/unplug DURING a call (v1.4.21), from the
  /// ondevicechange hook installed in ensureListening.
  /// - Plug in (or switch kind): the headphone wins at once, even
  ///   over a route the user picked by hand earlier — the user's
  ///   rule is that a connected headphone is the route. The
  ///   replaced route is remembered for the unplug below.
  /// - Unplug: fall back to the remembered pre-headset route, or
  ///   the call-type default when there is none to remember.
  /// - No live call: only the availability flags are refreshed.
  Future<void> _onAudioDevicesChanged() async {
    final live =
        status.value == CallStatus.calling ||
        status.value == CallStatus.incoming ||
        status.value == CallStatus.connected;
    final headset = await _connectedHeadsetDeviceId();
    if (!live) {
      if (headset == null) _lastHeadsetDeviceId = null;
      return;
    }
    if (headset != null && headset != _lastHeadsetDeviceId) {
      _routeBeforeHeadset ??= audioOutput.value;
      _routeManuallySet = false;
      await _routeToHeadset(headset);
      // Falls through to the ring restart below (v2.6.4) —
      // the old `return` here left a ringing phone on the
      // speaker after the headphone was plugged in.
    }
    if (headset == null && _lastHeadsetDeviceId != null) {
      _lastHeadsetDeviceId = null;
      final restore = _routeBeforeHeadset;
      _routeBeforeHeadset = null;
      if (restore != null &&
          restore != AudioOutput.bluetooth &&
          restore != AudioOutput.wired) {
        // The pre-headset route is still a real choice (earpiece
        // or speaker): restore it as the user's route.
        await setAudioOutput(restore);
      } else {
        _routeManuallySet = false;
        await _applyCallRoute();
      }
    }
    // v2.6.4: a plug/unplug WHILE the phone still rings must
    // move the RING itself, not just the call route. The native
    // player was started with the old headset flag (and the
    // Dart fallback player with the old speakerphone flag), so
    // without this the ring kept blasting on the speaker after
    // the headphone was plugged in — and kept playing in a
    // headphone that was already unplugged. Restarting re-reads
    // the headset state (native first) and re-routes.
    if (_nativeRingPlaying && _ringAsset != null) {
      unawaited(_playRing(_ringAsset!));
    }
  }

  /// Pick the audio route (v1.1.36). Android has no direct
  /// "route to Bluetooth" call in flutter_webrtc, so Bluetooth is:
  /// 1. selectAudioOutput() on a Bluetooth deviceId when the
  /// enumerate scan actually found one, then
  /// 2. setSpeakerphoneOnButPreferBluetooth() as the fallback —
  /// the native audio manager then prefers a connected Bluetooth
  /// headset and falls back to speaker otherwise.
  /// [isSpeakerOn] stays in sync so old callers still work.
  Future<void> setAudioOutput(AudioOutput output) async {
    // Hand-picked route (v1.4.11): the connect-time default in
    // _applyCallRoute must not undo it.
    _routeManuallySet = true;
    try {
      switch (output) {
        case AudioOutput.earpiece:
          await Helper.setSpeakerphoneOn(false);
          isSpeakerOn.value = false;
        case AudioOutput.speaker:
          await Helper.setSpeakerphoneOn(true);
          isSpeakerOn.value = true;
        case AudioOutput.bluetooth:
          // v2.6.5: same path as the automatic headset route —
          // plugin select first, native AudioManager last, with
          // a readback + one retry (see [_routeToHeadset]). The
          // old inline copy only did the plugin select, which
          // silently no-ops before enumeration.
          await _routeToHeadset('bluetooth');
        case AudioOutput.wired:
          // v2.6.5: same path as the automatic headset route
          // (see above) — the old inline copy only did the
          // plugin select, which silently no-ops before
          // enumeration.
          await _routeToHeadset('wired-headset');
      }
      // v2.6.5: native enforcement LAST for the manual picks
      // too (earpiece / speaker): the plugin call posts to a
      // Handler and a late AudioSwitch re-selection can undo
      // it. Bluetooth / wired already went through
      // [_routeToHeadset] above, which applies the native
      // route itself.
      if (output == AudioOutput.earpiece) {
        await _nativeApplyRoute(
          headset: false,
          bluetooth: false,
          speaker: false,
        );
      } else if (output == AudioOutput.speaker) {
        await _nativeApplyRoute(
          headset: false,
          bluetooth: false,
          speaker: true,
        );
      }
    } catch (_) {}
    audioOutput.value = output;
  }

  /// Apply the in-call default route when the call connects
  /// (v1.4.11, headset rule v1.4.21): a connected wired or
  /// Bluetooth headset wins over BOTH defaults — the old code
  /// claimed the headset "wins on its own (platform default)",
  /// which was wrong: setSpeakerphoneOn(true) for video calls
  /// explicitly overrides a plugged headset, so the call came
  /// out of the speaker. Only called when the user did not pick
  /// a route by hand while it rang: the ringback forced the
  /// speaker on, so without this a voice call would stay on
  /// speaker after answer.
  ///
  /// v2.6.5: delegates to [_applyRoute] (native AudioManager
  /// last, plugin first) and arms the re-asserts — a late
  /// AudioSwitch re-selection after connect used to steal the
  /// route back to the speaker with nothing re-applying it.
  Future<void> _applyCallRoute() async {
    await _applyRoute();
    _armRouteReasserts();
  }

  /// Speaker toggle kept for old callers: on = speaker, off =
  /// earpiece. The sheet (setAudioOutput) is the full control.
  Future<void> toggleSpeaker() async {
    await setAudioOutput(
      isSpeakerOn.value ? AudioOutput.earpiece : AudioOutput.speaker,
    );
  }

  Future<void> switchCamera() async {
    final tracks = _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    if (tracks.isNotEmpty) {
      try {
        await Helper.switchCamera(tracks.first);
      } catch (_) {}
    }
  }

  /// Start the receiver's front camera for an incoming VIDEO call
  /// (v1.1.35, bug 3): the self preview shows full-screen while
  /// the call still rings. Voice calls never call this. Best-
  /// effort: a camera failure leaves the avatar UI and Receive
  /// still works (accept re-tries media setup and reports errors).
  Future<void> startPreAnswerPreview() async {
    if (!isVideo || status.value != CallStatus.incoming) return;
    try {
      await _ensureLocalMedia();
      if (status.value == CallStatus.incoming && _localStream != null) {
        preAnswerPreviewNotifier.value = true;
      }
    } catch (_) {
      // Avatar stays; Receive retries.
    }
  }

  /// Renderers + getUserMedia, shared by the pre-answer preview
  /// and the normal call setup. Reuses the existing stream when
  /// the preview already started it — the camera is acquired once
  /// per call, and the SAME localRenderer feeds both the
  /// full-screen pre-answer view and the small PiP after answer
  /// (no black flash, no renderer re-creation). If the call died
  /// while the camera was starting (decline / timeout mid-
  /// getUserMedia), the fresh stream is stopped at once instead
  /// of leaking a live camera into the idle state.
  Future<void> _ensureLocalMedia() async {
    if (!renderersReadyNotifier.value) {
      await localRenderer.initialize();
      await remoteRenderer.initialize();
      renderersReadyNotifier.value = true;
    }
    if (_localStream != null) {
      localRenderer.srcObject = _localStream;
      return;
    }
    // getUserMedia is the step that fails when the camera/mic
    // permission is denied (video calls especially — no camera, no
    // call). Record WHY it failed so startCall/acceptIncoming can
    // say it plainly instead of the generic "check mic/camera".
    // No permission_handler dependency: the message tells the user
    // exactly where to fix it (Buraq's app settings).
    try {
      _localStream = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        // VIDEO CAP (v1.1.18, raised v1.6.11): uncapped video is why
        // calls stuttered and lagged on mobile data — the camera sent
        // full resolution at full frame rate. 640x480 @ 30 fps + a
        // ~850 kbps sender cap (below) keeps bandwidth ~3x under
        // uncapped, while 30 fps (was 24) matches what
        // WhatsApp/Messenger send — 24 fps itself made motion look
        // choppy. The `ideal` maps are parsed by the plugin's native
        // getUserMedia (GetUserMediaImpl.java). Audio is untouched.
        'video': isVideo
            ? {
                'facingMode': 'user',
                'width': {'ideal': 640},
                'height': {'ideal': 480},
                'frameRate': {'ideal': 30},
              }
            : false,
      });
    } catch (_) {
      _mediaError = isVideo
          ? 'Camera unavailable — allow camera permission in Tabut\'s app settings'
          : 'Microphone unavailable — allow microphone permission in Tabut\'s app settings';
      rethrow;
    }
    if (status.value != CallStatus.incoming &&
        status.value != CallStatus.calling) {
      // The call ended while the camera was starting: stop the
      // fresh stream instead of leaving it live with no call.
      await _stopLocalMedia();
      return;
    }
    localRenderer.srcObject = _localStream;
    // DIAG (v1.1.34): proves the camera track exists at all — a
    // black self-view with hasLocalVideo=false means getUserMedia
    // gave audio only; true + black means the track has no frames.
    print('Buraq: local video track: $hasLocalVideo');
  }

  /// Stop the local camera/mic stream and clear the self view.
  /// Idempotent (safe when nothing was ever started). Also clears
  /// the pre-answer preview flag.
  Future<void> _stopLocalMedia() async {
    for (final track in _localStream?.getTracks() ?? <MediaStreamTrack>[]) {
      try {
        await track.stop();
      } catch (_) {}
    }
    try {
      await _localStream?.dispose();
    } catch (_) {}
    _localStream = null;
    localRenderer.srcObject = null;
    preAnswerPreviewNotifier.value = false;
  }

  Future<void> _setupPeerConnection() async {
    // v2.7.3: a new call starting inside the 500 ms post-call
    // reset window must never have its route reset — every call
    // start (outgoing, accept, rejoin) comes through here, so
    // this is the one place the delayed second pass dies.
    _cancelPostCallAudioReset();
    // v2.6.8: ask for BLUETOOTH_CONNECT before the mic/camera
    // prompts (API 31+ only; native no-ops below 31, when
    // already granted, or when already asked this run). Every
    // call path — outgoing, accept, rejoin — comes through
    // here, so this is the one place the grant can be earned
    // before the route is chosen below. Fire-and-forget: the
    // dialog answers nothing to Dart; a grant takes effect for
    // the next getDevices poll and for the headset receiver.
    unawaited(_requestBluetoothConnect());
    await _ensureLocalMedia();
    if (_localStream == null) {
      // The call ended while the camera was starting (decline /
      // timeout mid-getUserMedia): there is no stream to add
      // tracks from. The caller (startCall / accept) reports this
      // as a media failure.
      throw StateError('Local media unavailable');
    }
    // v1.4.12 (mobile-data calls): explicit unified-plan + allow-all
    // transport. The defaults already do this on most builds, but
    // leaving it implicit meant a plugin default change could silently
    // drop TURN relay candidates — the exact "calls never connect on
    // mobile data" failure. ICE servers themselves (STUN + OpenRelay
    // TURN incl. TCP 80/443) were already present and are unchanged.
    _pc = await createPeerConnection({
      'iceServers': TurnCredentials.iceServers(),
      'iceTransportPolicy': 'all',
      'sdpSemantics': 'unified-plan',
    });
    // v1.4.12 (call survives leaving the app): the WebRTC audio must
    // keep running in the background, so start the phone-call
    // foreground service now — Android kills background audio without
    // one. Stopped in _cleanup (hangup / remote hangup / error).
    unawaited(_startCallForegroundService());
    _iceHostCount = 0;
    _iceSrflxCount = 0;
    _iceRelayCount = 0;
    _iceGatheringComplete = false;
    _pc!.onIceCandidate = (candidate) {
      if (candidate.candidate == null) {
        // End of gathering — the counts diagnose a failed call
        // from the log (see _iceFailureReason).
        _iceGatheringComplete = true;
        print(
          'Buraq: ICE gathered host=$_iceHostCount '
          'srflx=$_iceSrflxCount relay=$_iceRelayCount',
        );
        return;
      }
      final c = candidate.candidate!;
      if (c.contains('typ relay')) {
        _iceRelayCount++;
      } else if (c.contains('typ srflx')) {
        _iceSrflxCount++;
      } else {
        _iceHostCount++;
      }
      _sendSignal({
        'kind': 'ice',
        'candidate': candidate.toMap(),
        'from': _myUsername,
      });
    };
    _pc!.onTrack = (event) {
      if (event.streams.isNotEmpty) {
        _remoteStream = event.streams[0];
        remoteRenderer.srcObject = _remoteStream;
      }
    };
    _pc!.onConnectionState = (state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _noAnswerTimer?.cancel();
        _iceDisconnectedTimer?.cancel();
        _iceDisconnectedTimer = null;
        _iceDisconnected = false;
        // v1.6.9: ICE is live again — a handover recovery window
        // (if one was armed) is over; the call stays up.
        _handoverTimer?.cancel();
        _handoverTimer = null;
        // Connected — the ringback stops now.
        unawaited(_stopRing());
        if (status.value == CallStatus.calling ||
            status.value == CallStatus.incoming) {
          // Media flowed: the call was answered AND connected,
          // so its history row carries the real duration.
          _wasConnected = true;
          status.value = CallStatus.connected;
          unawaited(_persistCallSession());
          unawaited(_syncPipEnabled());
          _startElapsedTimer();
          // v1.6.13: adaptive quality + media watchdog (one 5 s
          // poll, tasks 2 + 7) — starts only once connected.
          _startMediaHealthPoll();
          // Default route (v1.4.11): voice -> earpiece, video ->
          // speaker — unless the user picked one by hand already.
          if (!_routeManuallySet) {
            unawaited(_applyCallRoute());
          }
        }
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        // ICE gave up (STUN/TURN unreachable — the prime suspect
        // for "answer does not connect" on real phones). One ICE
        // restart first (v1.4.39): a fresh gather + fresh TURN
        // allocation can pair where the first attempt could not.
        // Only after that retry fails does the call end, with the
        // reason saying so plainly on the ended screen instead of
        // going black.
        unawaited(_tryIceRestartOrEnd());
      }
    };
    // ICE connection-state logging (v1.1.30) + action (v1.6.0):
    // `failed` used to be only logged here — the restart only
    // fired from the PeerConnectionState handler or the
    // connecting timeout, so a stuck ICE layer could sit at
    // `failed`/`disconnected` while the call stayed on
    // "Connecting…" until the timeout. Act on it directly: ICE
    // `failed` spends the one restart at once; `disconnected`
    // while still connecting (never connected) gets a 10 s grace
    // to recover on its own, then spends the restart — but only
    // if ICE is STILL disconnected when the timer fires
    // (_iceDisconnected), so a recovering pair is never
    // interrupted. v1.6.9: both paths also run for CONNECTED
    // calls now — before, a call that lost its network after
    // connecting had no recovery here either, and just hung.
    _pc!.onIceConnectionState = (state) {
      print('Buraq: ICE connection state: $state');
      if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        _iceDisconnected = false;
        _iceDisconnectedTimer?.cancel();
        _iceDisconnectedTimer = null;
        if (status.value == CallStatus.calling ||
            status.value == CallStatus.connected) {
          unawaited(_tryIceRestartOrEnd());
        }
        return;
      }
      if (state == RTCIceConnectionState.RTCIceConnectionStateDisconnected) {
        if (status.value != CallStatus.calling &&
            status.value != CallStatus.connected) {
          return;
        }
        _iceDisconnected = true;
        _iceDisconnectedTimer?.cancel();
        _iceDisconnectedTimer = Timer(const Duration(seconds: 10), () {
          if ((status.value == CallStatus.calling ||
                  status.value == CallStatus.connected) &&
              _iceDisconnected) {
            unawaited(_tryIceRestartOrEnd());
          }
        });
        return;
      }
      // Any other state (new / checking / connected / completed
      // / closed): not disconnected any more.
      _iceDisconnected = false;
      _iceDisconnectedTimer?.cancel();
      _iceDisconnectedTimer = null;
      // v1.6.9: ICE is live again — cancel a handover window too.
      _handoverTimer?.cancel();
      _handoverTimer = null;
    };
    // The local stream already exists here: _ensureLocalMedia
    // acquired it above (or the pre-answer preview did), so the
    // tracks below are added once — never re-acquired.
    for (final track in _localStream!.getTracks()) {
      final sender = await _pc!.addTrack(track, _localStream!);
      if (track.kind == 'video') {
        // v1.6.13: keep the video sender for the adaptive-quality
        // step-down / step-up (see _applyVideoSenderCap).
        _videoSender = sender;
        // Bitrate cap on the video sender: max ~850 kbps, 30 fps
        // (v1.6.11, was ~600 kbps / 24 fps — 640x480 @ 30 fps needs
        // ~750-1000 kbps to hold its frame rate, so 850 sits in the
        // middle and stays under 1 Mbps). Prefer keeping the frame
        // rate over the resolution when the network squeezes (smooth
        // motion beats sharp stills). Best-effort — a failure here
        // must never break the call.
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
    // CODEC PREFERENCE (v1.6.11): prefer H264 first — hardware
    // encode on most Android phones (incl. the realme 7 Pro's
    // Snapdragon 720G), so the CPU stays free and frames stop
    // dropping; VP8/VP9 stay listed after it as fallback. The
    // plugin has no getCapabilities, so the three codecs are listed
    // manually — libwebrtc silently drops any it does not support.
    // Must run before createOffer/createAnswer, so it lives here in
    // _setupPeerConnection (all offers/answers are created after
    // this). Best-effort — a failure here must never break the call.
    try {
      final transceivers = await _pc!.getTransceivers();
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
    isMuted.value = false;
    isVideoOn.value = true;
    // Default route at setup (v2.6.5): ALWAYS apply a route —
    // the old code never called setSpeakerphoneOn(false) for an
    // audio call with no headset, so the plugin's own default
    // stood: AudioSwitchManager's preferredDeviceList is
    // Bluetooth, WiredHeadset, SPEAKERPHONE, Earpiece, so an
    // audio call came out of the loudspeaker from the first
    // ring. [_applyRoute] does the plugin call first and the
    // synchronous native AudioManager call last, then the
    // re-asserts guard the window while the AudioSwitch
    // finishes enumerating devices.
    await _applyRoute();
    _armRouteReasserts();
    // v1.6.9: watch the network for the whole live call (outgoing,
    // accept and rejoin all come through here) — a Wi-Fi ↔ mobile
    // data switch mid-call triggers a fresh ICE restart below.
    unawaited(_startConnectivityWatch());
  }

  Future<void> _onSignal(Map<String, dynamic> frame) async {
    final payload = frame['payload'] as Map<String, dynamic>;
    final kind = payload['kind'] as String? ?? '';
    // DIAG (v1.1.32): release-visible — proves the offer/answer/ICE
    // frame reached this phone at all (SDP never logged).
    print('Buraq: signal frame kind=$kind');
    // WHO is calling? The server's signal frame carries
    // `from` = the sender's user id (a UUID) — answering to that
    // UUID never reaches anyone, because the server resolves `to`
    // by username. The sender's username is inside the payload
    // ('from': my username, sent by startCall) and, on the new
    // server, in the frame's `from_username` field. Prefer the
    // username; fall back to the raw frame value only as a last
    // resort (an old server).
    final from = (payload['from'] as String?)?.isNotEmpty == true
        ? payload['from'] as String
        : (frame['from_username'] as String?)?.isNotEmpty == true
        ? frame['from_username'] as String
        : frame['from'] as String? ?? '';
    switch (kind) {
      case 'offer':
        // ICE-RESTART re-offer (v1.4.39): the caller re-offers
        // mid-call after an ICE failure. This is NOT a new call —
        // renegotiate in place (set the new remote description,
        // answer it, flush ICE) instead of declining as "busy".
        if (payload['iceRestart'] == true &&
            (status.value == CallStatus.calling ||
                status.value == CallStatus.connected) &&
            from == peerUsername &&
            _pc != null) {
          final reSdp = payload['sdp'] as Map<String, dynamic>?;
          if (reSdp != null) {
            try {
              // v1.6.6: the caller decided this retry goes
              // relay-only (it had relay candidates but pairing
              // failed) — apply the same policy here, or my side
              // would keep checking direct pairs while the caller
              // only offers relay. Fresh gather: the counts must
              // describe THIS gather (see the field comment).
              if (payload['relayOnly'] == true) {
                try {
                  await _pc!.setConfiguration({
                    'iceServers': TurnCredentials.iceServers(),
                    'iceTransportPolicy': 'relay',
                    'sdpSemantics': 'unified-plan',
                  });
                } catch (_) {}
              }
              _iceHostCount = 0;
              _iceSrflxCount = 0;
              _iceRelayCount = 0;
              _iceGatheringComplete = false;
              await _pc!.setRemoteDescription(
                RTCSessionDescription(
                  reSdp['sdp'] as String,
                  reSdp['type'] as String,
                ),
              );
              _remoteDescriptionSet = true;
              await _flushPendingIce();
              final reAnswer = await _pc!.createAnswer();
              await _pc!.setLocalDescription(reAnswer);
              _sendSignal({
                'kind': 'answer',
                'sdp': reAnswer.toMap(),
                'from': _myUsername,
              });
              // v1.6.9: a re-offer answered while CONNECTED gets
              // the 45 s handover window, not the calling-only
              // connecting timeout (a no-op once connected).
              if (status.value == CallStatus.connected) {
                _armHandoverTimeout();
              } else {
                _armConnectingTimeout();
              }
            } catch (_) {}
          }
          return;
        }
        // A previous call that ended with no screen open leaves
        // status at `ended` for ~1.5s (auto-reset timer). An offer
        // in that window used to be auto-declined — the caller
        // heard "declined" for a call that never rang. Treat
        // `ended` as idle: the old call is over.
        if (status.value == CallStatus.ended) {
          _autoResetTimer?.cancel();
          _autoResetTimer = null;
          _resetState();
        }
        // v1.6.0 (item 9): Decline was already tapped on the
        // notification before this offer arrived (killed app, or
        // socket not up yet). Do NOT ring: send the decline now
        // so the caller hears "declined" instead of ringing for
        // 30 s, and write the missed row only when the tap path
        // did not already write one.
        final queuedDecline = await PendingIncomingCall.loadQueuedDeclineFor(
          from,
        );
        if (queuedDecline != null) {
          await PendingIncomingCall.clearQueuedDecline();
          await PendingIncomingCall.clearIfCaller(from);
          ChatService.instance.sendSignal(
            toUsername: from,
            payload: {'kind': 'decline', 'from': _myUsername},
          );
          if (!queuedDecline.rowWritten) {
            unawaited(
              _writeCallHistoryRow(
                peer: from,
                callId: 'in_${from}_${DateTime.now().millisecondsSinceEpoch}',
                isMine: false,
                label:
                    'Missed ${(payload['isVideo'] as bool? ?? true) ? 'video' : 'voice'} call',
                unreadDelta: 1,
              ),
            );
          }
          // The call may already be ringing on screen (adopted
          // from the stored pending call): stop it. An idle
          // phone has nothing to stop.
          if (status.value == CallStatus.incoming) _resetState();
          return;
        }
        // Busy in another call — politely decline.
        // v1.6.0 (item 9): EXCEPT the offer an adopted pending
        // call was waiting for — same caller, still incoming,
        // still no offer SDP. That is not "busy", it is the
        // offer this ringing call exists for: fall through and
        // fill it in below. Without this exception the forwarded
        // offer of every woken-up call was auto-declined here.
        final wasAwaitingOffer =
            status.value == CallStatus.incoming &&
            _awaitingOffer &&
            _pendingOffer == null &&
            peerUsername == from;
        final adoptedSince = wasAwaitingOffer ? _incomingSince : null;
        if (status.value != CallStatus.idle && !wasAwaitingOffer) {
          ChatService.instance.sendSignal(
            toUsername: from,
            payload: {'kind': 'decline', 'from': _myUsername},
          );
          return;
        }
        ensureListening();
        peerUsername = from;
        peerDisplayName = from;
        isVideo = payload['isVideo'] as bool? ?? true;
        _pendingOffer = payload['sdp'] as Map<String, dynamic>?;
        endReason = '';
        _wasAnswered = false;
        _wasConnected = false;
        _iAmCaller = false;
        _callId = 'in_${from}_${DateTime.now().millisecondsSinceEpoch}';
        _incomingSince = DateTime.now();
        status.value = CallStatus.incoming;
        // v1.6.10: screen stays on while it rings.
        unawaited(_enableWakelock());
        incoming.value = true;
        // In-app ringtone, looped until accept/decline/timeout/
        // hangup (stopped in _cleanup/_resetState on every path).
        // The notification sound alone never rings while the app
        // is open — this is what the user actually hears.
        unawaited(_playRing('ringtone.wav'));
        // Tell the caller my phone is ringing (v1.1.34): their
        // screen switches from "Calling…" to "Ringing…", so they
        // can see the call went through. The server forwards
        // unknown signal kinds like 'ice'/'answer', so no server
        // change is needed; an old caller just ignores it.
        ChatService.instance.sendSignal(
          toUsername: from,
          payload: {'kind': 'ringing', 'from': _myUsername},
        );
        // Backgrounded? The full-screen + ongoing notification is
        // what reaches the user — Home only pushes CallScreen when
        // the app is in the foreground. It stays until accept /
        // decline / the 30 s no-answer timeout. Sound follows the
        // phone's Silent / DND settings (see NotificationService).
        unawaited(
          NotificationService.instance.showIncomingCall(
            callerName: from,
            callerUsername: from,
            isVideo: isVideo,
          ),
        );
        // No-answer timeout also applies to incoming calls: if
        // nobody answers in 30 s the caller hears "No answer" and
        // this side's notification must go away too.
        _noAnswerTimer?.cancel();
        _noAnswerTimer = Timer(_noAnswerTimeout, () {
          if (status.value == CallStatus.incoming) {
            _endLocally('No answer');
          }
        });
        // PRE-ANSWER SELF PREVIEW (v1.1.35): video only — the
        // receiver's front camera turns on now and shows them
        // full-screen until they tap Receive. Voice calls never
        // touch the camera. A camera failure here is swallowed:
        // the avatar stays and Receive retries media setup.
        if (isVideo) unawaited(startPreAnswerPreview());
        // v1.6.0 (item 9): the real offer landed. The stored
        // pending call served its purpose — clear it so a later
        // launch never re-adopts this call.
        unawaited(PendingIncomingCall.clearIfCaller(from));
        if (wasAwaitingOffer) {
          _awaitingOffer = false;
          // The no-answer timer runs from the ADOPT time, not
          // from the offer's arrival: the server's 30 s started
          // at the offer, and a fresh 30 s here would ring past
          // the caller's timeout. With under ~3 s left the call
          // is already a missed call server-side — end it now
          // instead of ringing for a dead call.
          final since = adoptedSince;
          if (since != null) {
            _incomingSince = since;
            final remaining =
                const Duration(seconds: 30) - DateTime.now().difference(since);
            _noAnswerTimer?.cancel();
            if (remaining > const Duration(seconds: 3)) {
              _noAnswerTimer = Timer(remaining, () {
                if (status.value == CallStatus.incoming) {
                  unawaited(_endLocally('No answer'));
                }
              });
            } else {
              unawaited(_endLocally('No answer'));
              return;
            }
          }
          // The notification's green Answer action was tapped
          // while this offer was on its way: answer now, no
          // second tap on Receive needed.
          if (_autoAnswerPeer == from &&
              _autoAnswerUntil != null &&
              DateTime.now().isBefore(_autoAnswerUntil!)) {
            _autoAnswerPeer = '';
            _autoAnswerUntil = null;
            unawaited(acceptIncoming());
          }
        }
      case 'answer':
        if (status.value != CallStatus.calling) return;
        final sdp = payload['sdp'] as Map<String, dynamic>?;
        if (sdp == null || _pc == null) return;
        // The peer picked up — from here a timeout/failure is a
        // connection problem, never a missed call.
        _wasAnswered = true;
        try {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
          _remoteDescriptionSet = true;
          await _flushPendingIce();
        } catch (_) {}
        // The 30 s no-answer timer from startCall must not fire
        // mid-call (v1.1.35): if the peer took > 28 s to answer,
        // the old timer killed the call ~2 s after Receive. Re-arm
        // it as a connecting timeout from the answer, exactly like
        // the callee side does in _acceptIncomingInner.
        _armConnectingTimeout();
      case 'ringing':
        // The callee's phone started ringing (v1.1.34). Only the
        // caller cares: their screen switches from "Calling…" to
        // "Ringing…", so they can see the call went through.
        if (status.value == CallStatus.calling) {
          peerRinging.value = true;
          print('Buraq: peer is ringing');
        }
        break;
      case 'ice':
        final candidate = payload['candidate'] as Map<String, dynamic>?;
        if (candidate == null) return;
        // No peer connection yet (v1.1.35): the caller gathers
        // candidates the moment it creates the offer — before I
        // tap Receive and my peer connection exists. The old code
        // returned here and those early candidates were LOST, so
        // the call could sit at ICE 'checking' with no usable
        // pair. Queue them like the not-yet-remote-description
        // case; _acceptIncomingInner flushes them after the
        // answer, and _flushPendingIce no-ops while _pc is null.
        // Remote description not set yet: queue it instead of
        // dropping it (addCandidate throws before setRemoteDescription).
        if (_pc == null || !_remoteDescriptionSet) {
          _pendingIce.add(candidate);
          return;
        }
        try {
          await _pc!.addCandidate(
            RTCIceCandidate(
              candidate['candidate'] as String?,
              candidate['sdpMid'] as String?,
              candidate['sdpMLineIndex'] as int?,
            ),
          );
        } catch (_) {}
      case 'ice-restart-request':
        // The callee's connection failed and it asks ME (the
        // caller) to re-offer with fresh ICE (v1.4.39). The
        // answerer cannot re-offer itself — role reversal would
        // break the negotiation — so the request comes here.
        // Only the peer in THIS call may ask (v1.6.0).
        //
        // v1.6.9: this also runs for CONNECTED calls now (the
        // other side switching networks mid-call is exactly
        // when this arrives), and the local restart flags are
        // reset first — a restart spent earlier in the call
        // must not turn their request into an instant hangup.
        // The 2 s double-fire debounce in _tryIceRestartOrEnd
        // still throttles a peer that asks twice at once.
        if (from == peerUsername &&
            (status.value == CallStatus.calling ||
                status.value == CallStatus.connected) &&
            _iAmCaller) {
          _iceRestartTried = false;
          _iceRestartRequested = false;
          _iceRestartAttemptedAt = null;
          _iceDisconnectedTimer?.cancel();
          _iceDisconnectedTimer = null;
          _iceDisconnected = false;
          unawaited(
            _tryIceRestartOrEnd(
              peerHadRelay: payload['hadRelay'] as bool? ?? false,
            ),
          );
        }
        break;
      case 'rejoin':
        // The other side's app died mid-call (Recents swipe / OS
        // kill) and relaunched into the SAME call (v1.4.13). Only
        // honour it when I am still in that exact call — same peer,
        // same call id — otherwise it is a stranger's frame. A
        // rejoin to an idle phone is ignored (never rings again).
        if (from != peerUsername) return;
        final rejoinCallId = payload['call_id'] as String? ?? '';
        if (rejoinCallId != _callId || _callId.isEmpty) return;
        final rejoinSdp = payload['sdp'] as Map<String, dynamic>?;
        if (rejoinSdp == null) return;
        if (status.value == CallStatus.incoming) {
          // I had not answered yet when they were swiped away:
          // their rejoin is a fresh offer for the same call —
          // answer it through the normal accept path.
          _pendingOffer = rejoinSdp;
          unawaited(acceptIncoming());
          return;
        }
        if (status.value != CallStatus.calling &&
            status.value != CallStatus.connected) {
          return;
        }
        if (_pc == null) return;
        try {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(
              rejoinSdp['sdp'] as String,
              rejoinSdp['type'] as String,
            ),
          );
          _remoteDescriptionSet = true;
          await _flushPendingIce();
          final rejoinAnswer = await _pc!.createAnswer();
          await _pc!.setLocalDescription(rejoinAnswer);
          _sendSignal({
            'kind': 'answer',
            'sdp': rejoinAnswer.toMap(),
            'from': _myUsername,
          });
          _wasAnswered = true;
        } catch (_) {}
      case 'hangup':
      case 'decline':
        if (from != peerUsername) return;
        if (status.value == CallStatus.idle ||
            status.value == CallStatus.ended) {
          return;
        }
        // Snapshot BEFORE _cleanup zeroes the timers and the
        // elapsed time (same reason as hangup()).
        final remoteWasConnected = _wasConnected;
        final remoteAnswered = _wasAnswered || remoteWasConnected;
        final remoteDuration = elapsed.value;
        final remotePeer = peerUsername;
        final remoteCallId = _callId;
        final remoteIAmCaller = _iAmCaller;
        final remoteVideo = isVideo;
        final remoteWasIncomingUnanswered =
            status.value == CallStatus.incoming && !_wasAnswered;
        // Declined while still ringing, never answered: the callee
        // gets a missed-call row. (A hangup after connecting, or
        // after an answer, is not a missed call.)
        if (kind == 'decline' &&
            status.value == CallStatus.calling &&
            !_wasAnswered) {
          _sendMissedCall();
          // My side (v1.1.35, both-sides history): the callee's
          // row is the missed one above; mine is 'Outgoing …
          // • Declined'. Same callId → one row.
          if (remotePeer.isNotEmpty && remoteCallId.isNotEmpty) {
            unawaited(
              _writeCallHistoryRow(
                peer: remotePeer,
                callId: remoteCallId,
                isMine: true,
                label:
                    'Outgoing ${remoteVideo ? 'video' : 'voice'} call • Declined',
              ),
            );
          }
        }
        // The peer ended it: an answered call gets its duration
        // row (never 'Missed'); a hang-up while I was still
        // ringing gets my own local missed row — the caller's
        // missed-call envelope arriving later dedups against it
        // in recordMissedCall instead of stacking a second row.
        if (remoteAnswered && remotePeer.isNotEmpty) {
          unawaited(
            _persistAnsweredCall(remotePeer, remoteVideo, remoteDuration),
          );
          if (remoteWasConnected && remoteCallId.isNotEmpty) {
            unawaited(
              _writeCallHistoryRow(
                peer: remotePeer,
                callId: remoteCallId,
                isMine: remoteIAmCaller,
                label:
                    '${remoteIAmCaller ? 'Outgoing' : 'Incoming'} ${remoteVideo ? 'video' : 'voice'} call • ${formatCallDuration(remoteDuration)}',
              ),
            );
          } else if (remoteCallId.isNotEmpty) {
            // The peer ended an answered-but-never-connected call
            // (v1.4.39): same 'Failed' row as hangup() /
            // _endLocally() — the old code wrote nothing here.
            unawaited(
              _writeCallHistoryRow(
                peer: remotePeer,
                callId: remoteCallId,
                isMine: remoteIAmCaller,
                label:
                    '${remoteIAmCaller ? 'Outgoing' : 'Incoming'} ${remoteVideo ? 'video' : 'voice'} call • Failed',
              ),
            );
          }
        } else if (remoteWasIncomingUnanswered &&
            remotePeer.isNotEmpty &&
            remoteCallId.isNotEmpty) {
          unawaited(
            _writeCallHistoryRow(
              peer: remotePeer,
              callId: remoteCallId,
              isMine: false,
              label: 'Missed ${remoteVideo ? 'video' : 'voice'} call',
              unreadDelta: 1,
            ),
          );
        }
        await _cleanup();
        _finishEnded(kind == 'decline' ? 'Declined' : 'Call ended');
    }
  }

  void _sendSignal(Map<String, dynamic> payload) {
    if (peerUsername.isEmpty) return;
    ChatService.instance.sendSignal(toUsername: peerUsername, payload: payload);
  }

  /// Connecting timeout (v1.4.39, single place — startCall, accept
  /// and the 'answer' case all used to carry their own copy of
  /// this timer). Never answered: the no-answer path (missed-call
  /// envelope / 'cancel' when the peer rang via push) after 30 s.
  /// Answered but still connecting after 45 s (v1.6.0, was the
  /// same 30 s): ICE never paired — try one ICE restart first,
  /// fail only if that also does not connect.
  void _armConnectingTimeout() {
    _noAnswerTimer?.cancel();
    final timeout = _wasAnswered ? _connectingTimeout : _noAnswerTimeout;
    _noAnswerTimer = Timer(timeout, () {
      if (status.value != CallStatus.calling) return;
      if (!_wasAnswered) {
        // Never answered: the callee gets a missed-call row (the
        // server only creates one when the callee is offline, so
        // this is the online no-answer case) — UNLESS the peer
        // rang via push (v1.1.30): then the pending call is stored
        // server-side, so send 'cancel' and let the server make
        // the missed-call row. Sending a missed-call envelope as
        // well would double it.
        if (_peerRangViaPush) {
          _sendSignal({'kind': 'cancel', 'from': _myUsername});
        } else {
          _sendMissedCall();
        }
        _endLocally('No answer');
        return;
      }
      unawaited(_tryIceRestartOrEnd());
    });
  }

  /// Why a failed call failed, for the ended screen (v1.4.39).
  /// 0 relay candidates means the TURN server never handed out an
  /// allocation — say so plainly instead of a generic "check
  /// connection".
  String _iceFailureReason() {
    if (_iceRelayCount == 0 && !_iceGatheringComplete) {
      // Gathering never finished: the relay never answered at
      // all — a stalled / blocked link, not a refused
      // allocation. On a 0–6 KB/s mobile-data link this is the
      // allocation round-trips never completing in time.
      return 'Call failed — connection timed out (the relay never answered — try again on a stronger signal)';
    }
    if (_iceRelayCount == 0) {
      return 'Call failed — no connection (no relay server reached)';
    }
    return 'Call failed — check connection';
  }

  /// Start watching the network for the live call (v1.6.9).
  /// The current network is snapshotted FIRST, so the first
  /// event the stream emits for the network the call already
  /// runs on is recognised as "no change" and never fires a
  /// spurious restart at call start. If the call ends while the
  /// snapshot is in flight, no listener is left behind.
  Future<void> _startConnectivityWatch() async {
    await _connectivitySub?.cancel();
    _connectivitySub = null;
    try {
      _lastConnectivity = await Connectivity().checkConnectivity();
    } catch (_) {
      _lastConnectivity = const [];
    }
    if (status.value != CallStatus.calling &&
        status.value != CallStatus.connected &&
        status.value != CallStatus.incoming) {
      return;
    }
    _connectivitySub = Connectivity().onConnectivityChanged.listen(
      _onConnectivityChanged,
    );
  }

  static bool _sameConnectivity(
    List<ConnectivityResult> a,
    List<ConnectivityResult> b,
  ) => a.length == b.length && a.every(b.contains);

  /// A connectivity event while a call is live (v1.6.9).
  void _onConnectivityChanged(List<ConnectivityResult> results) {
    if (status.value != CallStatus.calling &&
        status.value != CallStatus.connected) {
      return;
    }
    if (_pc == null) return;
    if (_sameConnectivity(results, _lastConnectivity)) return;
    _lastConnectivity = results;
    final online = results.any((r) => r != ConnectivityResult.none);
    if (!online) {
      // Network gone entirely (airplane mode / all radios off):
      // no new TURN allocation is possible yet, so there is
      // nothing to restart onto. ICE will go disconnected; when
      // a usable network returns this fires again and the
      // handover below runs then.
      //
      // v2.7.4: start the offline clock — the handover window
      // must not count down while there is no network to
      // recover onto (see _armHandoverTimeout). The clock also
      // bounds the wait: 180 s of continuous offline still
      // ends the call.
      _offlineSince ??= DateTime.now();
      print('Buraq: connectivity lost — waiting for a network');
      return;
    }
    // v2.7.4: a network is back — the offline clock stops.
    _offlineSince = null;
    print('Buraq: network handover to $results — fresh ICE restart');
    _onNetworkHandover();
  }

  /// The network changed under a live call (v1.6.9): the local IP
  /// changed, so the old TURN allocation and the old candidate
  /// pairs are dead — only a fresh gather on the new network can
  /// re-pair. The one restart spent (or requested) on the OLD
  /// network must not block recovery on the new one, so the flags
  /// are reset for a FRESH restart — and the stale disconnected
  /// grace timer is cancelled so it cannot end the call inside
  /// the fresh 45 s window. The 1.6.6 2 s debounce is kept: a
  /// handover arriving within 2 s of the last attempt is the
  /// same failure the in-flight restart already covers (the OS
  /// often fires twice for one switch), so it is ignored instead
  /// of spending a second restart mid-flight.
  void _onNetworkHandover() {
    if (status.value != CallStatus.calling &&
        status.value != CallStatus.connected) {
      return;
    }
    if (_pc == null) return;
    final lastAttempt = _iceRestartAttemptedAt;
    if (lastAttempt != null &&
        DateTime.now().difference(lastAttempt) < const Duration(seconds: 2)) {
      return;
    }
    _iceRestartTried = false;
    _iceRestartRequested = false;
    _iceRestartAttemptedAt = null;
    _iceDisconnectedTimer?.cancel();
    _iceDisconnectedTimer = null;
    _iceDisconnected = false;
    unawaited(_tryIceRestartOrEnd());
  }

  /// Recovery window for a CONNECTED call whose ICE died (v1.6.9):
  /// 45 s — the same window the pre-answer restart gets from
  /// _armConnectingTimeout, which only acts while `calling`.
  /// Cancelled the moment ICE reports connected again (see the
  /// onConnectionState / onIceConnectionState handlers) and on
  /// every end path (_cleanup / _resetState). If the window
  /// expires with the call still connected-but-dead, the call
  /// ends with the plain ICE reason instead of hanging on frozen
  /// video forever.
  ///
  /// v1.6.13: while a watchdog recovery is pending
  /// ([_watchdogRecoveryDeadline] set), the reason is known —
  /// media died while ICE stayed "connected" — so the ended
  /// screen says 'Connection lost' instead of the generic ICE
  /// reason. The deadline is cleared the moment inbound media
  /// flows again (see _pollMediaHealth).
  /// v2.7.4: the window does NOT count down while there is no
  /// usable network. A power-cut switch (notice it, enable
  /// data, wait for 4G) easily outlasts 45 s — the old code
  /// armed the window ~10 s after Wi-Fi died, i.e. with NO
  /// network at all, and ended the call at ~55 s even though
  /// the user was still switching. While offline the timer
  /// re-arms itself and keeps waiting. Absolute cap: 180 s of
  /// continuous offline still ends the call, so a genuinely
  /// dead call never hangs forever. The cap clock starts the
  /// first time offline is observed (connectivity event or this
  /// check itself).
  void _armHandoverTimeout() {
    _handoverTimer?.cancel();
    _handoverTimer = Timer(_connectingTimeout, () async {
      if (status.value != CallStatus.connected) return;
      if (!await _hasUsableNetwork()) {
        _offlineSince ??= DateTime.now();
        if (DateTime.now().difference(_offlineSince!) >= _maxOfflineWait) {
          print(
            'Buraq: handover window expired after '
            '${_maxOfflineWait.inSeconds}s offline — ending',
          );
          _endLocally('Connection lost');
          return;
        }
        print('Buraq: handover window paused — still offline, waiting');
        _armHandoverTimeout();
        return;
      }
      _endLocally(
        _watchdogRecoveryDeadline != null
            ? 'Connection lost'
            : _iceFailureReason(),
      );
    });
  }

  // -- media health poll: adaptive quality + watchdog (v1.6.13) --

  void _startMediaHealthPoll() {
    _stopMediaHealthPoll();
    _mediaHealthTimer = Timer.periodic(_healthPollInterval, (_) {
      unawaited(_onMediaHealthTick());
    });
  }

  void _stopMediaHealthPoll() {
    _mediaHealthTimer?.cancel();
    _mediaHealthTimer = null;
    _mediaHealthPollRunning = false;
    weakConnection.value = false;
    _weakPolls = 0;
    _goodPolls = 0;
    _videoSteppedDown = false;
    _prevAudioBytes = -1;
    _prevVideoBytes = -1;
    _prevVideoFrames = -1;
    _prevAudioLost = -1;
    _prevAudioRecv = -1;
    _prevVideoLost = -1;
    _prevVideoRecv = -1;
    _prevPollAt = null;
    _stallPolls = 0;
    _watchdogRestarts = 0;
    _watchdogRestartAt = null;
    _watchdogRecoveryDeadline = null;
    _videoSender = null;
  }

  Future<void> _onMediaHealthTick() async {
    if (status.value != CallStatus.connected || _pc == null) return;
    if (_mediaHealthPollRunning) return;
    _mediaHealthPollRunning = true;
    try {
      await _pollMediaHealth();
    } catch (_) {
      // One failed poll must never break the call — the next
      // tick (5 s later) retries.
    } finally {
      _mediaHealthPollRunning = false;
    }
  }

  static int? _statInt(dynamic v) =>
      v is num ? v.toInt() : (v is String ? int.tryParse(v) : null);

  static double? _statDouble(dynamic v) =>
      v is num ? v.toDouble() : (v is String ? double.tryParse(v) : null);

  static bool _statTrue(dynamic v) => v == true || v == 'true' || v == 1;

  /// One health tick: read getStats, judge network health
  /// (task 2) and inbound-media liveness (task 7). All parsing
  /// is defensive — a missing report type or a non-numeric value
  /// just skips that check for this tick, it never throws.
  Future<void> _pollMediaHealth() async {
    final pc = _pc;
    if (pc == null || status.value != CallStatus.connected) return;
    // (7c) socket keepalive nudge: the 15 s ping / 45 s-silence
    // reconnect already lives in ChatService — if the socket
    // dropped mid-call, ask for a reconnect so a restart offer
    // can actually be exchanged. Best-effort, never blocking.
    if (!ChatService.instance.isConnected) {
      ChatService.instance.reconnectIfNeeded();
    }
    final List<StatsReport> reports;
    try {
      reports = await pc.getStats();
    } catch (_) {
      return;
    }
    if (status.value != CallStatus.connected || _pc != pc) return;
    final now = DateTime.now();

    double? rttSeconds;
    int? audioBytes;
    int? videoBytes;
    int? videoFrames;
    var lostDelta = 0;
    var recvDelta = 0;
    var haveLossDelta = false;
    for (final report in reports) {
      final values = report.values;
      switch (report.type) {
        case 'candidate-pair':
          if (_statTrue(values['nominated'])) {
            rttSeconds ??= _statDouble(values['currentRoundTripTime']);
          }
        case 'remote-inbound-rtp':
          // Fallback RTT when no nominated pair reports one.
          rttSeconds ??= _statDouble(values['roundTripTime']);
        case 'inbound-rtp':
          final kind = values['kind'] as String?;
          final bytes = _statInt(values['bytesReceived']);
          final lost = _statInt(values['packetsLost']);
          final recv = _statInt(values['packetsReceived']);
          if (kind == 'audio') {
            audioBytes = bytes;
            if (lost != null &&
                recv != null &&
                _prevAudioLost >= 0 &&
                _prevAudioRecv >= 0) {
              lostDelta += (lost - _prevAudioLost).clamp(0, 1 << 30);
              recvDelta += (recv - _prevAudioRecv).clamp(0, 1 << 30);
              haveLossDelta = true;
            }
            if (lost != null) _prevAudioLost = lost;
            if (recv != null) _prevAudioRecv = recv;
          } else if (kind == 'video') {
            videoBytes = bytes;
            videoFrames = _statInt(values['framesReceived']);
            if (lost != null &&
                recv != null &&
                _prevVideoLost >= 0 &&
                _prevVideoRecv >= 0) {
              lostDelta += (lost - _prevVideoLost).clamp(0, 1 << 30);
              recvDelta += (recv - _prevVideoRecv).clamp(0, 1 << 30);
              haveLossDelta = true;
            }
            if (lost != null) _prevVideoLost = lost;
            if (recv != null) _prevVideoRecv = recv;
          }
      }
    }

    // Interval deltas need a previous poll; the first tick only
    // establishes the baseline (no weak / dead verdict yet).
    final prevAt = _prevPollAt;
    final intervalSeconds = prevAt == null
        ? 0.0
        : now.difference(prevAt).inMilliseconds / 1000.0;
    final haveBaseline =
        _prevAudioBytes >= 0 || _prevVideoBytes >= 0 || _prevVideoFrames >= 0;

    double? lossFraction;
    if (haveLossDelta && recvDelta + lostDelta > 0) {
      lossFraction = lostDelta / (lostDelta + recvDelta);
    }
    double? videoKbps;
    var videoFramesGrew = false;
    if (videoBytes != null &&
        _prevVideoBytes >= 0 &&
        videoFrames != null &&
        _prevVideoFrames >= 0 &&
        intervalSeconds > 0) {
      videoFramesGrew = videoFrames > _prevVideoFrames;
      if (videoFramesGrew) {
        videoKbps =
            (videoBytes - _prevVideoBytes).clamp(0, 1 << 62) *
            8 /
            intervalSeconds /
            1000;
      }
    }

    // Snapshot the previous totals BEFORE overwriting them —
    // the watchdog growth check below compares against these.
    final prevAudioBytes = _prevAudioBytes;
    final prevVideoBytes = _prevVideoBytes;
    final prevVideoFrames = _prevVideoFrames;
    final inboundGrew =
        (audioBytes != null &&
            prevAudioBytes >= 0 &&
            audioBytes > prevAudioBytes) ||
        (videoBytes != null &&
            prevVideoBytes >= 0 &&
            videoBytes > prevVideoBytes) ||
        (videoFrames != null &&
            prevVideoFrames >= 0 &&
            videoFrames > prevVideoFrames);

    // Remember this tick as the next tick's baseline.
    if (audioBytes != null) _prevAudioBytes = audioBytes;
    if (videoBytes != null) _prevVideoBytes = videoBytes;
    if (videoFrames != null) _prevVideoFrames = videoFrames;
    _prevPollAt = now;

    // --- Task 7: media watchdog (before the weak verdict — a
    // dead call must restart / end, not just step down). ---
    if (!haveBaseline) {
      _stallPolls = 0;
    } else if (inboundGrew) {
      _stallPolls = 0;
      // Media flows again — a pending watchdog recovery is over.
      _watchdogRecoveryDeadline = null;
    } else {
      _stallPolls++;
      if (_stallPolls >= _mediaDeadAfterStallPolls) {
        final sinceRestart = _watchdogRestartAt == null
            ? null
            : now.difference(_watchdogRestartAt!);
        if (sinceRestart != null && sinceRestart < _connectingTimeout) {
          // The watchdog restart is still inside its 45 s
          // recovery window — wait for it, do not pile on.
        } else if (_watchdogRestarts < _watchdogMaxRestarts) {
          _watchdogRestarts++;
          _watchdogRestartAt = now;
          _watchdogRecoveryDeadline = now.add(_connectingTimeout);
          print(
            'Buraq: media watchdog — no inbound media for ~10s, '
            'ICE restart #$_watchdogRestarts',
          );
          _iceRestartTried = false;
          _iceRestartRequested = false;
          _iceRestartAttemptedAt = null;
          _iceDisconnectedTimer?.cancel();
          _iceDisconnectedTimer = null;
          _iceDisconnected = false;
          // Fresh 10 s stall window for the restart — the old
          // stall count must not re-trigger at the next tick.
          _stallPolls = 0;
          final spent = await _tryIceRestartOrEnd();
          if (!spent) {
            // v2.7.4: the restart was deferred (no network /
            // socket never came back) — it spent nothing, so
            // it must not consume the one watchdog restart.
            // Refund it and clear the recovery deadline, so
            // the next stall tick can try again.
            _watchdogRestarts--;
            _watchdogRestartAt = null;
            _watchdogRecoveryDeadline = null;
          }
          return;
        } else {
          // One watchdog restart spent, 45 s gone, media still
          // dead: end plainly — never a frozen call with a
          // running timer.
          print('Buraq: media watchdog — still dead after restart, ending');
          unawaited(_endLocally('Connection lost'));
          return;
        }
      }
    }

    // --- Task 2: weak-network verdict + adaptive sender. ---
    // A tick with no usable signal at all is neutral — it neither
    // weakens nor heals the verdict.
    final weakNow =
        (rttSeconds != null && rttSeconds * 1000 > _weakRttMs) ||
        (lossFraction != null && lossFraction > _weakLossFraction) ||
        (videoKbps != null && videoKbps < _weakVideoKbps);
    final haveSignal =
        rttSeconds != null || lossFraction != null || videoKbps != null;
    if (!haveSignal) return;
    if (weakNow) {
      _weakPolls++;
      _goodPolls = 0;
    } else {
      _goodPolls++;
      _weakPolls = 0;
    }
    if (weakNow && !weakConnection.value) {
      weakConnection.value = true;
    } else if (!weakNow && _goodPolls >= 2 && weakConnection.value) {
      weakConnection.value = false;
    }
    if (_weakPolls >= _stepDownAfterWeakPolls && !_videoSteppedDown) {
      _videoSteppedDown = true;
      unawaited(_applyVideoSenderCap(_videoBitrateLow, _videoFramerateLow));
    } else if (_videoSteppedDown && _goodPolls >= _stepUpAfterGoodPolls) {
      _videoSteppedDown = false;
      unawaited(_applyVideoSenderCap(_videoBitrateFull, _videoFramerateFull));
    }
  }

  /// Step the video sender's cap up/down (task 2). Audio is
  /// never touched. Best-effort — a failure here must never
  /// break the call. MAINTAIN_FRAMERATE is kept on every step
  /// (the 1.6.11 preference).
  Future<void> _applyVideoSenderCap(int maxBitrate, int maxFramerate) async {
    if (_pc == null || status.value != CallStatus.connected) return;
    var sender = _videoSender;
    if (sender == null) {
      try {
        final senders = await _pc!.getSenders();
        for (final s in senders) {
          if (s.track?.kind == 'video') {
            sender = s;
            _videoSender = s;
            break;
          }
        }
      } catch (_) {}
    }
    if (sender == null) return;
    try {
      final params = sender.parameters;
      final encodings = params.encodings;
      if (encodings == null || encodings.isEmpty) return;
      encodings.first.maxBitrate = maxBitrate;
      encodings.first.maxFramerate = maxFramerate;
      params.degradationPreference =
          RTCDegradationPreference.MAINTAIN_FRAMERATE;
      await sender.setParameters(params);
      print('Buraq: video sender cap -> $maxBitrate bps / $maxFramerate fps');
    } catch (_) {}
  }

  /// ICE failure / connecting timeout after accept (v1.4.39): the
  /// old code ended the call at once, so "Connecting…" became
  /// "Call failed" with no retry. One restart per call instead:
  /// the caller re-offers with fresh ICE (new ufrag, new TURN
  /// allocation); the callee asks the caller to do it. After the
  /// one restart, a further failure is real and ends the call.
  ///
  /// v1.6.9: this also runs for CONNECTED calls now — before,
  /// the `calling`-only gate meant a call that lost its network
  /// after connecting had no recovery at all and just hung.
  /// A network handover resets the flags first (see
  /// _onNetworkHandover), so a switch always has a fresh
  /// restart available even if one was spent earlier.
  /// Usable network right now (v2.7.4): any interface other
  /// than `none`. A restart spent while this is false can only
  /// fail — the TURN allocation and the signal both need a
  /// route — so callers check this BEFORE spending the one
  /// restart, and defer instead.
  Future<bool> _hasUsableNetwork() async {
    try {
      final results = await Connectivity().checkConnectivity();
      if (results.isNotEmpty) {
        _lastConnectivity = results;
        return results.any((r) => r != ConnectivityResult.none);
      }
    } catch (_) {}
    // checkConnectivity failed (rare): fall back to the last
    // connectivity event the listener saw.
    return _lastConnectivity.any((r) => r != ConnectivityResult.none);
  }

  /// Wait for the signaling socket to be live (v2.7.4): the
  /// restart offer / restart-request is only worth sending
  /// once the socket is actually connected — the old code
  /// fired it into a dead socket and the 4 s retry in
  /// ChatService was far shorter than a fresh mobile-data
  /// handshake plus a sleeping Render wake-up. Nudges
  /// [ChatService.reconnectIfNeeded] while waiting. Returns
  /// false on timeout (or if the call ended meanwhile) — the
  /// caller must then DEFER, not spend the restart.
  Future<bool> _waitForSignalSocket() async {
    final deadline = DateTime.now().add(_signalSocketWait);
    while (DateTime.now().isBefore(deadline)) {
      if (status.value != CallStatus.calling &&
          status.value != CallStatus.connected) {
        return false;
      }
      if (ChatService.instance.isConnected) return true;
      ChatService.instance.reconnectIfNeeded();
      await Future.delayed(const Duration(milliseconds: 250));
    }
    return ChatService.instance.isConnected &&
        (status.value == CallStatus.calling ||
            status.value == CallStatus.connected);
  }

  /// Callee-side restart request (v2.7.4): the request itself
  /// must reach a live socket — the old fire-and-forget send
  /// spent the one request on a dead socket. Returns true only
  /// when the frame was actually handed over.
  Future<bool> _sendRestartRequest() async {
    if (peerUsername.isEmpty) return false;
    if (!await _waitForSignalSocket()) return false;
    return ChatService.instance.sendSignalAwaitable(
      toUsername: peerUsername,
      payload: {
        'kind': 'ice-restart-request',
        'from': _myUsername,
        'hadRelay': _iceRelayCount > 0,
      },
    );
  }

  /// Returns true when a restart was actually spent (offer /
  /// request handed to a live socket), false when the attempt
  /// was DEFERRED (no usable network, or the socket never came
  /// back) — a deferred attempt spends nothing and must not
  /// end the call; the next trigger (connectivity event,
  /// watchdog tick) retries. (v2.7.4)
  Future<bool> _tryIceRestartOrEnd({bool peerHadRelay = false}) async {
    if (status.value != CallStatus.calling &&
        status.value != CallStatus.connected) {
      return false;
    }
    // v2.7.4: a restart spent while there is no usable network
    // can only fail — the TURN allocation and the signal both
    // need a route. Defer instead of spending: the connectivity
    // event that brings a network back retries (see
    // _onNetworkHandover), and the handover window does not
    // count down while offline (see _armHandoverTimeout). The
    // window is armed here so the offline wait itself is
    // bounded (180 s cap, enforced in the window callback).
    if (!await _hasUsableNetwork()) {
      print('Buraq: ICE restart deferred — no usable network yet');
      _offlineSince ??= DateTime.now();
      if (status.value == CallStatus.connected) {
        _armHandoverTimeout();
      }
      return false;
    }
    // v1.6.6 DOUBLE-FIRE (see _iceRestartAttemptedAt): the
    // failure that spends the one restart arrives twice
    // (onIceConnectionState `failed` + onConnectionState
    // `failed`, milliseconds apart). The second call is the
    // same failure, not a failed restart — ending here killed
    // every mobile-data call ~15 s after Receive, before the
    // restart ever ran. Ignore a retry within 2 s of the last
    // attempt; the 45 s connecting timeout still ends a call
    // whose restart genuinely failed.
    //
    // v2.7.4: the stamp is only set by a REAL send now (see
    // _doIceRestart), so a deferred attempt never blocks the
    // next trigger — and the in-flight guard below covers the
    // concurrent double-fire while the socket wait is running.
    final now = DateTime.now();
    if (_iceRestartAttemptedAt != null &&
        now.difference(_iceRestartAttemptedAt!) < const Duration(seconds: 2)) {
      return false;
    }
    if (_iceRestartInFlight) {
      // A restart is already waiting on the socket — the same
      // failure arriving twice, not a second failure.
      return false;
    }
    if (_iceRestartTried || _iceRestartRequested) {
      _endLocally(_iceFailureReason());
      return false;
    }
    _iceRestartInFlight = true;
    try {
      // The pre-restart `disconnected` grace timer (10 s) was
      // armed for the OLD failure — it must not outlive the
      // restart and end the call inside the fresh 45 s window.
      // The post-restart ICE state (`checking` / `connected` /
      // `failed`) re-arms it if ICE disconnects again.
      _iceDisconnectedTimer?.cancel();
      _iceDisconnectedTimer = null;
      _iceDisconnected = false;
      if (_iAmCaller) {
        // Relay candidates existed (mine, or the peer's — it
        // tells me in the restart request) but pairing still
        // failed: the direct/srflx checks are what failed, so
        // this retry goes relay-only. No relay at all: a fresh
        // TURN allocation instead — relay-only cannot conjure a
        // relay candidate that was never gathered.
        final relayOnly =
            peerHadRelay || (_iceRelayCount > 0 && _iceGatheringComplete);
        return await _doIceRestart(relayOnly: relayOnly);
      } else {
        final sent = await _sendRestartRequest();
        if (!sent) {
          // Socket never came back: the request was never
          // seen, so nothing is spent — but arm the window so
          // the wait stays bounded.
          if (status.value == CallStatus.connected) {
            _armHandoverTimeout();
          }
          return false;
        }
        _iceRestartRequested = true;
        _iceRestartAttemptedAt = DateTime.now();
        // Give the caller's restart one more window; if nothing
        // connects by then, this is a real failure. Connected
        // calls get the 45 s handover window — _armConnectingTimeout
        // only acts while `calling`.
        if (status.value == CallStatus.connected) {
          _armHandoverTimeout();
        } else {
          _armConnectingTimeout();
        }
        return true;
      }
    } finally {
      _iceRestartInFlight = false;
    }
  }

  /// Caller-side ICE restart (v1.4.39, REAL restart since v1.6.0):
  /// a fresh offer with iceRestart — the callee renegotiates in
  /// place (see the 'offer' case), it is not a new call.
  ///
  /// BUG FOUND v1.6.0 — the v1.4.39 restart never restarted ICE.
  /// It called `createOffer({'iceRestart': true})`, but
  /// flutter_webrtc 1.7.0's Android side only reads `mandatory`
  /// / `optional` sub-maps out of the constraints
  /// (MediaConstraintsUtils.parseMediaConstraints) — a flat
  /// `iceRestart` key is silently dropped, so the native
  /// createOffer got EMPTY constraints and produced a plain
  /// re-offer: same ufrag, same ICE credentials, no new
  /// gathering, no new TURN allocation. The call then sat on
  /// "Connecting…" through its one restart and failed exactly
  /// as before. The fix passes the plugin's own format — the
  /// legacy `IceRestart` mandatory key, alongside the default
  /// OfferToReceiveAudio/Video keys — so libwebrtc actually
  /// generates a new ufrag/pwd and re-gathers. Before the offer
  /// it also pushes FRESH TURN credentials into the live
  /// connection with setConfiguration (flutter_webrtc 1.7.0
  /// exposes it; a failure there is swallowed and the restart
  /// still goes ahead on the original config) and resets the
  /// ICE gather counts, so _iceFailureReason describes the new
  /// gather. The 24 h static-auth credential itself is not
  /// "stale" inside one call — the fresh setConfiguration is
  /// about a fresh TURN ALLOCATION, not expiry.
  /// Returns true when the restart offer was actually handed
  /// to a live socket, false when deferred (socket never came
  /// back / no network) — a deferred offer spends nothing.
  /// (v2.7.4)
  Future<bool> _doIceRestart({bool relayOnly = false}) async {
    if (_pc == null ||
        (status.value != CallStatus.calling &&
            status.value != CallStatus.connected)) {
      return false;
    }
    // v2.7.4 ORDERING — signaling FIRST, ICE second. The old
    // code created the restart offer first and fired it into
    // whatever socket happened to be there: on a Wi-Fi →
    // mobile handover the socket is dead for seconds (fresh
    // data handshake + Render wake-up), the offer vanished —
    // and worse, the gather had already run on the dead
    // network, so every trickled candidate (onIceCandidate →
    // fire-and-forget _sendSignal) was lost too. Waiting for
    // the socket BEFORE createOffer means the gather runs on
    // the live network and its candidates trickle over the
    // live socket. The restart is spent ONLY when the offer
    // was actually handed over (below) — never before.
    if (peerUsername.isEmpty) return false;
    if (!await _waitForSignalSocket()) {
      print('Buraq: ICE restart deferred — signal socket never came back');
      if (status.value == CallStatus.connected) {
        _armHandoverTimeout();
      }
      return false;
    }
    try {
      // Fresh TURN credentials + fresh allocation on the live
      // connection (v1.6.0). Best-effort: if the plugin rejects
      // it, the IceRestart offer below still goes ahead.
      //
      // relayOnly (v1.6.6): the first gather HAD relay
      // candidates but pairing still failed, so this retry
      // gathers relay-only — flutter_webrtc 1.7.0 honours
      // iceTransportPolicy in setConfiguration
      // (IceTransportsType.RELAY). Never the first attempt:
      // forcing relay first would break Wi-Fi direct calls.
      // The callee applies the same policy in the re-offer
      // handler (see the 'offer' case).
      try {
        await _pc!.setConfiguration({
          'iceServers': TurnCredentials.iceServers(),
          'iceTransportPolicy': relayOnly ? 'relay' : 'all',
          'sdpSemantics': 'unified-plan',
        });
      } catch (e) {
        print('Buraq: ICE restart setConfiguration failed: $e');
      }
      _iceHostCount = 0;
      _iceSrflxCount = 0;
      _iceRelayCount = 0;
      _iceGatheringComplete = false;
      final offer = await _pc!.createOffer({
        'mandatory': {
          'OfferToReceiveAudio': true,
          'OfferToReceiveVideo': true,
          'IceRestart': true,
        },
        'optional': [],
      });
      await _pc!.setLocalDescription(offer);
      final sent = await ChatService.instance.sendSignalAwaitable(
        toUsername: peerUsername,
        payload: {
          'kind': 'offer',
          'iceRestart': true,
          'relayOnly': relayOnly,
          'sdp': offer.toMap(),
          'from': _myUsername,
          'isVideo': isVideo,
        },
      );
      if (!sent) {
        // The socket died again between the wait and the send:
        // the peer never saw this offer, so a fresh offer
        // later is a clean retry — nothing is spent.
        print('Buraq: ICE restart offer not delivered — deferring');
        if (status.value == CallStatus.connected) {
          _armHandoverTimeout();
        }
        return false;
      }
      // The offer is on the wire: NOW the restart is spent.
      _iceRestartTried = true;
      _iceRestartAttemptedAt = DateTime.now();
      // Connected calls get the 45 s handover window —
      // _armConnectingTimeout only acts while `calling`.
      if (status.value == CallStatus.connected) {
        _armHandoverTimeout();
      } else {
        _armConnectingTimeout();
      }
      return true;
    } catch (_) {
      // v2.7.4: a local failure (createOffer / setLocal) while
      // there is no network is a deferral, not a dead call —
      // ending here is what killed slow manual switches.
      if (!await _hasUsableNetwork()) {
        if (status.value == CallStatus.connected) {
          _armHandoverTimeout();
        }
        return false;
      }
      _endLocally(_iceFailureReason());
      return false;
    }
  }

  /// Enter PiP on demand (v1.6.12): the top-left back button /
  /// Android back during an active video call. Syncs pipEnabled
  /// first (a stale false would make native refuse), then asks
  /// native `enterPip` to shrink the activity at once. Video-only
  /// by construction: pipEnabled is only true for a live video
  /// call with its screen open (see _syncPipEnabled). Best-effort
  /// — a failure never ends or disturbs the call; the user just
  /// stays on the full call screen.
  Future<void> enterPip() async {
    if (!isVideo) return;
    if (status.value != CallStatus.calling &&
        status.value != CallStatus.connected) {
      return;
    }
    await _syncPipEnabled();
    try {
      await _pipChannel.invokeMethod<bool>('enterPip');
    } catch (_) {}
  }

  /// Picture-in-picture eligibility (v1.4.13): only a VIDEO call
  /// that is ringing (outgoing) or connected may enter PiP — an
  /// audio call just keeps going on audio + the ongoing-call
  /// notification + the Home banner. MainActivity reads this flag
  /// in onUserLeaveHint and enters PiP when the user presses Home.
  ///
  /// v1.6.13, task 6: AND only while its CallScreen is mounted
  /// ([_callScreenOpen], set by CallScreen initState/dispose).
  /// The old call-state-only gate is why the WHOLE app PiP'd:
  /// a live video call outlives its screen, so the flag stayed
  /// true while the user was on chat / home / settings — and
  /// onAppResumed re-armed it on every resume — and Home then
  /// shrank whatever screen was showing. Now every sync funnels
  /// through here and can only arm PiP while the call screen is
  /// actually up; leaving the screen disarms it at once, so a
  /// stale true flag can never survive a call end or a screen
  /// going away. A new screen mounting (Home banner tap) re-arms
  /// it via [setCallScreenOpen].
  Future<void> _syncPipEnabled() async {
    final enable =
        _callScreenOpen &&
        isVideo &&
        (status.value == CallStatus.calling ||
            status.value == CallStatus.connected);
    try {
      await _pipChannel.invokeMethod<bool>('setPipEnabled', {
        'enabled': enable,
      });
    } catch (_) {}
  }

  /// Exit an ACTIVE PiP window (v1.6.3, bug 1): setPipEnabled(false)
  /// only stops FUTURE entry — a window already open stayed on
  /// screen after the call ended, showing the chat / home behind
  /// it. Native `exitPip` finishes the activity only when it is
  /// in PiP; the cached engine keeps Dart alive, so the user just
  /// stays on their home screen. Only called from _cleanup /
  /// _resetState when the call was actually in PiP, and in
  /// _cleanup only AFTER the foreground service is stopped
  /// (native callLive=false), so onDestroy must not restart the
  /// service. The `pipDismissed` signal that finish() triggers is
  /// harmless here: _cleanup's callers set status to ended/idle
  /// synchronously right after _cleanup returns, and _resetState
  /// already set idle — so onPipDismissed() no-ops (it only acts
  /// while calling/connected). Never ends a live call.
  Future<void> _exitPipIfNeeded() async {
    try {
      await _pipChannel.invokeMethod<bool>('exitPip');
    } catch (_) {}
  }

  /// PiP window closed / dismissed (v1.4.15) — MainActivity sends
  /// this when the PiP window goes away AND the activity is
  /// finishing, and again from onDestroy as a backup. It is NEVER
  /// a hangup: the user only closed the small window. The whole
  /// PeerConnection stays alive — audio sender AND video sender —
  /// so the peer keeps hearing me AND keeps seeing my live video.
  /// Idempotent (the signal can arrive twice: mode-change + destroy)
  /// and a no-op when no call is live.
  /// * PiP is switched off for the dying activity instance, so a
  ///   relaunch does not pop straight back into a PiP window the
  ///   user just closed; [onAppResumed] re-arms it for the next
  ///   Home press while the call is still live.
  /// * The foreground service is re-started (idempotent) and the
  ///   persisted session refreshed, so the process stays anchored
  ///   and a later relaunch can still rejoin the same call.
  Future<void> onPipDismissed() async {
    isInPip.value = false;
    if (status.value != CallStatus.calling &&
        status.value != CallStatus.connected) {
      return;
    }
    try {
      await _pipChannel.invokeMethod<bool>('setPipEnabled', {'enabled': false});
    } catch (_) {}
    unawaited(_startCallForegroundService());
    unawaited(_persistCallSession());
  }

  /// The activity went away under a live call (v1.4.15, Dart
  /// `AppLifecycleState.detached` — the engine is detaching because
  /// the PiP window was dismissed or the activity was destroyed).
  /// No UI exists to touch here; just keep the call anchored: the
  /// foreground service is re-started and the session re-persisted.
  /// No-op when no call is live. Never hangs up, never stops the
  /// camera, never touches the PeerConnection.
  Future<void> onActivityDetached() async {
    if (status.value != CallStatus.calling &&
        status.value != CallStatus.connected) {
      return;
    }
    unawaited(_startCallForegroundService());
    unawaited(_persistCallSession());
  }

  /// Re-bind both video renderers to their live streams (v1.4.15).
  /// When the FlutterView is recreated (PiP dismiss → activity
  /// relaunch, or a plain return to the app), the native textures
  /// behind the renderers are gone, so the video can come back
  /// black even though the PeerConnection never died. Re-setting
  /// srcObject re-attaches the renderers to the streams that are
  /// still flowing. No-op when nothing is streaming. Safe to call
  /// repeatedly (CallScreen calls it on open, main.dart on resume).
  Future<void> reattachRenderers() async {
    try {
      if (!renderersReadyNotifier.value) {
        await localRenderer.initialize();
        await remoteRenderer.initialize();
        renderersReadyNotifier.value = true;
      }
    } catch (_) {}
    try {
      if (_localStream != null) localRenderer.srcObject = _localStream;
    } catch (_) {}
    try {
      if (_remoteStream != null) remoteRenderer.srcObject = _remoteStream;
    } catch (_) {}
  }

  /// Make sure my camera is still SENDING (v1.4.15, the user's
  /// clarification: the peer must keep SEEING my video after PiP
  /// closes, not just hear me). If a video track exists and I did
  /// NOT turn the camera off myself ([isVideoOn] is true) but the
  /// track somehow ended up disabled — e.g. the plugin paused the
  /// capturer across the activity teardown — re-enable it. A
  /// user-toggled camera-off is always respected (track stays
  /// disabled). Never stops or disposes a track here.
  void ensureLocalTracksLive() {
    if (!isVideo || !isVideoOn.value) return;
    for (final track
        in _localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
      try {
        if (!track.enabled) track.enabled = true;
      } catch (_) {}
    }
  }

  /// The app came back to the foreground with a live call (v1.4.15).
  /// Called from main.dart on resume. Re-binds the videos (they can
  /// come back black after a view recreation), makes sure my camera
  /// is still sending, re-arms PiP for the next Home press WHEN THE
  /// CALL SCREEN IS OPEN (v1.6.13, task 6: _syncPipEnabled stays
  /// false while the user is on chat / home / settings, so the
  /// resume re-arm can no longer PiP the whole app — the new
  /// MainActivity instance starts with pipEnabled == false and a
  /// remounted CallScreen is what re-enables it), and re-anchors
  /// the foreground service + persisted session. Never starts a
  /// new call, never rings the peer again.
  Future<void> onAppResumed() async {
    if (status.value != CallStatus.calling &&
        status.value != CallStatus.connected) {
      return;
    }
    await reattachRenderers();
    ensureLocalTracksLive();
    unawaited(_syncPipEnabled());
    unawaited(_startCallForegroundService());
    unawaited(_persistCallSession());
  }

  /// Save the live call so a relaunch after a swipe-away / process
  /// kill can rejoin it. Fire-and-forget; never throws.
  Future<void> _persistCallSession() async {
    if (peerUsername.isEmpty || _callId.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _persistedCallKey,
        jsonEncode({
          'peer': peerUsername,
          'displayName': peerDisplayName,
          'isVideo': isVideo,
          'callId': _callId,
          'iAmCaller': _iAmCaller,
          'savedAtMs': DateTime.now().millisecondsSinceEpoch,
        }),
      );
    } catch (_) {}
  }

  Future<void> _clearPersistedCallSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_persistedCallKey);
    } catch (_) {}
  }

  /// Rejoin the call that was live when the app process died
  /// (v1.4.13, Recents swipe / OS kill). Returns true once the
  /// rejoin offer was sent — the caller then shows CallScreen.
  /// Returns false (and clears nothing, so a later resume can
  /// retry inside the window) when there is no fresh session or
  /// the socket never comes back. A stale session (older than the
  /// window) is cleared, and the zombie foreground service is
  /// stopped with it — otherwise its "On a call" notification
  /// would linger with no call behind it.
  Future<bool> tryRejoinPersistedCall() async {
    if (status.value != CallStatus.idle) return false;
    Map<String, dynamic>? saved;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_persistedCallKey);
      if (raw == null) return false;
      saved = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return false;
    }
    final savedAt = DateTime.fromMillisecondsSinceEpoch(
      (saved['savedAtMs'] as num?)?.toInt() ?? 0,
    );
    if (DateTime.now().difference(savedAt) > _rejoinWindow) {
      await _clearPersistedCallSession();
      await _stopCallForegroundService();
      return false;
    }
    final peer = saved['peer'] as String? ?? '';
    final callId = saved['callId'] as String? ?? '';
    if (peer.isEmpty || callId.isEmpty) return false;
    // The socket must be back before the offer can go anywhere —
    // wait for the reconnect (up to ~15 s) instead of offering
    // into the void.
    if (!ChatService.instance.isConnected) {
      ChatService.instance.reconnectIfNeeded();
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (!ChatService.instance.isConnected &&
          DateTime.now().isBefore(deadline)) {
        await Future.delayed(const Duration(milliseconds: 250));
      }
    }
    if (!ChatService.instance.isConnected) return false;
    ensureListening();
    peerUsername = peer;
    peerDisplayName = saved['displayName'] as String? ?? peer;
    isVideo = saved['isVideo'] as bool? ?? true;
    _callId = callId;
    _iAmCaller = saved['iAmCaller'] as bool? ?? false;
    _wasAnswered = true;
    // _wasConnected is NOT set here: it is only set when ICE
    // actually connects again (onConnectionState), so a rejoin of
    // a still-ringing call never writes a duration row for a call
    // that never connected.
    endReason = '';
    lastError = '';
    _mediaError = '';
    _peerRangViaPush = false;
    _routeManuallySet = false;
    peerRinging.value = false;
    status.value = CallStatus.calling;
    // v1.6.10: screen stays on for the rejoined call too.
    unawaited(_enableWakelock());
    try {
      await _setupPeerConnection();
      final offer = await _pc!.createOffer();
      await _pc!.setLocalDescription(offer);
      _sendSignal({
        'kind': 'rejoin',
        'sdp': offer.toMap(),
        'call_id': _callId,
        'from': _myUsername,
        'isVideo': isVideo,
      });
      unawaited(_persistCallSession());
      unawaited(_syncPipEnabled());
      // The peer has 30 s to answer the rejoin; after that this
      // is a failed connection, never a missed call. Same
      // connecting timeout as a normal call (v1.4.39): one ICE
      // restart first, then fail with the reason.
      _armConnectingTimeout();
      return true;
    } catch (_) {
      lastError = _mediaError.isNotEmpty
          ? _mediaError
          : 'Could not rejoin the call. Check mic/camera permission.';
      await _cleanup();
      status.value = CallStatus.idle;
      return false;
    }
  }

  /// Ongoing-call foreground service (v1.4.13): "App theke ber hole
  /// call kete jay" — leaving the app killed the call because there
  /// was NO foreground service behind the WebRTC audio (the
  /// FOREGROUND_SERVICE_PHONE_CALL permission was declared but never
  /// used). The native service (CallForegroundService.kt, channel
  /// "burak/call") shows an ongoing "On a call" notification and
  /// keeps the audio alive while the app is backgrounded. Both calls
  /// are best-effort and never throw: an old build without the
  /// channel must not break the call itself.
  static const _callChannel = MethodChannel('burak/call');

  Future<void> _startCallForegroundService() async {
    try {
      await _callChannel.invokeMethod<bool>('startCallService');
    } catch (_) {}
  }

  Future<void> _stopCallForegroundService() async {
    try {
      await _callChannel.invokeMethod<bool>('stopCallService');
    } catch (_) {}
  }

  Future<void> _endLocally(String reason) async {
    // Snapshot BEFORE _cleanup zeroes the timers and the elapsed
    // time (same reason as hangup()).
    final wasConnected = _wasConnected;
    final answered = _wasAnswered || wasConnected;
    final duration = elapsed.value;
    final peer = peerUsername;
    final callId = _callId;
    final iAmCaller = _iAmCaller;
    final video = isVideo;
    final wasIncomingUnanswered =
        status.value == CallStatus.incoming && !_wasAnswered;
    final wasCallingUnanswered =
        status.value == CallStatus.calling && !_wasAnswered;
    // Answered call ending here (ICE failure / connecting timeout
    // after answer): remember it was answered, and write the
    // duration row when media actually flowed — never 'Missed'.
    // A no-answer timeout on MY side (still ringing, never
    // answered): write my own local missed row — the caller's
    // missed-call envelope arriving later dedups against it.
    if (answered && peer.isNotEmpty) {
      unawaited(_persistAnsweredCall(peer, video, duration));
      if (wasConnected && callId.isNotEmpty) {
        unawaited(
          _writeCallHistoryRow(
            peer: peer,
            callId: callId,
            isMine: iAmCaller,
            label:
                '${iAmCaller ? 'Outgoing' : 'Incoming'} ${video ? 'video' : 'voice'} call • ${formatCallDuration(duration)}',
          ),
        );
      } else if (callId.isNotEmpty) {
        // Answered but NEVER connected (accept → "Connecting…"
        // → failed, v1.4.39): the old code wrote NO row at all
        // here — see hangup() — so failed calls never appeared
        // in the inbox. Same 'Failed' row as there.
        unawaited(
          _writeCallHistoryRow(
            peer: peer,
            callId: callId,
            isMine: iAmCaller,
            label:
                '${iAmCaller ? 'Outgoing' : 'Incoming'} ${video ? 'video' : 'voice'} call • Failed',
          ),
        );
      }
    } else if (wasIncomingUnanswered && peer.isNotEmpty && callId.isNotEmpty) {
      unawaited(
        _writeCallHistoryRow(
          peer: peer,
          callId: callId,
          isMine: false,
          label: 'Missed ${video ? 'video' : 'voice'} call',
          unreadDelta: 1,
        ),
      );
    } else if (wasCallingUnanswered &&
        iAmCaller &&
        peer.isNotEmpty &&
        callId.isNotEmpty) {
      // I placed this call and it was never answered (no-answer
      // timeout / peer offline / ICE failure before answer): my
      // own side gets 'Outgoing … • No answer'. The callee's
      // missed row comes from the envelope / server row, never
      // from here — so the two sides never double each other.
      unawaited(
        _writeCallHistoryRow(
          peer: peer,
          callId: callId,
          isMine: true,
          label: 'Outgoing ${video ? 'video' : 'voice'} call • No answer',
        ),
      );
    }
    await _cleanup();
    _finishEnded(reason);
  }

  void _startElapsedTimer() {
    _elapsedTimer?.cancel();
    elapsed.value = Duration.zero;
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      elapsed.value = elapsed.value + const Duration(seconds: 1);
      // v1.4.15: re-persist the live call every 30 s. The rejoin
      // window (120 s) used to run from the last save — start /
      // answer / connect only — so a call older than 2 minutes
      // that died (PiP dismiss + process kill) could never rejoin
      // and just ended. Refreshing the timestamp keeps any
      // still-live call rejoinable for its whole duration.
      if (elapsed.value.inSeconds % 30 == 0) {
        unawaited(_persistCallSession());
      }
    });
  }

  Future<void> _cleanup() async {
    // The call is really over — no rejoin, no PiP, no foreground
    // service after this (v1.4.13). _cleanup runs on every end
    // path (hangup / remote hangup / error), so this is the one
    // place the persisted session is cleared.
    // v1.6.10: the screen wakelock dies with the call — the
    // phone's normal screen timeout returns after hangup.
    unawaited(_disableWakelock());
    // v1.6.3, bug 1: snapshot PiP BEFORE clearing the flag — the
    // window is exited at the end of this method (see below).
    final wasInPip = isInPip.value;
    unawaited(_clearPersistedCallSession());
    isInPip.value = false;
    try {
      await _pipChannel.invokeMethod<bool>('setPipEnabled', {'enabled': false});
    } catch (_) {}
    _noAnswerTimer?.cancel();
    _iceDisconnectedTimer?.cancel();
    _iceDisconnectedTimer = null;
    _iceDisconnected = false;
    // v2.6.5: the route re-assert timers die with the call —
    // a 1200 ms re-assert must never fire into the next call.
    _cancelRouteReasserts();
    // v2.7.3: the 300 ms plug/unplug debounce is never cancelled
    // anywhere else — a stale firing mid-cleanup sees status
    // still `connected` and re-applies the call route (mode +
    // SCO) AFTER the dispose below. Kill it here, before the
    // audio teardown.
    _deviceChangeTimer?.cancel();
    _deviceChangeTimer = null;
    // v1.6.9: the network watch and any handover window die
    // with the call — never leak past it.
    unawaited(_connectivitySub?.cancel());
    _connectivitySub = null;
    _handoverTimer?.cancel();
    _handoverTimer = null;
    // v1.6.13: the media-health poll (tasks 2 + 7) dies here too.
    _stopMediaHealthPoll();
    _pendingIce.clear();
    _remoteDescriptionSet = false;
    _elapsedTimer?.cancel();
    _autoResetTimer?.cancel();
    _autoResetTimer = null;
    _pendingOffer = null;
    _wasAnswered = false;
    _wasConnected = false;
    _iAmCaller = false;
    _callId = '';
    _incomingSince = null;
    _peerRangViaPush = false;
    _iceRestartTried = false;
    _iceRestartRequested = false;
    _iceRestartAttemptedAt = null;
    _iceRestartInFlight = false;
    _offlineSince = null;
    _routeManuallySet = false;
    peerRinging.value = false;
    incoming.value = false;
    // v1.6.0 (item 9): same as [_resetState] — a stale
    // awaiting-offer / auto-answer flag must never survive the
    // end of a call into the next one.
    _awaitingOffer = false;
    _autoAnswerPeer = '';
    _autoAnswerUntil = null;
    unawaited(_stopRing());
    unawaited(NotificationService.instance.cancelCall());
    // v1.6.3, bug 1: AWAITED, not fire-and-forget — the native
    // handler sets callLive=false when this lands, and the PiP
    // exit below finishes the activity; onDestroy must see
    // callLive=false or it restarts the foreground service.
    await _stopCallForegroundService();
    // v1.9.5 — DISPOSE, not just close: flutter_webrtc's native
    // AudioSwitchManager sets MODE_IN_COMMUNICATION on the first
    // getUserMedia / remote audio track and only restores
    // MODE_NORMAL in peerConnectionDispose, when the last
    // peer-connection observer is removed. close() alone leaves
    // the observer registered, so the phone stayed in call mode
    // forever after the first call — every later voice message
    // played through the earpiece (and BT headphones lost A2DP)
    // instead of the headphones / loudspeaker. dispose() also
    // closes the connection natively, so this is strictly more
    // teardown, never less.
    try {
      await _pc?.close();
    } catch (_) {}
    try {
      await _pc?.dispose();
    } catch (_) {}
    _pc = null;
    // v2.6.4: clear the communication device the plugin may
    // have left selected, so later media (voice messages,
    // music) routes normally instead of staying on the call
    // route. Best-effort — the dispose above is the real
    // MODE_NORMAL restore (v1.9.5); this only clears a stale
    // device selection. (flutter_webrtc 1.7.0 Helper API,
    // verified in the plugin source.)
    try {
      await Helper.clearAndroidCommunicationDevice();
    } catch (_) {}
    _remoteStream = null;
    await _stopLocalMedia();
    remoteRenderer.srcObject = null;
    try {
      await Helper.setSpeakerphoneOn(false);
    } catch (_) {}
    // v2.7.3: the native post-call reset (MODE_NORMAL + stop
    // SCO + clear the communication device) — the plugin
    // dispose above cannot undo the native route the app
    // forced. Runs after _stopCallForegroundService above set
    // native callLive=false, so the native guard lets it
    // through.
    await _resetAudioAfterCall();
    isMuted.value = false;
    isSpeakerOn.value = false;
    isVideoOn.value = true;
    audioOutput.value = AudioOutput.earpiece;
    bluetoothAvailable.value = false;
    wiredAvailable.value = false;
    _lastHeadsetDeviceId = null;
    _routeBeforeHeadset = null;
    elapsed.value = Duration.zero;
    // v1.6.3, bug 1: LAST statement, on purpose. If the call was
    // in PiP, close the window now — the service is already
    // stopped above and the caller (hangup / remote hangup /
    // _endLocally / rejoin failure) sets status to ended/idle
    // synchronously right after this await returns, so the
    // `pipDismissed` signal that finish() triggers can only be
    // delivered after status is no longer calling/connected and
    // onPipDismissed() no-ops instead of resurrecting the call.
    if (wasInPip) await _exitPipIfNeeded();
  }
}

/// One answered call, for the answered-call registry (bug 2): a
/// stale server-stored missed row for this peer is suppressed
/// while this record is fresh (10 min — see [CallService.hadAnsweredCall]).
class _AnsweredCall {
  _AnsweredCall({
    required this.isVideo,
    required this.endedAt,
    required this.duration,
  });
  final bool isVideo;
  final DateTime endedAt;
  final Duration duration;
}
