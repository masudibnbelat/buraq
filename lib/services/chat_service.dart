import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../config/api_config.dart';
import '../models/models.dart';
import 'disappearing_timer.dart';
import 'e2ee_service.dart';
import 'local_db.dart';

/// One incoming live message (decoded from a `message` frame).
class LiveMessage {
  LiveMessage({
    required this.fromUserId,
    required this.fromUsername,
    required this.kind,
    required this.id,
    required this.text,
    required this.time,
    this.mediaId,
    this.mediaKind,
    this.fileName,
    this.groupId,
    this.viewOnce = false,
    this.waveform = const [],
    // Reply quote (v1.4.30): travels in the envelope, like the
    // text itself — the server forwards envelopes opaquely.
    this.replyTo,
    this.replySenderName,
    this.replySenderIsMine = false,
    this.replyKind,
    this.replyId,
    this.durationSec = 0,
    // E2EE (v2.0.9): set by ChatService on decrypt — the bubble
    // shows a lock for [encrypted], and the "couldn't decrypt"
    // placeholder when [decryptFailed].
    this.encrypted = false,
    this.decryptFailed = false,
    // E2EE media (v2.1.0): the DECRYPTED media key material for
    // this message's file (MediaDownloader uses it); [mediaDecryptFailed]
    // means the file is ciphertext but its key could not be read —
    // the bubble must not download it.
    this.mediaKey,
    this.mediaDecryptFailed = false,
  });
  final String fromUserId;
  final String fromUsername; // '' when the sender used the old format
  final String
  kind; // 'message' | 'request' | 'accept' | 'group' | 'delete' | 'edit' | 'react' | 'disappearing'
  final String id;
  final String text;
  final DateTime time;

  /// Chat-delete for everyone (v1.6.7): a 'delete' envelope whose
  /// text is {"chat_delete": true} — no message id — means the
  /// sender deleted the WHOLE chat, not one message. The server
  /// forwards envelopes opaquely and stores them for an offline
  /// peer (same as a per-message delete), so no server change
  /// was needed. Shared by Home + ChatScreen so both sides test
  /// the same payload.
  bool get isChatDelete {
    if (kind != 'delete') return false;
    try {
      final payload = jsonDecode(text) as Map<String, dynamic>;
      return payload['chat_delete'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Server group id (only when kind == 'group').
  final String? groupId;

  /// Server media id for image/video/voice/document messages
  /// (download once via GET /media/:id). Null for plain text.
  final String? mediaId;
  final String?
  mediaKind; // 'image' | 'video' | 'voice' | 'document' | 'drawing'
  final String? fileName; // original file name (documents / voice)

  /// View-once voice: the receiver may play it exactly once.
  final bool viewOnce;

  /// Voice waveform levels (0..1) for the bubble's waveform.
  final List<double> waveform;

  /// Reply quote, when this message replies to another one.
  final String? replyTo;
  final String? replySenderName;
  final bool replySenderIsMine;
  final String? replyKind;
  final String? replyId;

  /// Voice (and video) length in whole seconds (v1.4.41): the
  /// sender records it, it travels in the envelope, and the
  /// receiver's bubble shows it. Before this the envelope never
  /// carried it, so every RECEIVED voice showed 0:00.
  final int durationSec;

  /// E2EE (v2.0.9): the text travelled encrypted; [decryptFailed]
  /// means the envelope could not be decrypted (text is the
  /// placeholder, never raw ciphertext).
  final bool encrypted;
  final bool decryptFailed;

  /// E2EE media (v2.1.0): the decrypted media key material
  /// (base64url JSON {"k","n"}) for this message's file.
  final String? mediaKey;

  /// E2EE media (v2.1.0): the file is ciphertext but its key could
  /// not be decrypted — the bubble shows "couldn't decrypt" and
  /// must NOT download the file (it would burn the download-once
  /// copy for nothing).
  final bool mediaDecryptFailed;
}

/// A real delivery receipt from the server / recipient — never
/// synthesised locally. `kind` is 'delivered' (reached the
/// recipient's device) or 'read' (recipient opened the chat).
class DeliveryReceipt {
  DeliveryReceipt({
    required this.clientMsgId,
    required this.kind,
    required this.byUserId,
    required this.byUsername,
    this.readBy = const [],
  });
  final String clientMsgId;
  final String kind; // 'delivered' | 'read'
  final String byUserId;
  final String byUsername;

  /// Group chats: every username that has read the message so far.
  final List<String> readBy;
}

/// WebSocket relay client for `GET /ws?token=...`.
///
/// SINGLETON: Home and ChatScreen share one connection. The server
/// keeps only one live socket per user (its peers map is keyed by
/// user id), so a second connection would steal delivery from the
/// first. Never call dispose() from a screen — only cancel your own
/// subscriptions.
///
/// RECONNECT (v1.1.7): the socket is NOT assumed alive. `connected`
/// turns true only after the WebSocket handshake succeeds
/// ([WebSocketChannel.ready]). Any drop — Render free tier sleeping
/// after ~15 min idle, Wi-Fi/mobile switch, phone sleep, app
/// backgrounded — schedules a reconnect with exponential backoff
/// (1s, 2s, 5s, 10s, 30s max) until it succeeds, and the offline
/// outbox is flushed on every reconnect. A 15s ping watches for a
/// half-open (silent-dead) socket: no frame for 45s forces a
/// reconnect. Screens never have to re-call [connect]; [reconnectIfNeeded]
/// (called on app resume) is enough.
///
/// ENVELOPE FORMAT (client-side, server is an opaque relay):
/// base64(json {"from": "<my username>", "kind": "message"|"request"|"accept",
/// "text": "..."}). The server sends `from` as a user id, so the
/// sender's username must travel inside the envelope — otherwise the
/// receiver could never tell WHO sent a friend request. Old plain
/// base64(plaintext) envelopes still decode as kind 'message'.
/// There is NO new server endpoint for requests: 'request' and
/// 'accept' are just kinds of the same relayed envelope.
///
/// OFFLINE (v1.0.0, hardened v1.1.26): [send] NEVER returns null
/// any more, and it ALWAYS writes the message to the SQLite outbox
/// FIRST — online or offline — with a UUID `client_msg_id`. The
/// row is deleted ONLY when the server acks it (`sent` / `queued`
/// frame, see the ack listener in the constructor). The old code
/// never enqueued an online send and deleted the row right after
/// handing the frame to the socket, so a socket drop in between
/// lost the message while its bubble stayed Pending forever.
/// A flush resends every still-pending row on reconnect; the
/// server dedups on `client_msg_id`, so a retry after a crash
/// can never double-send.
///
/// RECEIPTS (v1.0.0): ticks come only from real frames — `sent` /
/// `queued` (server ack), `delivered` (recipient device got it),
/// `read` (recipient opened the chat). Nothing here is faked from a
/// timer. When the socket is down, receipts fall back to
/// POST /receipts (server patch required — see delivery.rs).
///
/// HONESTY — NO REAL E2EE YET: the Phase 3 Rust crypto core (X3DH +
/// Double Ratchet) is not built. Until then the envelope is just
/// base64(JSON). The server relays it verbatim and never logs it,
/// but it is NOT end-to-end encrypted.
class ChatService {
  ChatService._internal() {
    // v1.1.26: an outbox row dies ONLY on its server ack. The
    // server answers `sent` (peer live) or `queued` (peer offline,
    // stored) for every send — that ack is the only proof the
    // message is safe on the server. flushOutbox() resends, it
    // never deletes.
    _ackedController.stream.listen((id) {
      unawaited(LocalDb.instance.removeFromOutbox(id));
    });
    // E2EE (v2.0.9): generate the identity keypair and upload the
    // public key as soon as there is a token (no-op when there is
    // none yet — _openSocket retries on every connect).
    unawaited(E2eeService.instance.ensureOwnKey());
  }
  static final ChatService instance = ChatService._internal();
  factory ChatService() => instance;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  String? _token;
  String _myUsername = '';

  /// Reconnect state (v1.1.7): backoff timer, attempt count, ping
  /// timer, last-frame timestamp, and a generation counter so a
  /// late callback from a dead socket can never kill its replacement.
  Timer? _reconnectTimer;
  Timer? _pingTimer;
  int _reconnectAttempt = 0;
  int _socketGeneration = 0;
  DateTime? _lastFrameAt;
  bool _connecting = false;
  bool _manualDisconnect = false;

  /// Backoff steps in seconds (1s, 2s, 5s, 10s, then 30s forever).
  static const _backoffSecs = <int>[1, 2, 5, 10, 30];

  /// True while the socket is open.
  final ValueNotifier<bool> connected = ValueNotifier<bool>(false);

  final StreamController<LiveMessage> _incomingController =
      StreamController<LiveMessage>.broadcast();
  final StreamController<String> _ackedController =
      StreamController<String>.broadcast();
  final StreamController<String> _typingController =
      StreamController<String>.broadcast();
  final StreamController<String> _warningsController =
      StreamController<String>.broadcast();
  final StreamController<Map<String, dynamic>> _signalController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<DeliveryReceipt> _receiptController =
      StreamController<DeliveryReceipt>.broadcast();

  /// Peer usernames the server reports as OFFLINE for a call signal
  /// (frame {"type":"signal_offline","to":"<username>"}). Fed from
  /// _onFrame. An old server never sends it, so nothing depends on
  /// it arriving — CallService just ends a still-ringing call when
  /// it does. No missed-call envelope is sent for this case: the
  /// server already stores one for offline callees.
  final StreamController<String> _peerOfflineController =
      StreamController<String>.broadcast();

  /// Peer usernames the server rang via push for a call signal
  /// (v1.1.30, server 0.6.0 — a `signal_ringing` frame naming the
  /// called user in `to`). The pending call is stored server-side:
  /// on no-answer timeout / hangup-before-answer the caller sends
  /// 'cancel' and the server turns it into the missed-call row,
  /// so the caller must NOT also send a missed-call envelope.
  final StreamController<String> _peerRingingController =
      StreamController<String>.broadcast();

  /// Incoming messages from other users.
  Stream<LiveMessage> get incoming => _incomingController.stream;

  /// Call-signaling frames from other users: {'from': user id,
  /// 'payload': {...}} — opaque SDP/ICE, relayed live by the server.
  Stream<Map<String, dynamic>> get signals => _signalController.stream;

  /// Usernames the server says are offline (see _peerOfflineController).
  Stream<String> get peerOffline => _peerOfflineController.stream;

  /// Usernames the server rang via push (see _peerRingingController).
  Stream<String> get peerRinging => _peerRingingController.stream;

  /// Client message ids the server acked (`sent` / `queued`).
  Stream<String> get acked => _ackedController.stream;

  /// Real delivered / read receipts for my messages.
  Stream<DeliveryReceipt> get receipts => _receiptController.stream;

  /// User ids that are typing right now.
  Stream<String> get typingFrom => _typingController.stream;

  /// Presence changes broadcast by the server (v1.4.31): one map
  /// per connect/disconnect — {'username', 'online': bool,
  /// 'last_seen_at': unix seconds or null}. An old server never
  /// sends it; the chat header then falls back to polling the
  /// presence endpoint, so nothing depends on it arriving.
  final StreamController<Map<String, dynamic>> _presenceController =
      StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get presence => _presenceController.stream;

  /// Disappearing-timer sync (v1.6.0): one map per received
  /// 'disappearing' envelope — {'chatId', 'username', 'seconds'}.
  /// The chatId is the usual 1-1 id for the sender. The service saves
  /// the prefs value itself before emitting, so listeners only
  /// update live state (header badge, prune timers). Never a
  /// bubble: the envelope is intercepted in _onFrame and never
  /// reaches the incoming LiveMessage stream.
  final StreamController<Map<String, dynamic>> _disappearingController =
      StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get disappearingChanged =>
      _disappearingController.stream;

  /// Group-meta sync (v1.8.9 / server 1.0.4): one group id per
  /// received 'group-meta' envelope — a member changed the group
  /// (rename, photo, members, nickname). Listeners refresh the
  /// group from /groups/mine (Home) or /groups/:id (an open
  /// chat). Never a bubble: the envelope is intercepted in
  /// _onFrame and never reaches the incoming LiveMessage stream.
  final StreamController<String> _groupMetaController =
      StreamController<String>.broadcast();
  Stream<String> get groupMetaChanged => _groupMetaController.stream;

  /// Recovery warnings the server sends on connect.
  Stream<String> get warnings => _warningsController.stream;

  bool get isConnected => connected.value;

  /// Id of the chat currently open on screen ('live-<username>' for
  /// 1-1, 'group-<id>' for groups), or null when no chat is open.
  /// ChatScreen sets this in initState and clears it in dispose.
  /// Home reads it to decide whether an incoming message deserves a
  /// notification: a message for the chat the user is already
  /// looking at never buzzes; every other chat does — foreground
  /// or background.
  static String? currentOpenChatId;

  /// Envelope ids already delivered to listeners in this session.
  /// The server dedups on `client_msg_id` too, but a reconnect can
  /// still re-deliver a stored envelope — this stops a double bubble.
  final Set<String> _seenIncomingIds = <String>{};

  /// Read/delivered receipts that could not be sent (v1.6.6,
  /// Bug B): the socket was down AND the REST fallback failed.
  /// Each entry is (kind, messageId, toUsername). Flushed on the
  /// next successful connect ([_flushPendingReceipts]) — a receipt
  /// is never silently dropped any more.
  final Set<(String, String, String)> _pendingReceipts =
      <(String, String, String)>{};

  /// Highest receipt status already persisted per client message id
  /// (v1.6.6, Bug C): a re-delivered 'delivered' frame must never
  /// downgrade a row that already reached 'read'. The sender's
  /// ticks are persisted centrally here (see _onFrame) so they
  /// survive the chat being closed — the open ChatScreen is no
  /// longer the only listener that ever writes them.
  final Map<String, MessageStatus> _receiptHighWater =
      <String, MessageStatus>{};

  /// After a username change: envelopes carry the sender's username,
  /// so the socket must use the new name without reconnecting.
  void updateUsername(String username) {
    _myUsername = username;
  }

  /// UUID v4 (no `uuid` package needed — Random.secure + the RFC
  /// version/variant bits). One per message; the server stores it
  /// and dedups on it.
  static String newClientMsgId() {
    final r = Random.secure();
    final bytes = List<int>.generate(16, (_) => r.nextInt(256));
    bytes[6] = (bytes[6] & 0x0F) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3F) | 0x80; // variant 10
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }

  /// Idempotent: reconnecting with the same token while live does
  /// nothing. A fresh [connect] always (re)starts the socket with a
  /// reset backoff — it is safe to call from Home/ChatScreen init.
  void connect(String token, {String username = ''}) {
    if (_channel != null && connected.value && _token == token) return;
    _token = token;
    _myUsername = username;
    _manualDisconnect = false;
    _reconnectAttempt = 0;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _openSocket();
    _listenConnectivity();
  }

  /// Reconnect right now if the socket is down (app resume, user
  /// action). No-op when already connected, already connecting, or
  /// when no token was ever given / the socket was closed on purpose
  /// (logout). Backoff resets so the next failure starts at 1s.
  void reconnectIfNeeded() {
    if (_token == null || _manualDisconnect) return;
    if (connected.value || _connecting) return;
    _reconnectAttempt = 0;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _openSocket();
  }

  /// Same as [reconnectIfNeeded] but also (re)stores the credentials
  /// first — for callers that have a fresh token/username.
  void ensureConnected(String token, {String username = ''}) {
    _token = token;
    if (username.isNotEmpty) _myUsername = username;
    _manualDisconnect = false;
    reconnectIfNeeded();
  }

  /// Open (or re-open) the socket. `connected` stays FALSE until the
  /// handshake actually succeeds ([WebSocketChannel.ready]) — a
  /// message sent before that is queued in the outbox, never dropped
  /// into a dead socket.
  void _openSocket() {
    final token = _token;
    if (token == null || token.isEmpty || _manualDisconnect) return;
    if (_connecting) return;
    // E2EE (v2.0.9): a token exists now — retry the public-key
    // upload when it has not happened yet (cheap no-op otherwise).
    unawaited(E2eeService.instance.ensureOwnKey());
    _tearDownSocket();
    _connecting = true;
    _socketGeneration++;
    final gen = _socketGeneration;
    late final WebSocketChannel channel;
    try {
      channel = WebSocketChannel.connect(Uri.parse(ApiConfig.wsUrl(token)));
    } catch (_) {
      _connecting = false;
      _onSocketLost(gen);
      return;
    }
    _channel = channel;
    _subscription = channel.stream.listen(
      (event) => _onFrame(event),
      onError: (_) => _onSocketLost(gen),
      onDone: () => _onSocketLost(gen),
      cancelOnError: false,
    );
    // Handshake watchdog: if `ready` never settles (network
    // black-hole, sleeping server), don't wait forever — treat it
    // as a lost socket so the backoff can try again.
    Timer(const Duration(seconds: 15), () {
      if (gen == _socketGeneration && _connecting && _channel == channel) {
        _onSocketLost(gen);
      }
    });
    channel.ready
        .then((_) {
          // A newer socket may already have replaced this one.
          if (gen != _socketGeneration || _channel != channel) return;
          _connecting = false;
          connected.value = true;
          _reconnectAttempt = 0;
          _lastFrameAt = DateTime.now();
          // DIAG (v1.1.32): release-visible — proves the socket
          // is live on this phone right now.
          print('Buraq: socket connected');
          _startPing();
          // Flush anything queued while offline, in order.
          unawaited(flushOutbox());
          // ... and any read/delivered receipts queued while the
          // socket was down (v1.6.6, Bug B).
          unawaited(_flushPendingReceipts());
        })
        .catchError((_) {
          if (gen != _socketGeneration) return;
          _connecting = false;
          _onSocketLost(gen);
        });
  }

  /// The socket died (error, close, or failed handshake). Tear it
  /// down and schedule a reconnect — unless this was a deliberate
  /// close or a stale callback from an already-replaced socket.
  void _onSocketLost(int gen) {
    if (gen != _socketGeneration) return;
    if (_manualDisconnect) return;
    // DIAG (v1.1.32): release-visible — a dead socket is the
    // prime suspect when messages/calls stop arriving.
    print('Buraq: socket lost, reconnecting');
    _connecting = false;
    _tearDownSocket();
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_manualDisconnect || _token == null) return;
    if (_reconnectTimer != null) return;
    final step = _reconnectAttempt < _backoffSecs.length
        ? _backoffSecs[_reconnectAttempt]
        : _backoffSecs.last;
    // Small jitter so two phones never retry in lock-step.
    final jitterMs = Random().nextInt(1000);
    _reconnectTimer = Timer(Duration(milliseconds: step * 1000 + jitterMs), () {
      _reconnectTimer = null;
      if (_manualDisconnect || _token == null) return;
      _reconnectAttempt++;
      _openSocket();
    });
  }

  /// 25s heartbeat: a ping keeps idle sockets (and Render's proxy)
  /// from silently dying, and a socket that answers nothing for 60s
  /// — half-open, dead without a close frame — is force-reconnected.
  void _startPing() {
    _pingTimer?.cancel();
    // HEARTBEAT (v1.1.30): ping every 15s, reconnect after 45s of
    // silence. The old 25s/60s let a NAT-dropped socket sit dead
    // for up to ~85s while the server still believed the peer was
    // online (its tx.send() succeeds into the void until TCP
    // itself notices) — an offer in that window vanished with no
    // signal_offline, no missed call, nothing. 45s + one tick is
    // ~60s worst case to a fresh socket (the server re-points its
    // peers map at the new connection), and the server answers
    // every ping with a pong, so a healthy socket never trips it
    // (three missed pongs before a reconnect).
    _pingTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!connected.value || _channel == null) {
        _pingTimer?.cancel();
        _pingTimer = null;
        return;
      }
      final last = _lastFrameAt;
      if (last != null && DateTime.now().difference(last).inSeconds >= 45) {
        // Silent for 45s: force a reconnect.
        _tearDownSocket();
        _scheduleReconnect();
        return;
      }
      try {
        _channel!.sink.add(jsonEncode({'type': 'ping'}));
      } catch (_) {
        _tearDownSocket();
        _scheduleReconnect();
      }
    });
  }

  /// Watch for the network coming back (Wi-Fi / mobile on, airplane
  /// mode off). The socket is re-opened here now — previously this
  /// only flushed the outbox, so a dead socket stayed dead even
  /// after the network returned.
  void _listenConnectivity() {
    _connectivitySub ??= Connectivity().onConnectivityChanged.listen((results) {
      final online = results.any((r) => r != ConnectivityResult.none);
      if (online) reconnectIfNeeded();
    });
  }

  /// Sends a message. `kind` is 'message' (accepted chat) or
  /// 'request' (first message to someone new). Returns the client
  /// message id (UUID), which the server echoes back in its `sent` /
  /// `queued` ack and in later `delivered` / `read` receipts.
  ///
  /// ALWAYS ENQUEUED FIRST (v1.1.26): the message goes into the
  /// SQLite outbox with the FULL chat id ('live-<username>') before
  /// anything touches the socket, online or offline. The frame is
  /// then sent if the socket is live; the outbox row is deleted
  /// only by the server ack (see the constructor listener), so a
  /// socket drop after send is a resend on reconnect, never a
  /// lost message. The caller must create the bubble with that id
  /// and `MessageStatus.pending` right away.
  String send({
    required String toUsername,
    required String text,
    String kind = 'message',
    String? mediaId,
    String? mediaKind,
    String? fileName,
    String? clientMsgId,
    String? chatId,
    bool viewOnce = false,
    List<double> waveform = const [],
    String? replyTo,
    String? replySenderName,
    bool replySenderIsMine = false,
    String? replyKind,
    String? replyId,
    int durationSec = 0,
    // E2EE media key (v2.1.0): the ALREADY ENCRYPTED wire string
    // for the file's key (ChatScreen encrypted it before upload).
    // Pass-through here — no crypto in send().
    String? mediaKeyWire,
  }) {
    final id = clientMsgId ?? newClientMsgId();
    final fullChatId = chatId ?? 'live-$toUsername';
    // E2EE (v2.0.9/2.1.0): 1-1 text/edit messages are encrypted
    // BEFORE they reach the outbox or the socket — the server only
    // ever sees ciphertext. Group messages and system frames go
    // through the plaintext path below. When encryption is
    // unavailable (peer has no key yet, offline) the message goes
    // as plaintext, exactly as before. A media message with an
    // empty caption still takes the encrypted path when it carries
    // a media key — the file is ciphertext, so the key must ride
    // encrypted too.
    if ((kind == 'message' || kind == 'edit') &&
        (text.isNotEmpty || mediaKeyWire != null)) {
      unawaited(
        _sendEncrypted(
          id: id,
          toUsername: toUsername,
          text: text,
          kind: kind,
          mediaId: mediaId,
          mediaKind: mediaKind,
          fileName: fileName,
          viewOnce: viewOnce,
          waveform: waveform,
          fullChatId: fullChatId,
          replyTo: replyTo,
          replySenderName: replySenderName,
          replySenderIsMine: replySenderIsMine,
          replyKind: replyKind,
          replyId: replyId,
          durationSec: durationSec,
          mediaKeyWire: mediaKeyWire,
        ),
      );
      return id;
    }
    // Enqueue first, always — the outbox is the source of truth.
    unawaited(
      _enqueue(
        id,
        toUsername,
        text,
        kind,
        mediaId,
        mediaKind,
        fileName,
        viewOnce,
        waveform,
        fullChatId,
        replyTo: replyTo,
        replySenderName: replySenderName,
        replySenderIsMine: replySenderIsMine,
        replyKind: replyKind,
        replyId: replyId,
        durationSec: durationSec,
      ),
    );
    if (_channel == null || !connected.value) return id;
    try {
      _sendFrame(
        id: id,
        toUsername: toUsername,
        text: text,
        kind: kind,
        mediaId: mediaId,
        mediaKind: mediaKind,
        fileName: fileName,
        viewOnce: viewOnce,
        waveform: waveform,
        replyTo: replyTo,
        replySenderName: replySenderName,
        replySenderIsMine: replySenderIsMine,
        replyKind: replyKind,
        replyId: replyId,
        durationSec: durationSec,
      );
    } catch (_) {
      // The socket died between the check and the write — the
      // row is already in the outbox, so the reconnect flush
      // sends it. Nothing is lost.
    }
    return id;
  }

  /// E2EE send path (v2.0.9): encrypt the text (+ reply quote)
  /// for the peer, then enqueue + send the CIPHERTEXT — the
  /// outbox row and the socket frame carry the wire string, never
  /// plaintext. The local bubble is built by the caller from the
  /// plaintext (see ChatScreen, which marks it encrypted when
  /// [E2eeService.isReadyFor] is true). On encryption failure the
  /// message goes as plaintext instead of being dropped.
  Future<void> _sendEncrypted({
    required String id,
    required String toUsername,
    required String text,
    required String kind,
    String? mediaId,
    String? mediaKind,
    String? fileName,
    bool viewOnce = false,
    List<double> waveform = const [],
    required String fullChatId,
    String? replyTo,
    String? replySenderName,
    bool replySenderIsMine = false,
    String? replyKind,
    String? replyId,
    int durationSec = 0,
    // E2EE media key (v2.1.0): the ALREADY ENCRYPTED wire string
    // for the file's key — pass-through, never re-encrypted here.
    // A null here with a non-null mediaId means plaintext media.
    String? mediaKeyWire,
  }) async {
    var wireText = text;
    String? wireReplyTo = replyTo;
    final cipher = text.isEmpty
        ? null
        : await E2eeService.instance.encryptFor(
            toUsername,
            text,
            replyTo: replyTo,
          );
    if (cipher != null) {
      wireText = cipher.text;
      wireReplyTo = cipher.replyTo;
    }
    await _enqueue(
      id,
      toUsername,
      wireText,
      kind,
      mediaId,
      mediaKind,
      fileName,
      viewOnce,
      waveform,
      fullChatId,
      replyTo: wireReplyTo,
      replySenderName: replySenderName,
      replySenderIsMine: replySenderIsMine,
      replyKind: replyKind,
      replyId: replyId,
      durationSec: durationSec,
      mediaKey: mediaKeyWire,
    );
    if (_channel == null || !connected.value) return;
    try {
      _sendFrame(
        id: id,
        toUsername: toUsername,
        text: wireText,
        kind: kind,
        mediaId: mediaId,
        mediaKind: mediaKind,
        fileName: fileName,
        viewOnce: viewOnce,
        waveform: waveform,
        replyTo: wireReplyTo,
        replySenderName: replySenderName,
        replySenderIsMine: replySenderIsMine,
        replyKind: replyKind,
        replyId: replyId,
        durationSec: durationSec,
        mediaKey: mediaKeyWire,
      );
    } catch (_) {
      // The socket died between the check and the write — the
      // row is already in the outbox, so the reconnect flush
      // sends it. Nothing is lost.
    }
  }

  Future<void> _enqueue(
    String id,
    String toUsername,
    String text,
    String kind,
    String? mediaId,
    String? mediaKind,
    String? fileName,
    bool viewOnce,
    List<double> waveform,
    String? chatId, {
    String? replyTo,
    String? replySenderName,
    bool replySenderIsMine = false,
    String? replyKind,
    String? replyId,
    int durationSec = 0,
    String? mediaKey,
  }) {
    return LocalDb.instance.enqueue(
      OutboxMessage(
        clientMsgId: id,
        // Full chat id ('live-<username>'), never the bare
        // username — the old default broke the outbox -> chat
        // mapping for messages queued while offline.
        chatId: chatId ?? 'live-$toUsername',
        toUsername: toUsername,
        kind: kind,
        text: text,
        mediaId: mediaId,
        mediaKind: mediaKind,
        fileName: fileName,
        viewOnce: viewOnce,
        waveform: waveform,
        replyTo: replyTo,
        replySenderName: replySenderName,
        replySenderIsMine: replySenderIsMine,
        replyKind: replyKind,
        replyId: replyId,
        durationSec: durationSec,
        mediaKey: mediaKey,
      ),
    );
  }

  void _sendFrame({
    required String id,
    required String toUsername,
    required String text,
    required String kind,
    String? mediaId,
    String? mediaKind,
    String? fileName,
    bool viewOnce = false,
    List<double> waveform = const [],
    String? replyTo,
    String? replySenderName,
    bool replySenderIsMine = false,
    String? replyKind,
    String? replyId,
    int durationSec = 0,
    // E2EE media key (v2.1.0): the already-encrypted wire string
    // for the file's key — the receiver decrypts it with the
    // shared key, then decrypts the downloaded file with it.
    String? mediaKey,
  }) {
    final envelope = base64Encode(
      utf8.encode(
        jsonEncode({
          'from': _myUsername,
          'kind': kind,
          'text': text,
          if (mediaId != null) 'media_id': mediaId,
          if (mediaKind != null) 'media_kind': mediaKind,
          if (fileName != null) 'file_name': fileName,
          // The server forwards the envelope opaque (base64) — it
          // never reads this, so no server change is needed.
          if (viewOnce) 'view_once': true,
          if (waveform.isNotEmpty) 'waveform': encodeWaveform(waveform),
          // Reply quote (v1.4.30): without these the other phone
          // never saw a quote at all — replyTo was local-only.
          if (replyTo != null) 'reply_to': replyTo,
          if (replySenderName != null) 'reply_sender': replySenderName,
          if (replySenderIsMine) 'reply_mine': true,
          if (replyKind != null) 'reply_kind': replyKind,
          if (replyId != null) 'reply_id': replyId,
          // Voice length (v1.4.41): the receiver's bubble shows
          // this; without it every received voice read 0:00.
          if (durationSec > 0) 'duration_sec': durationSec,
          // E2EE media key (v2.1.0): the file on the server is
          // ciphertext; only this (encrypted) key opens it.
          if (mediaKey != null) 'media_key': mediaKey,
        }),
      ),
    );
    _channel!.sink.add(
      jsonEncode({
        'type': 'send',
        'to': toUsername,
        'envelope': envelope,
        'id': id,
        'client_msg_id': id,
      }),
    );
  }

  /// Flush the outbox in order. A row is NEVER deleted here any
  /// more — it is deleted only by its server ack (`sent` /
  /// `queued`, constructor listener). A failure stops at that row
  /// so order is never scrambled; the ack for an already-sent row
  /// (server dedups on client_msg_id) deletes it on the next
  /// reconnect. Safe to call any time.
  Future<void> flushOutbox() async {
    if (!isConnected || _channel == null) return;
    final pending = await LocalDb.instance.pendingOutbox();
    for (final row in pending) {
      if (!isConnected || _channel == null) return;
      try {
        _sendFrame(
          id: row.clientMsgId,
          toUsername: row.toUsername,
          text: row.text,
          kind: row.kind,
          mediaId: row.mediaId,
          mediaKind: row.mediaKind,
          fileName: row.fileName,
          viewOnce: row.viewOnce,
          waveform: row.waveform,
          replyTo: row.replyTo,
          replySenderName: row.replySenderName,
          replySenderIsMine: row.replySenderIsMine,
          replyKind: row.replyKind,
          replyId: row.replyId,
          durationSec: row.durationSec,
          mediaKey: row.mediaKey,
        );
      } catch (_) {
        return; // stop here — retry the rest on the next reconnect.
      }
      // No delete here: the ack deletes the row. Deleting on send
      // was the message-loss bug (socket drop after send, before
      // the server ever stored it).
    }
  }

  Future<int> pendingOutboxCount() => LocalDb.instance.outboxCount();

  /// System frame: 'accept' tells the other side their request was
  /// accepted, 'decline' tells them it was declined, so their chat
  /// stops waiting. No text, no chat message. Queued like a normal
  /// message when offline. v1.6.0: [clientMsgId] lets callers mint
  /// a deterministic id (e.g. 'accept-<username>') so a double-tap
  /// re-sends the SAME envelope id and the peer dedups it instead
  /// of showing two system rows.
  String sendSystem({
    required String toUsername,
    required String kind,
    String? chatId,
    String? clientMsgId,
  }) {
    return send(
      toUsername: toUsername,
      text: '',
      kind: kind,
      chatId: chatId,
      clientMsgId: clientMsgId,
    );
  }

  /// Send a disappearing-timer change to a 1-1 peer (v1.6.0).
  /// Rides the normal opaque envelope channel via [send] with
  /// kind 'disappearing' and the seconds value as the text, so no
  /// server change is needed and an offline sender gets the
  /// outbox queue + reconnect flush for free. The receiver's
  /// _onFrame intercepts it (no bubble, no re-send back), so this
  /// cannot echo-loop. Callers must only call this for 1-1 chats.
  String sendDisappearing({required String toUsername, required int seconds}) {
    return send(
      toUsername: toUsername,
      text: seconds.toString(),
      kind: 'disappearing',
    );
  }

  /// Apply a received 'disappearing' envelope: persist the timer
  /// under the same prefs key the chat/profile screens read
  /// (the per-chat key for the sender), then notify live
  /// listeners. Receipt only — this never sends anything back.
  Future<void> _applyIncomingDisappearing(String chatId, int seconds) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('chat_disappearing_secs_$chatId', seconds);
    // v2.0.6: the Home row tag reads the same value live.
    DisappearingTimers.set(chatId, seconds);
    _disappearingController.add({
      'chatId': chatId,
      'username': chatId.startsWith('live-') ? chatId.substring(5) : '',
      'seconds': seconds,
    });
  }

  void sendTyping(String toUsername) {
    if (_channel == null || !connected.value) return;
    try {
      _channel!.sink.add(jsonEncode({'type': 'typing', 'to': toUsername}));
    } catch (_) {
      // Socket died mid-write — typing is best-effort, drop it.
    }
  }

  /// Tell the sender this message reached my device. Sent for every
  /// incoming message (the server forwards it to the original
  /// sender, who then shows the double tick). Falls back to
  /// POST /receipts when the socket is down.
  void sendDelivered(String messageId, String toUsername) {
    _sendReceipt('delivered', messageId, toUsername);
  }

  /// Tell the sender I opened the chat and saw this message.
  /// ChatScreen calls this only for messages actually on screen.
  void sendRead(String messageId, String toUsername) {
    _sendReceipt('read', messageId, toUsername);
  }

  void _sendReceipt(String kind, String messageId, String toUsername) {
    if (toUsername.isEmpty || messageId.isEmpty) return;
    if (_channel != null && connected.value) {
      try {
        _channel!.sink.add(
          jsonEncode({'type': kind, 'id': messageId, 'to': toUsername}),
        );
        return;
      } catch (_) {
        // Fall through to the REST fallback below.
      }
    }
    // v1.6.6 (Bug B): the old code fire-and-forgot the REST
    // fallback — when it failed too (offline entirely) the receipt
    // was LOST, not queued, and the sender's ticks stayed grey
    // forever. A failed receipt now joins [_pendingReceipts] and
    // is flushed on the next connect.
    unawaited(
      _sendReceiptRest(kind, messageId, toUsername).then((sent) {
        if (!sent) _pendingReceipts.add((kind, messageId, toUsername));
      }),
    );
  }

  /// REST fallback for receipts (POST /receipts). Needs the server
  /// patch in delivery.rs; a 404 from an old server deploy is
  /// swallowed silently — the WS path is the primary one.
  /// Returns true when the server accepted the receipt (2xx), false
  /// otherwise — the caller queues a false result for retry
  /// ([_pendingReceipts]) instead of dropping it.
  Future<bool> _sendReceiptRest(
    String kind,
    String messageId,
    String toUsername,
  ) async {
    final token = _token;
    if (token == null) return false;
    try {
      final res = await http
          .post(
            Uri.parse('${ApiConfig.baseUrl}/receipts'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode({'id': messageId, 'kind': kind, 'to': toUsername}),
          )
          .timeout(const Duration(seconds: 10));
      return res.statusCode >= 200 && res.statusCode < 300;
    } catch (_) {
      return false;
    }
  }

  /// Resend receipts queued while the socket was down (v1.6.6,
  /// Bug B). Called on every successful (re)connect, right after
  /// the outbox flush. A receipt that still cannot be sent is
  /// re-queued for the next connect — never dropped here.
  Future<void> _flushPendingReceipts() async {
    if (_pendingReceipts.isEmpty) return;
    final queued = _pendingReceipts.toList();
    _pendingReceipts.clear();
    for (final (kind, messageId, toUsername) in queued) {
      if (_channel != null && connected.value) {
        try {
          _channel!.sink.add(
            jsonEncode({'type': kind, 'id': messageId, 'to': toUsername}),
          );
          continue;
        } catch (_) {
          // Fall through to the REST attempt below.
        }
      }
      final sent = await _sendReceiptRest(kind, messageId, toUsername);
      if (!sent) _pendingReceipts.add((kind, messageId, toUsername));
    }
  }

  /// Call signaling (Phase 3): SDP offer/answer, ICE candidates,
  /// hangup/decline. Live-only relay — the server never stores it,
  /// and drops it silently when the peer is offline.
  /// Send a call/share signal. v1.4.12 — the old version dropped
  /// the frame SILENTLY when the socket was down at that exact
  /// moment (mobile data, network switch, Render asleep): the
  /// caller kept ringing, the callee never got the offer, the
  /// answerer sent an answer into the void and the call never
  /// connected. The server ALSO only stores `offer` frames for an
  /// offline peer — an `answer`/`ice` to a dead socket is dropped
  /// server-side with no trace. So: when the socket is down, open
  /// a fresh one and retry the frame once (up to ~4 s). A signal
  /// that still cannot be sent is a real failure the caller
  /// reports, not a silent drop.
  void sendSignal({
    required String toUsername,
    required Map<String, dynamic> payload,
  }) {
    unawaited(_sendSignalWithRetry(toUsername, payload));
  }

  Future<void> _sendSignalWithRetry(
    String toUsername,
    Map<String, dynamic> payload,
  ) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      if (_channel != null && connected.value) {
        try {
          _channel!.sink.add(
            jsonEncode({
              'type': 'signal',
              'to': toUsername,
              'payload': payload,
            }),
          );
          return;
        } catch (_) {
          // Socket died mid-write — fall through to reconnect.
        }
      }
      reconnectIfNeeded();
      // Wait for the fresh socket (ready-gated `connected`) before
      // the one retry — a blind immediate resend would hit the
      // same dead socket.
      final deadline = DateTime.now().add(const Duration(seconds: 4));
      while (DateTime.now().isBefore(deadline)) {
        if (_channel != null && connected.value) break;
        if (_manualDisconnect || _token == null) return;
        await Future.delayed(const Duration(milliseconds: 250));
      }
    }
  }

  /// Awaitable signal send (v2.7.4, call handover): like
  /// [_sendSignalWithRetry] but reports whether the frame was
  /// actually handed to a live socket. The call ICE-restart
  /// offer / restart-request must NOT be spent on a dead
  /// socket — a lost offer used to consume the one restart and
  /// the next failure ended the call. Returns true only when
  /// the frame was written to a connected socket. Waits up to
  /// [wait] TOTAL for the socket to come back (a fresh
  /// mobile-data handshake plus a sleeping Render wake-up is
  /// far longer than the old 4 s retry), nudging
  /// [reconnectIfNeeded] while it waits.
  Future<bool> sendSignalAwaitable({
    required String toUsername,
    required Map<String, dynamic> payload,
    Duration wait = const Duration(seconds: 15),
  }) async {
    final deadline = DateTime.now().add(wait);
    while (true) {
      if (_manualDisconnect || _token == null) return false;
      if (_channel != null && connected.value) {
        try {
          _channel!.sink.add(
            jsonEncode({
              'type': 'signal',
              'to': toUsername,
              'payload': payload,
            }),
          );
          return true;
        } catch (_) {
          // Socket died mid-write — fall through to reconnect.
        }
      }
      if (!DateTime.now().isBefore(deadline)) return false;
      reconnectIfNeeded();
      await Future.delayed(const Duration(milliseconds: 250));
    }
  }

  /// Re-open the socket (if needed) and flush the offline outbox.
  /// Called when the user taps a stuck Pending message: the old
  /// code had no manual retry at all — a message whose flush was
  /// missed (socket half-open, ack lost) sat Pending forever.
  void retryPending() {
    reconnectIfNeeded();
    unawaited(flushOutbox());
  }

  void _onFrame(dynamic event) {
    Map<String, dynamic> data;
    try {
      data = jsonDecode(event as String) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    // Any frame proves the socket is alive (heartbeat watchdog).
    _lastFrameAt = DateTime.now();
    final type = data['type'] as String? ?? '';
    switch (type) {
      case 'pong':
        // Heartbeat reply — nothing to do.
        return;
      case 'error':
        // Server-side frame error (e.g. unknown type) — ignore.
        return;
      case 'message':
        final id = data['id'] as String? ?? '';
        final envelope = data['envelope'] as String? ?? '';
        final decoded = _decodeEnvelope(envelope);
        // Dedup: a reconnect can re-deliver a stored envelope.
        // v1.6.6: a repeat is still acked AND still sends its
        // delivered receipt — the first delivery's ack/receipt may
        // have been the frame that got lost, and swallowing the
        // repeat silently was what left the sender stuck on one
        // grey tick. The bubble itself is never re-emitted.
        if (id.isNotEmpty && _seenIncomingIds.contains(id)) {
          try {
            _channel?.sink.add(jsonEncode({'type': 'ack', 'id': id}));
          } catch (_) {}
          if (decoded.$1.isNotEmpty) sendDelivered(id, decoded.$1);
          return;
        }
        if (id.isNotEmpty) {
          _seenIncomingIds.add(id);
          if (_seenIncomingIds.length > 1000) _seenIncomingIds.clear();
        }
        // DIAG (v1.1.32): release-visible — proves the message
        // frame reached this phone (no message text logged).
        print(
          'Buraq: message frame from=${decoded.$1} kind=${decoded.$2} id=$id',
        );
        // Disappearing-timer sync (v1.6.0): the peer changed the
        // timer on their phone. Intercept here, BEFORE the
        // LiveMessage stream — Home and ChatScreen must never see
        // this as a bubble. Save + notify, ack so the server
        // deletes its stored copy, then return. No sendDelivered:
        // there is no message to tick. Receipt never sends, so no
        // echo loop is possible.
        if (decoded.$2 == 'disappearing') {
          final secs = int.tryParse(decoded.$3.trim()) ?? -1;
          final from = decoded.$1;
          if (from.isNotEmpty && from != _myUsername && secs >= 0) {
            unawaited(_applyIncomingDisappearing('live-$from', secs));
          }
          if (id.isNotEmpty) {
            try {
              _channel?.sink.add(jsonEncode({'type': 'ack', 'id': id}));
            } catch (_) {}
          }
          return;
        }
        // Group-meta sync (v1.8.9 / server 1.0.4): a member
        // changed the group (rename, photo, members, nickname).
        // Intercept here, BEFORE the LiveMessage stream — Home
        // and ChatScreen must never see this as a bubble, a
        // notification or a tone. Emit the group id on
        // [groupMetaChanged]; listeners refresh from the server.
        // Ack so the server deletes its stored copy, then return.
        // No sendDelivered: there is no message to tick.
        if (decoded.$2 == 'group-meta') {
          final groupId = decoded.$7;
          if (groupId != null && groupId.isNotEmpty) {
            _groupMetaController.add(groupId);
          }
          if (id.isNotEmpty) {
            try {
              _channel?.sink.add(jsonEncode({'type': 'ack', 'id': id}));
            } catch (_) {}
          }
          return;
        }
        // E2EE (v2.0.9): decryption is async (it may fetch the
        // sender's public key) — the emit + ack happen in
        // [_emitIncoming] once the plaintext is ready. The ack is
        // NOT sent here: the sender's tick must not claim delivery
        // before this phone could actually read the message.
        unawaited(_emitIncoming(data, id, envelope));
      case 'sent':
      case 'queued':
        final id = data['id'] as String?;
        if (id != null) _ackedController.add(id);
      case 'delivered':
      case 'read':
        final id = data['id'] as String?;
        if (id == null || id.isEmpty) return;
        final readBy =
            (data['read_by'] as List?)?.map((e) => e.toString()).toList() ??
            <String>[];
        _receiptController.add(
          DeliveryReceipt(
            clientMsgId: id,
            kind: type,
            byUserId: data['from'] as String? ?? '',
            byUsername: data['by'] as String? ?? '',
            readBy: readBy,
          ),
        );
        // v1.6.6 (Bug C): persist the tick CENTRALLY, not only in
        // the open ChatScreen. Receipts used to be consumed only
        // by ChatScreen's listener — a 'read' that arrived while
        // the sender was on Home (or in another chat) had no
        // listener at all, so SQLite kept the old status and the
        // ticks were still grey when the chat was reopened. The
        // row id IS the client message id for my own messages, so
        // updateStatus lands on the right row. The high-water
        // guard stops a re-delivered 'delivered' from downgrading
        // a row that already reached 'read'.
        final status = type == 'read'
            ? MessageStatus.read
            : MessageStatus.delivered;
        final prev = _receiptHighWater[id];
        if (prev == null || status.index > prev.index) {
          _receiptHighWater[id] = status;
          if (_receiptHighWater.length > 1000) _receiptHighWater.clear();
          unawaited(LocalDb.instance.updateStatus(id, status));
        }
      case 'typing':
        final from = data['from'] as String?;
        if (from != null) _typingController.add(from);
      case 'presence':
        // Server broadcast on connect/disconnect (v1.4.31):
        // {'username', 'online': bool, 'last_seen_at': unix|null}.
        // The chat header listens and flips Online / Last seen
        // at once; a frame naming anyone else is ignored there.
        _presenceController.add({
          'username': data['username'] as String? ?? '',
          'online': data['online'] as bool? ?? false,
          'last_seen_at': data['last_seen_at'],
        });
      case 'signal':
        final payload = data['payload'];
        if (payload is Map<String, dynamic>) {
          // DIAG (v1.1.32): release-visible — proves the signal
          // frame reached this phone (no SDP logged).
          print('Buraq: signal frame kind=${payload['kind'] as String? ?? ''}');
          // v1.6.6 (Bug C, groups): a 'group-read' signal is the
          // group equivalent of a 'read' receipt, and it had the
          // same hole — it was only consumed by the open
          // ChatScreen's listener, so a member reading my message
          // while I was on Home never moved my tick. Persist the
          // tick centrally too (same high-water guard). The
          // per-reader list (readBy, for the seen avatars) still
          // only merges while the group chat is open — LocalDb has
          // no read-modify-write for it.
          if (payload['kind'] == 'group-read') {
            final msgId = payload['msg_id'] as String? ?? '';
            if (msgId.isNotEmpty) {
              final prevRead = _receiptHighWater[msgId];
              if (prevRead == null ||
                  MessageStatus.read.index > prevRead.index) {
                _receiptHighWater[msgId] = MessageStatus.read;
                unawaited(
                  LocalDb.instance.updateStatus(msgId, MessageStatus.read),
                );
              }
            }
          }
          _signalController.add({
            'from': data['from'] as String? ?? '',
            'payload': payload,
          });
        }
      case 'signal_offline':
        // The peer I signalled is offline — the call can never
        // connect. The username is in `to` (who I signalled).
        final to = data['to'] as String?;
        // DIAG (v1.1.32): release-visible.
        print('Buraq: peer offline: $to');
        if (to != null && to.isNotEmpty) _peerOfflineController.add(to);
      case 'signal_ringing':
        // The peer I called was offline, so the server stored the
        // pending call and rang them via push instead of reporting
        // offline. The username is in `to` (who I called).
        final to = data['to'] as String?;
        // DIAG (v1.1.32): release-visible.
        print('Buraq: peer ringing (push-to-ring): $to');
        if (to != null && to.isNotEmpty) _peerRingingController.add(to);
      case 'recovery_warning':
        final message = data['message'] as String?;
        if (message != null) _warningsController.add(message);
    }
  }

  /// Returns (fromUsername, kind, text, mediaId, mediaKind, fileName,
  /// groupId, viewOnce, waveform, replyTo, replySender, replyMine,
  /// replyKind, replyId, durationSec). Old plain envelopes fall back to
  /// ('', 'message', plaintext, null, null, null, null, false, [],
  /// null, null, false, null, null, 0).
  /// Emit an incoming 'message' frame as a [LiveMessage], after
  /// E2EE decryption when the envelope is encrypted (v2.0.9/2.1.0).
  /// The ack + delivered receipt are sent in every path — a
  /// message that could not be decrypted was still delivered, so
  /// the server must delete its stored copy and the sender must
  /// still get its double tick. Raw ciphertext is NEVER emitted:
  /// on decrypt failure the bubble shows a placeholder.
  Future<void> _emitIncoming(
    Map<String, dynamic> data,
    String id,
    String envelope,
  ) async {
    final decoded = _decodeEnvelope(envelope);
    var text = decoded.$3;
    var replyTo = decoded.$10;
    String? mediaKey;
    var encrypted = false;
    var decryptFailed = false;
    var mediaDecryptFailed = false;
    final from = decoded.$1;
    if (decoded.$2 == 'group' && E2eeService.isGroupEncrypted(text)) {
      // Group E2EE (v2.1.0): one map for all members — take my
      // entry and decrypt it with the 1-1 path.
      encrypted = true;
      try {
        final clear = await E2eeService.instance.decryptGroupEnvelope(
          myUsername: _myUsername,
          senderUsername: from,
          wire: text,
        );
        if (clear == null) throw const FormatException('e2ee group: empty');
        text = clear.text;
        replyTo = clear.replyTo;
        mediaKey = clear.mediaKeyMaterial;
      } catch (_) {
        decryptFailed = true;
        mediaDecryptFailed = true;
        text = 'This message couldn\u2019t be decrypted.';
        replyTo = null;
      }
    } else if ((decoded.$2 == 'message' || decoded.$2 == 'edit') &&
        E2eeService.isEncrypted(text)) {
      encrypted = true;
      try {
        final clear = await E2eeService.instance.decryptText(from, text);
        if (clear != null) text = clear;
        if (replyTo != null && E2eeService.isEncrypted(replyTo)) {
          try {
            replyTo = await E2eeService.instance.decryptText(from, replyTo);
          } catch (_) {
            replyTo = null;
          }
        }
      } catch (_) {
        decryptFailed = true;
        text = 'This message couldn\u2019t be decrypted.';
        replyTo = null;
      }
    }
    // E2EE media key (v2.1.0, 1-1): the envelope's `media_key`
    // field — decrypted independently of the text (an uncaptioned
    // photo has empty text but still carries a key). A present-but-
    // unreadable key means the file is ciphertext I cannot open:
    // mark it so the bubble never downloads it.
    final wireMediaKey = decoded.$16;
    if (wireMediaKey != null && wireMediaKey.isNotEmpty) {
      encrypted = true;
      try {
        mediaKey = await E2eeService.instance.decryptMediaKeyFrom(
          from,
          wireMediaKey,
        );
      } catch (_) {
        mediaDecryptFailed = true;
      }
    }
    _incomingController.add(
      LiveMessage(
        fromUserId: data['from'] as String? ?? 'unknown',
        fromUsername: decoded.$1,
        kind: decoded.$2,
        id: id,
        text: text,
        time: DateTime.now(),
        mediaId: decoded.$4,
        mediaKind: decoded.$5,
        fileName: decoded.$6,
        groupId: decoded.$7,
        viewOnce: decoded.$8,
        waveform: decoded.$9,
        replyTo: replyTo,
        replySenderName: decoded.$11,
        replySenderIsMine: decoded.$12,
        replyKind: decoded.$13,
        replyId: decoded.$14,
        durationSec: decoded.$15,
        encrypted: encrypted,
        decryptFailed: decryptFailed,
        mediaKey: mediaKey,
        mediaDecryptFailed: mediaDecryptFailed,
      ),
    );
    // Confirm receipt so the server deletes its stored copy,
    // and tell the sender it reached this device (double tick).
    if (id.isNotEmpty) {
      try {
        _channel?.sink.add(jsonEncode({'type': 'ack', 'id': id}));
      } catch (_) {}
      if (decoded.$1.isNotEmpty) sendDelivered(id, decoded.$1);
    }
  }

  (
    String,
    String,
    String,
    String?,
    String?,
    String?,
    String?,
    bool,
    List<double>,
    String?,
    String?,
    bool,
    String?,
    String?,
    int,
    // E2EE media key wire string (v2.1.0) — element 16.
    String?,
  )
  _decodeEnvelope(String envelope) {
    try {
      final raw = utf8.decode(base64Decode(envelope));
      final j = jsonDecode(raw) as Map<String, dynamic>;
      if (j.containsKey('text')) {
        return (
          j['from'] as String? ?? '',
          j['kind'] as String? ?? 'message',
          j['text'] as String? ?? '',
          j['media_id'] as String?,
          j['media_kind'] as String?,
          j['file_name'] as String?,
          j['group_id'] as String?,
          j['view_once'] as bool? ?? false,
          decodeWaveform(j['waveform'] as String?),
          j['reply_to'] as String?,
          j['reply_sender'] as String?,
          j['reply_mine'] as bool? ?? false,
          j['reply_kind'] as String?,
          j['reply_id'] as String?,
          (j['duration_sec'] as num?)?.toInt() ?? 0,
          // E2EE media key (v2.1.0): the encrypted wire string for
          // the file's key — element 16 of the record.
          j['media_key'] as String?,
        );
      }
      return (
        '',
        'message',
        raw,
        null,
        null,
        null,
        null,
        false,
        const [],
        null,
        null,
        false,
        null,
        null,
        0,
        null,
      );
    } catch (_) {
      try {
        return (
          '',
          'message',
          utf8.decode(base64Decode(envelope)),
          null,
          null,
          null,
          null,
          false,
          const [],
          null,
          null,
          false,
          null,
          null,
          0,
          null,
        );
      } catch (_) {
        return (
          '',
          'message',
          envelope,
          null,
          null,
          null,
          null,
          false,
          const [],
          null,
          null,
          false,
          null,
          null,
          0,
          null,
        );
      }
    }
  }

  /// Tear the current socket down without touching the reconnect
  /// schedule (used when opening a replacement socket, and by the
  /// ping watchdog when the socket is silent-dead).
  void _tearDownSocket() {
    _subscription?.cancel();
    _subscription = null;
    _pingTimer?.cancel();
    _pingTimer = null;
    try {
      _channel?.sink.close();
    } catch (_) {}
    _channel = null;
    connected.value = false;
  }

  /// Deliberate close (logout). Cancels any pending reconnect — the
  /// socket must NOT come back on its own after logout.
  void disconnectSocketOnly() {
    _manualDisconnect = true;
    _connecting = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _tearDownSocket();
  }

  /// Only call at app shutdown. Screens must NOT call this — the
  /// connection is shared (see class doc).
  void dispose() {
    disconnectSocketOnly();
    _connectivitySub?.cancel();
    _incomingController.close();
    _ackedController.close();
    _typingController.close();
    _warningsController.close();
    _signalController.close();
    _receiptController.close();
    _peerOfflineController.close();
    _peerRingingController.close();
    _presenceController.close();
    _disappearingController.close();
    _groupMetaController.close();
    connected.dispose();
  }
}
