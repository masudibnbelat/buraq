import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/call_service.dart';
import '../services/chat_service.dart';
import '../services/chat_store.dart';
import '../services/friend_requests.dart';
import '../theme/app_theme.dart';
import '../utils/time_format.dart';
import '../models/models.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';
import '../widgets/voice_recorder.dart';
import 'drawing_screen.dart';
import 'calls_screen.dart';
import 'image_viewer.dart';
import 'photo_editor_screen.dart';
import 'profile_screen.dart';

/// Chat screen. Messages are PERSISTED locally (ChatStore) — text,
/// media and voice survive leaving the chat and restarting the app.
/// Attachments are real: photos/videos/documents are picked from the
/// phone, copied into the app documents dir, previewed for real, and
/// (live chats) uploaded to the server media endpoint. Voice is
/// really recorded and played back. Calls / screen share are NOT
/// real yet — their buttons say "Coming soon", they never open a
/// fake call screen.
class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.chat});
  final ChatItem chat;

  /// Per-chat display-name override, stored locally in
  /// SharedPreferences as '<prefix><username>'. Only this phone sees
  /// it; the server username never changes.
  static const displayNameKeyPrefix = 'chat_display_name_';

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  List<ChatMessage> _messages = <ChatMessage>[];
  final _input = TextEditingController();
  final _scroll = ScrollController();
  // True while the composer has text — drives the + / send button.
  bool _hasText = false;
  // True while a voice recording is running — the composer hides
  // the Message field, the camera button and the + button, and the
  // recording panel takes the full width (WhatsApp-style).
  bool _voiceRecording = false;
  // Local display-name override for this chat (null = username).
  String? _displayName;
  ChatMessage? _replying;
  bool _typing = false;

  /// Disappearing messages: seconds after a message is sent/received
  /// before it is deleted from this phone. 0 = Off. Stored per chat.
  int _disappearingSecs = 0;
  final Map<String, Timer> _disappearingTimers = {};
  Color? _chatAccent;

  // Live WebSocket (real server, shared singleton — see ChatService).
  ChatService? _live;
  bool _liveConnected = false;
  StreamSubscription<LiveMessage>? _incomingSub;
  StreamSubscription<String>? _ackSub;
  StreamSubscription<String>? _typingSub;
  StreamSubscription<DeliveryReceipt>? _receiptSub;
  DateTime? _lastTypingSent;

  /// Message ids whose timestamp row is expanded (tap a bubble to
  /// toggle). Timestamps are hidden by default — only the tick row
  /// shows until the user taps.
  final Set<String> _expandedTimestamps = <String>{};

  /// Pagination: only the latest page is held in memory (RAM guard
  /// for very long chats). "Load earlier messages" prepends the
  /// next older page from SQLite.
  int _totalCount = 0;
  bool _loadingEarlier = false;

  /// Incoming message ids this open chat already sent a `read`
  /// receipt for (so we never spam the sender on every rebuild).
  final Set<String> _readSentFor = <String>{};

  // Friend-request state for this chat.
  bool get _isNote => widget.chat.id == 'note-to-self';
  bool get _isGroup => widget.chat.isGroup;
  bool _outgoingPending = false;
  bool _incomingRequest = false;
  bool _uploadingMedia = false;

  @override
  void initState() {
    super.initState();
    _chatAccent = widget.chat.accentSeed;
    _loadDisappearing();
    _input.addListener(_onInputChanged);
    _loadDisplayName();
    _loadPersisted();
    if (!_isNote) {
      // Groups have no friend requests — but they still need the
      // shared socket to receive group messages.
      if (!_isGroup) _loadRequestState();
      _connectLive();
    }
  }

  void _onInputChanged() {
    final has = _input.text.trim().isNotEmpty;
    if (has != _hasText && mounted) setState(() => _hasText = has);
  }

  String get _titleName => _displayName ?? widget.chat.name;

  Future<void> _loadDisplayName() async {
    if (_isNote) return;
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(
      '${ChatScreen.displayNameKeyPrefix}${widget.chat.username}',
    );
    if (saved != null && saved.isNotEmpty && mounted) {
      setState(() => _displayName = saved);
    }
    // No local override: fall back to the contact's server display
    // name so a rename they made shows here too.
    if ((saved == null || saved.isEmpty) && !_isNote && !_isGroup) {
      try {
        final data = await ApiClient().getProfile(widget.chat.username);
        final remote = data['display_name'] as String?;
        if (remote != null && remote.trim().isNotEmpty && mounted) {
          setState(() => _displayName = remote);
        }
      } catch (_) {}
    }
  }

  /// Rename this chat's display name (local only). Tap the name in
  /// the top bar, or use the menu. Reset restores the username.
  Future<void> _editDisplayName() async {
    if (_isNote) return;
    final ctrl = TextEditingController(text: _titleName);
    final result = await showDialog<String?>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Display name'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 32,
          decoration: InputDecoration(
            hintText: widget.chat.username,
            helperText:
                'Only on this phone — @${widget.chat.username} stays the same.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, ''),
            child: const Text('Reset'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (result == null || !mounted) return;
    final prefs = await SharedPreferences.getInstance();
    final key = '${ChatScreen.displayNameKeyPrefix}${widget.chat.username}';
    if (result.isEmpty) {
      await prefs.remove(key);
      setState(() => _displayName = null);
    } else {
      await prefs.setString(key, result);
      setState(() => _displayName = result);
    }
  }

  String get _disappearingLabel {
    if (_disappearingSecs <= 0) return 'Off';
    final s = _disappearingSecs;
    if (s < 60) return '$s second${s == 1 ? '' : 's'}';
    if (s < 3600) {
      final m = s ~/ 60;
      return '$m minute${m == 1 ? '' : 's'}';
    }
    if (s < 86400) {
      final h = s ~/ 3600;
      return '$h hour${h == 1 ? '' : 's'}';
    }
    final d = s ~/ 86400;
    return '$d day${d == 1 ? '' : 's'}';
  }

  Future<void> _loadDisappearing() async {
    final prefs = await SharedPreferences.getInstance();
    final secs = prefs.getInt('chat_disappearing_secs_${widget.chat.id}') ?? 0;
    if (!mounted) return;
    setState(() => _disappearingSecs = secs);
    _pruneDisappearing();
  }

  Future<void> _saveDisappearing(int secs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('chat_disappearing_secs_${widget.chat.id}', secs);
  }

  /// Delete messages older than the timer, and arm a timer for the rest.
  void _pruneDisappearing() {
    if (_disappearingSecs <= 0) return;
    final cutoff = DateTime.now().subtract(
      Duration(seconds: _disappearingSecs),
    );
    final expired = _messages
        .where((m) => m.kind != MessageKind.system && m.time.isBefore(cutoff))
        .toList();
    if (expired.isNotEmpty) {
      setState(() => _messages.removeWhere((m) => expired.contains(m)));
      _persist();
    }
    for (final m in List.of(_messages)) {
      _scheduleDisappearing(m);
    }
  }

  void _scheduleDisappearing(ChatMessage m) {
    _disappearingTimers.remove(m.id)?.cancel();
    if (_disappearingSecs <= 0 || m.kind == MessageKind.system) return;
    final deleteAt = m.time.add(Duration(seconds: _disappearingSecs));
    final delay = deleteAt.difference(DateTime.now());
    if (delay <= Duration.zero) {
      _removeMessage(m.id);
      return;
    }
    _disappearingTimers[m.id] = Timer(delay, () => _removeMessage(m.id));
  }

  void _removeMessage(String id) {
    _disappearingTimers.remove(id)?.cancel();
    if (!mounted) return;
    final i = _messages.indexWhere((m) => m.id == id);
    if (i < 0) return;
    setState(() => _messages.removeAt(i));
    _persist();
  }

  Future<void> _loadRequestState() async {
    final store = FriendRequestStore.instance;
    await store.load();
    if (!mounted) return;
    setState(() {
      _outgoingPending =
          store.isOutgoingPending(widget.chat.username) &&
          !store.isAccepted(widget.chat.username);
      _incomingRequest = store.hasIncoming(widget.chat.username);
    });
  }

  static const _legacyNotesKey = 'note_to_self_v1';

  /// Load persisted history; migrate saved Note-to-self notes
  /// (text-only) once, if the new store is empty.
  Future<void> _loadPersisted() async {
    final loaded = await ChatStore.instance.load(widget.chat.id);
    final total = await ChatStore.instance.count(widget.chat.id);
    if (loaded.isNotEmpty) {
      if (mounted) {
        setState(() {
          _messages = loaded;
          _totalCount = total;
        });
      }
      _pruneDisappearing();
      _scrollToBottom();
      return;
    }
    if (!_isNote) return;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_legacyNotesKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final list = jsonDecode(raw) as List;
      final notes = list.map((e) {
        final m = e as Map<String, dynamic>;
        return ChatMessage(
          id: 'n${m['time']}',
          chatId: widget.chat.id,
          text: m['text'] as String? ?? '',
          isMine: true,
          time: DateTime.tryParse(m['time'] as String? ?? '') ?? DateTime.now(),
        );
      }).toList();
      if (mounted) setState(() => _messages = notes);
      await ChatStore.instance.save(widget.chat.id, notes);
    } catch (_) {}
  }

  /// Prepend the next older page of history (pagination). Keeps
  /// the scroll position roughly where it was (top-anchored load).
  Future<void> _loadEarlier() async {
    if (_loadingEarlier || _messages.isEmpty) return;
    if (_messages.length >= _totalCount) return;
    setState(() => _loadingEarlier = true);
    final older = await ChatStore.instance.loadPage(
      widget.chat.id,
      _messages.first.time,
    );
    if (!mounted) return;
    setState(() {
      _messages = [...older, ..._messages];
      _loadingEarlier = false;
    });
  }

  /// Apply a delivery status to the message with this id (or
  /// clientMsgId). Never downgrades a tick.
  void _applyStatus(String id, MessageStatus status) {
    final i = _messages.indexWhere((m) => m.id == id || m.clientMsgId == id);
    if (i < 0) return;
    setState(() {
      final m = _messages[i];
      if (status.index > m.status.index) {
        m.status = status;
        m.isSending = status == MessageStatus.pending;
        m.isRead = status == MessageStatus.read;
      }
    });
    _persist();
  }

  /// This chat is open, so an incoming message is seen at once:
  /// tell the sender it was read (real `read` receipt — the blue
  /// double tick / seen avatar on their side). Once per message.
  void _markIncomingRead(ChatMessage m, String senderUsername) {
    if (m.isMine || senderUsername.isEmpty) return;
    if (_readSentFor.contains(m.id)) return;
    _readSentFor.add(m.id);
    _live?.sendRead(m.id, senderUsername);
  }

  Future<void> _persist() => ChatStore.instance.save(widget.chat.id, _messages);

  void _connectLive() {
    final auth = AuthService.instance;
    if (!auth.isLoggedIn || auth.token == null) return;
    final live = ChatService.instance;
    _live = live;
    live.connect(auth.token!, username: auth.username ?? '');
    _liveConnected = live.isConnected;
    _incomingSub = live.incoming.listen((msg) {
      if (!mounted) return;
      // Groups: only kind 'group' for THIS group id belongs here.
      if (_isGroup) {
        if (msg.kind != 'group' || msg.groupId != widget.chat.groupId) {
          return;
        }
        // Dedup: a reconnect can re-deliver a stored envelope.
        if (_messages.any((m) => m.id == msg.id)) return;
        final incoming = _messageFromLive(msg);
        setState(() => _messages.add(incoming));
        _markIncomingRead(incoming, msg.fromUsername);
        _scheduleDisappearing(incoming);
        _persist();
        _scrollToBottom();
        return;
      }
      // Only messages from THIS chat's user belong here (the shared
      // connection delivers everyone's messages to every listener).
      if (msg.fromUsername != widget.chat.username) return;
      // Missed call: the server stored this when the call signal
      // found this phone offline and delivered it on connect. A
      // system row in the chat — NOT a friend request, and never
      // swallowed by the request check below.
      if (msg.kind == 'missed-call') {
        if (_messages.any((m) => m.id == msg.id)) return;
        final label = msg.text.isNotEmpty
            ? msg.text
            : 'Missed voice call';
        setState(() {
          _messages.add(
            ChatMessage(
              id: msg.id.isEmpty
                  ? 'missed${DateTime.now().millisecondsSinceEpoch}'
                  : msg.id,
              chatId: widget.chat.id,
              text: label,
              isMine: false,
              time: msg.time,
              kind: MessageKind.system,
            ),
          );
        });
        _persist();
        _scrollToBottom();
        return;
      }
      if (msg.kind == 'accept') {
        FriendRequestStore.instance.markAccepted(widget.chat.username);
        setState(() {
          _outgoingPending = false;
          _messages.add(
            ChatMessage(
              id: 'sys${_messages.length}',
              chatId: widget.chat.id,
              text: '@${widget.chat.username} accepted your request',
              isMine: false,
              time: DateTime.now(),
              kind: MessageKind.system,
            ),
          );
        });
        _persist();
        return;
      }
      // A message from someone who has not accepted (and whom I have
      // not accepted) is a request, not a chat message.
      final store = FriendRequestStore.instance;
      if (!store.isAccepted(widget.chat.username) &&
          !store.isOutgoingPending(widget.chat.username)) {
        store.addIncoming(widget.chat.username, msg.text, msg.time);
        setState(() => _incomingRequest = true);
        return;
      }
      final incoming = _messageFromLive(msg);
      // Dedup: a reconnect can re-deliver a stored envelope.
      if (_messages.any((m) => m.id == incoming.id)) return;
      setState(() => _messages.add(incoming));
      _markIncomingRead(incoming, msg.fromUsername);
      _scheduleDisappearing(incoming);
      _persist();
      _scrollToBottom();
      if (msg.mediaId != null) _downloadIncoming(incoming);
    });
    _ackSub = live.acked.listen((id) {
      if (!mounted) return;
      _applyStatus(id, MessageStatus.sent);
    });
    // Real delivered / read receipts — the ONLY thing that moves a
    // tick past "sent". Never a timer, never a guess.
    _receiptSub = live.receipts.listen((receipt) {
      if (!mounted) return;
      final status = receipt.kind == 'read'
          ? MessageStatus.read
          : MessageStatus.delivered;
      final i = _messages.indexWhere(
        (m) =>
            m.id == receipt.clientMsgId || m.clientMsgId == receipt.clientMsgId,
      );
      if (i < 0) return;
      setState(() {
        final m = _messages[i];
        // Never downgrade: read > delivered > sent > pending.
        if (status.index > m.status.index) {
          m.status = status;
          m.isSending = false;
          m.isRead = status == MessageStatus.read;
        }
        if (receipt.kind == 'read' && receipt.byUsername.isNotEmpty) {
          if (!m.readBy.contains(receipt.byUsername)) {
            m.readBy.add(receipt.byUsername);
          }
          if (receipt.readBy.isNotEmpty) {
            for (final u in receipt.readBy) {
              if (!m.readBy.contains(u)) m.readBy.add(u);
            }
          }
        }
      });
      _persist();
    });
    _typingSub = live.typingFrom.listen((_) {
      if (!mounted) return;
      setState(() => _typing = true);
      Future.delayed(const Duration(seconds: 3), () {
        if (mounted) setState(() => _typing = false);
      });
    });
    live.connected.addListener(() {
      if (mounted) setState(() => _liveConnected = live.isConnected);
    });
  }

  MessageKind _kindFromMedia(String? mediaKind) {
    switch (mediaKind) {
      case 'image':
        return MessageKind.image;
      case 'video':
        return MessageKind.video;
      case 'voice':
        return MessageKind.voice;
      case 'document':
        return MessageKind.document;
      case 'drawing':
        return MessageKind.drawing;
      case 'sticker':
        return MessageKind.sticker;
      default:
        return MessageKind.text;
    }
  }

  ChatMessage _messageFromLive(LiveMessage msg) {
    return ChatMessage(
      id: msg.id.isEmpty
          ? 'live${DateTime.now().millisecondsSinceEpoch}'
          : msg.id,
      chatId: widget.chat.id,
      // Group messages show who sent them, in the bubble.
      text: msg.kind == 'group' && msg.fromUsername.isNotEmpty
          ? '@${msg.fromUsername}: ${msg.text}'
          : msg.text,
      isMine: false,
      time: msg.time,
      kind: msg.mediaKind == 'sticker'
          ? MessageKind.sticker
          : msg.mediaId == null
          ? MessageKind.text
          : _kindFromMedia(msg.mediaKind),
      fileName: msg.fileName,
      mediaId: msg.mediaId,
      mediaKind: msg.mediaKind,
      viewOnce: msg.viewOnce,
      waveform: msg.waveform,
    );
  }

  /// Download a received media file once from the server and save it
  /// into the app documents dir, then attach it to the message.
  Future<void> _downloadIncoming(ChatMessage m) async {
    final token = AuthService.instance.token;
    if (token == null || m.mediaId == null) return;
    try {
      final bytes = await ApiClient().downloadMedia(token, m.mediaId!);
      final dir = await getApplicationDocumentsDirectory();
      final mediaDir = Directory('${dir.path}/media');
      await mediaDir.create(recursive: true);
      final ext = switch (m.mediaKind) {
        'image' => 'jpg',
        'video' => 'mp4',
        'voice' => 'm4a',
        'document' =>
          (m.fileName ?? 'file').contains('.')
              ? (m.fileName!.split('.').last)
              : 'bin',
        _ => 'bin',
      };
      final path =
          '${mediaDir.path}/in_${m.id.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')}.$ext';
      await File(path).writeAsBytes(bytes);
      if (!mounted) return;
      _replaceMessage(
        m.id,
        ChatMessage(
          id: m.id,
          chatId: m.chatId,
          text: m.text,
          isMine: m.isMine,
          time: m.time,
          kind: m.kind,
          filePath: path,
          fileName: m.fileName,
          fileSizeBytes: bytes.length,
          mediaId: m.mediaId,
          mediaKind: m.mediaKind,
          // Preserve these — dropping them here used to reset a
          // downloaded voice to 0:00 and strip view-once/waveform.
          durationSec: m.durationSec,
          status: m.status,
          clientMsgId: m.clientMsgId,
          viewOnce: m.viewOnce,
          viewOnceOpened: m.viewOnceOpened,
          waveform: m.waveform,
        ),
      );
    } catch (_) {
      // Download failed (e.g. offline) — the bubble shows a
      // "Tap to download" retry button instead of crashing.
      if (mounted) setState(() {});
    }
  }

  void _replaceMessage(String id, ChatMessage replacement) {
    final i = _messages.indexWhere((m) => m.id == id);
    if (i < 0) return;
    setState(() => _messages[i] = replacement);
    _persist();
  }

  @override
  void dispose() {
    _incomingSub?.cancel();
    _ackSub?.cancel();
    _receiptSub?.cancel();
    _typingSub?.cancel();
    // Do NOT dispose _live: ChatService is a shared singleton — the
    // Home screen still needs the connection after this screen pops.
    for (final t in _disappearingTimers.values) {
      t.cancel();
    }
    _disappearingTimers.clear();
    _input.removeListener(_onInputChanged);
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _acceptRequest() async {
    await FriendRequestStore.instance.accept(widget.chat.username);
    _live?.sendSystem(toUsername: widget.chat.username, kind: 'accept');
    if (mounted) setState(() => _incomingRequest = false);
  }

  Future<void> _declineRequest() async {
    await FriendRequestStore.instance.decline(widget.chat.username);
    if (mounted) Navigator.pop(context);
  }

  void _comingSoon(String feature) {
    showInfoSnack(context, '$feature — coming soon.');
  }

  /// 1-1 call to the person in this chat. Groups and notes have no
  /// call yet — the buttons keep saying so there.
  Future<void> _startCall(bool isVideo) async {
    if (_isGroup || _isNote) {
      _comingSoon(isVideo ? 'Video calls' : 'Voice calls');
      return;
    }
    final ok = await CallService.instance.startCall(
      peerUsername: widget.chat.username,
      peerDisplayName: _titleName,
      isVideo: isVideo,
    );
    if (!ok) {
      if (mounted) {
        showInfoSnack(
          context,
          'Could not start the call. Check mic/camera permission.',
        );
      }
      return;
    }
    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CallScreen()),
    );
  }

  /// Open this person's profile (same page as tapping the avatar
  /// or the name in the title). Groups and notes have no profile.
  void _openProfile() {
    if (_isGroup || _isNote) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ProfileScreen(username: widget.chat.username),
      ),
    );
  }

  Future<void> _send({bool schedule = false, DateTime? when}) async {
    final text = _input.text.trim();
    if (text.isEmpty) return;
    if (schedule) {
      // Scheduled send is local-only — the server has no
      // scheduled-send endpoint yet; it stays pending on this phone.
      setState(() {
        _messages.add(
          ChatMessage(
            id: 'm${_messages.length + 1}',
            chatId: widget.chat.id,
            text: text,
            isMine: true,
            time: DateTime.now(),
            replyTo: _replying?.text,
            isScheduled: true,
            scheduledFor: when,
          ),
        );
        _input.clear();
        _replying = null;
      });
      _scheduleDisappearing(_messages.last);
      _persist();
      _scrollToBottom();
      return;
    }
    // Note to self: local only, saved on this phone, never sent.
    if (_isNote) {
      setState(() {
        _messages.add(
          ChatMessage(
            id: 'n${DateTime.now().millisecondsSinceEpoch}',
            chatId: widget.chat.id,
            text: text,
            isMine: true,
            time: DateTime.now(),
          ),
        );
        _input.clear();
      });
      _scheduleDisappearing(_messages.last);
      _persist();
      _scrollToBottom();
      return;
    }
    // Groups: text goes to the server, which fans it out to every
    // other member (live over their socket, or stored for delivery).
    if (_isGroup) {
      final token = AuthService.instance.token;
      if (token != null && widget.chat.groupId != null) {
        try {
          await ApiClient().sendGroupMessage(token, widget.chat.groupId!, text);
        } catch (_) {
          if (mounted) {
            showInfoSnack(
              context,
              'Could not send — saved on this phone only.',
            );
          }
        }
      }
      setState(() {
        _messages.add(
          ChatMessage(
            id: 'g${DateTime.now().millisecondsSinceEpoch}',
            chatId: widget.chat.id,
            text: text,
            isMine: true,
            time: DateTime.now(),
            replyTo: _replying?.text,
          ),
        );
        _input.clear();
        _replying = null;
      });
      _scheduleDisappearing(_messages.last);
      _persist();
      _scrollToBottom();
      return;
    }
    final store = FriendRequestStore.instance;
    // Replying to a request accepts it — the chat unlocks.
    if (_incomingRequest) {
      await _acceptRequest();
    }
    // First message to someone new is a REQUEST, not a free chat.
    final isRequest =
        !store.isAccepted(widget.chat.username) && !_incomingRequest;
    // send() ALWAYS returns a UUID id now: online it goes out at
    // once, offline it is queued in the SQLite outbox as Pending
    // and flushed in order on reconnect (ChatService). The bubble
    // shows immediately either way — never a lost message.
    final liveId = _live?.send(
      toUsername: widget.chat.username,
      text: text,
      kind: isRequest ? 'request' : 'message',
      chatId: widget.chat.id,
    );
    if (isRequest && liveId != null) {
      await store.markOutgoing(widget.chat.username);
    }
    setState(() {
      if (isRequest) _outgoingPending = true;
      _messages.add(
        ChatMessage(
          id: liveId ?? 'm${DateTime.now().millisecondsSinceEpoch}',
          chatId: widget.chat.id,
          text: text,
          isMine: true,
          time: DateTime.now(),
          replyTo: _replying?.text,
          // Pending until the server's `sent` / `queued` ack arrives
          // (or the outbox flushes it) — the tick is real, not assumed.
          isSending: true,
          status: MessageStatus.pending,
          clientMsgId: liveId,
        ),
      );
      _input.clear();
      _replying = null;
    });
    _scheduleDisappearing(_messages.last);
    _persist();
    if (!_liveConnected && mounted) {
      showInfoSnack(
        context,
        'Offline — message queued, it will send when you are back online.',
      );
    }
    _scrollToBottom();
  }

  // -- real attachments -------------------------------------------------

  Future<String> _copyToAppFiles(String sourcePath, String subdir) async {
    final dir = await getApplicationDocumentsDirectory();
    final targetDir = Directory('${dir.path}/$subdir');
    await targetDir.create(recursive: true);
    final base = sourcePath.split('/').last;
    final path =
        '${targetDir.path}/${DateTime.now().millisecondsSinceEpoch}_$base';
    await File(sourcePath).copy(path);
    return path;
  }

  /// Send a media message: saved locally + persisted, and for live
  /// chats uploaded to the server (POST /media/upload) with the
  /// media id carried in the chat envelope.
  Future<void> _sendMedia({
    required MessageKind kind,
    required String filePath,
    String? fileName,
    String caption = '',
    int durationSec = 0,
    bool viewOnce = false,
    List<double> waveform = const [],
  }) async {
    final bytes = await File(filePath).readAsBytes();
    final store = FriendRequestStore.instance;
    if (_incomingRequest) await _acceptRequest();
    final isRequest =
        !_isNote &&
        !store.isAccepted(widget.chat.username) &&
        !_incomingRequest;
    String? mediaId;
    String? liveId;
    final mediaKind = kind == MessageKind.drawing ? 'drawing' : kind.name;
    // Groups have no media endpoint yet — media stays on this phone.
    if (!_isNote && !_isGroup && _liveConnected) {
      final token = AuthService.instance.token;
      if (token != null) {
        setState(() => _uploadingMedia = true);
        try {
          final uploaded = await ApiClient().uploadMedia(
            token: token,
            kind: mediaKind,
            bytes: bytes,
          );
          mediaId = uploaded.$1;
          liveId = _live?.send(
            toUsername: widget.chat.username,
            text: caption,
            kind: isRequest ? 'request' : 'message',
            mediaId: mediaId,
            mediaKind: mediaKind,
            fileName: fileName,
            viewOnce: viewOnce,
            waveform: waveform,
          );
          if (isRequest && liveId != null) {
            await store.markOutgoing(widget.chat.username);
          }
        } catch (e) {
          if (mounted) {
            showInfoSnack(
              context,
              'Could not upload media — saved on this phone only.',
            );
          }
        } finally {
          if (mounted) setState(() => _uploadingMedia = false);
        }
      }
    }
    if (!mounted) return;
    setState(() {
      if (isRequest) _outgoingPending = true;
      _messages.add(
        ChatMessage(
          id: liveId ?? 'm${DateTime.now().millisecondsSinceEpoch}',
          chatId: widget.chat.id,
          text: caption,
          isMine: true,
          time: DateTime.now(),
          kind: kind,
          filePath: filePath,
          fileName: fileName,
          fileSizeBytes: bytes.length,
          mediaId: mediaId,
          mediaKind: mediaKind,
          durationSec: durationSec,
          viewOnce: viewOnce,
          waveform: waveform,
          // Pending until the server acks the envelope. An offline
          // media message NEVER shows as sent: it never left the
          // phone (upload needs a connection), so it stays pending
          // and the bubble tap retries the send (see
          // _retryMediaSend). Note to self and groups are
          // local-only by design and keep showing as sent.
          isSending: liveId != null || (!_isNote && !_isGroup),
          status: liveId != null || (!_isNote && !_isGroup)
              ? MessageStatus.pending
              : MessageStatus.sent,
          clientMsgId: liveId,
        ),
      );
    });
    _scheduleDisappearing(_messages.last);
    _persist();
    if (_isGroup) {
      showInfoSnack(
        context,
        'Saved on this phone — group media delivery is coming.',
      );
    }
    _scrollToBottom();
  }

  /// Retry sending a media message that never left the phone
  /// (upload failed / offline when it was first sent). Re-uploads
  /// the local file and sends a fresh envelope, then swaps the old
  /// bubble for the new one in place. Tap the pending bubble to
  /// retry — see _bubble.
  Future<void> _retryMediaSend(ChatMessage m) async {
    if (_isNote || _isGroup || m.filePath == null || !mounted) return;
    if (!_liveConnected || _live == null) {
      if (mounted) {
        showInfoSnack(
          context,
          'Still offline — try again when you are back online.',
        );
      }
      return;
    }
    final token = AuthService.instance.token;
    if (token == null) return;
    final file = File(m.filePath!);
    if (!await file.exists()) {
      if (mounted) {
        showInfoSnack(
          context,
          'That file is no longer on this phone.',
        );
      }
      return;
    }
    final mediaKind =
        m.mediaKind ??
        (m.kind == MessageKind.drawing ? 'drawing' : m.kind.name);
    try {
      final bytes = await file.readAsBytes();
      final uploaded = await ApiClient().uploadMedia(
        token: token,
        kind: mediaKind,
        bytes: bytes,
      );
      final store = FriendRequestStore.instance;
      final isRequest =
          !store.isAccepted(widget.chat.username) && !_incomingRequest;
      final liveId = _live!.send(
        toUsername: widget.chat.username,
        text: m.text,
        kind: isRequest ? 'request' : 'message',
        mediaId: uploaded.$1,
        mediaKind: mediaKind,
        fileName: m.fileName,
        viewOnce: m.viewOnce,
        waveform: m.waveform,
      );
      if (isRequest) await store.markOutgoing(widget.chat.username);
      if (!mounted) return;
      _replaceMessage(
        m.id,
        ChatMessage(
          id: liveId,
          chatId: m.chatId,
          text: m.text,
          isMine: true,
          time: m.time,
          kind: m.kind,
          filePath: m.filePath,
          fileName: m.fileName,
          fileSizeBytes: m.fileSizeBytes,
          mediaId: uploaded.$1,
          mediaKind: mediaKind,
          durationSec: m.durationSec,
          viewOnce: m.viewOnce,
          waveform: m.waveform,
          isSending: true,
          status: MessageStatus.pending,
          clientMsgId: liveId,
        ),
      );
    } catch (_) {
      if (mounted) {
        showInfoSnack(
          context,
          'Could not send media — tap the message to try again.',
        );
      }
    }
  }

  Future<void> _pickPhoto(ImageSource source) async {
    final picked = await ImagePicker().pickImage(source: source);
    if (picked == null || !mounted) return;
    final path = await _copyToAppFiles(picked.path, 'media');
    if (!mounted) return;
    final caption = await Navigator.push<String?>(
      context,
      MaterialPageRoute(builder: (_) => PhotoEditorScreen(imagePath: path)),
    );
    if (caption == null || !mounted) return;
    await _sendMedia(
      kind: MessageKind.image,
      filePath: path,
      fileName: picked.name,
      caption: caption,
    );
  }

  Future<void> _pickVideo() async {
    final picked = await ImagePicker().pickVideo(source: ImageSource.gallery);
    if (picked == null || !mounted) return;
    final path = await _copyToAppFiles(picked.path, 'media');
    if (!mounted) return;
    await _sendMedia(
      kind: MessageKind.video,
      filePath: path,
      fileName: picked.name,
    );
  }

  Future<void> _pickDocument() async {
    // file_picker 13: FilePicker.platform no longer exists —
    // pickFile() is now a static call on FilePicker itself and
    // returns a single PlatformFile? directly.
    final picked = await FilePicker.pickFile();
    if (picked == null || picked.path == null || !mounted) return;
    final path = await _copyToAppFiles(picked.path!, 'media');
    if (!mounted) return;
    await _sendMedia(
      kind: MessageKind.document,
      filePath: path,
      fileName: picked.name,
    );
  }

  Future<void> _openDrawing() async {
    final path = await Navigator.push<String?>(
      context,
      MaterialPageRoute(builder: (_) => const DrawingScreen()),
    );
    if (path == null || !mounted) return;
    await _sendMedia(
      kind: MessageKind.drawing,
      filePath: path,
      fileName: path.split('/').last,
    );
  }

  Future<void> _sendVoice(
    String filePath,
    int seconds, {
    bool viewOnce = false,
    List<double> waveform = const [],
  }) async {
    await _sendMedia(
      kind: MessageKind.voice,
      filePath: filePath,
      fileName: filePath.split('/').last,
      durationSec: seconds,
      viewOnce: viewOnce,
      waveform: waveform,
    );
  }

  /// A view-once voice that was played fully once: delete the file
  /// and replace the bubble with "Opened". The opened state is
  /// persisted, so leaving the chat and coming back does not revive
  /// it. (My own sent view-once voices stay playable — only the
  /// receiver's copy is one-play.)
  Future<void> _markViewOnceOpened(ChatMessage m) async {
    final path = m.filePath;
    if (path != null) {
      try {
        await File(path).delete();
      } catch (_) {}
    }
    if (!mounted) return;
    _replaceMessage(
      m.id,
      ChatMessage(
        id: m.id,
        chatId: m.chatId,
        text: m.text,
        isMine: m.isMine,
        time: m.time,
        kind: m.kind,
        edited: m.edited,
        isRead: m.isRead,
        status: m.status,
        clientMsgId: m.clientMsgId,
        fileName: m.fileName,
        mediaId: m.mediaId,
        mediaKind: m.mediaKind,
        durationSec: m.durationSec,
        viewOnce: true,
        viewOnceOpened: true,
        waveform: m.waveform,
      ),
    );
  }

  void _onTyping() {
    if (!_liveConnected) return;
    final now = DateTime.now();
    if (_lastTypingSent != null &&
        now.difference(_lastTypingSent!).inSeconds < 3)
      return;
    _lastTypingSent = now;
    _live?.sendTyping(widget.chat.username);
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _pickSchedule() async {
    final date = await showDatePicker(
      context: context,
      initialDate: DateTime.now(),
      firstDate: DateTime.now(),
      lastDate: DateTime.now().add(const Duration(days: 30)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.now(),
    );
    if (time == null || !mounted) return;
    final when = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );
    if (_input.text.trim().isEmpty) {
      showInfoSnack(context, 'Write the message first, then schedule it.');
      return;
    }
    _send(schedule: true, when: when);
    showInfoSnack(
      context,
      'Scheduled for ${TimeFormat.clockLabel(when)}. It stays pending on this phone until then.',
    );
  }

  void _showMessageMenu(ChatMessage m) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.emoji_emotions_rounded),
              title: const Text('React'),
              onTap: () {
                Navigator.pop(ctx);
                _showReact(m);
              },
            ),
            ListTile(
              leading: const Icon(Icons.forward_rounded),
              title: const Text('Forward'),
              onTap: () {
                Navigator.pop(ctx);
                _forwardMessage(m);
              },
            ),
            ListTile(
              leading: const Icon(Icons.reply_rounded),
              title: const Text('Reply'),
              onTap: () {
                Navigator.pop(ctx);
                setState(() => _replying = m);
              },
            ),
            ListTile(
              leading: const Icon(Icons.edit_rounded),
              title: const Text('Edit (within 48 hours)'),
              onTap: () {
                Navigator.pop(ctx);
                _editMessage(m);
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_rounded),
              title: const Text('Unsend for everyone (within 24 hours)'),
              onTap: () {
                Navigator.pop(ctx);
                setState(() => m.text = 'This message was deleted');
                _persist();
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline_rounded),
              title: const Text('Delete for me'),
              onTap: () {
                Navigator.pop(ctx);
                setState(() => _messages.remove(m));
                _persist();
              },
            ),
            if (m.isSending)
              ListTile(
                leading: const Icon(Icons.cancel_rounded),
                title: const Text('Cancel sending'),
                onTap: () {
                  Navigator.pop(ctx);
                  setState(() => _messages.remove(m));
                  _persist();
                },
              ),
          ],
        ),
      ),
    );
  }

  void _editMessage(ChatMessage m) {
    final ctrl = TextEditingController(text: m.text);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Edit message'),
        content: TextField(controller: ctrl, autofocus: true, maxLines: 4),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              setState(() {
                m.text = ctrl.text;
                m.edited = true;
              });
              _persist();
              Navigator.pop(ctx);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  void _showReact(ChatMessage m) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.all(20),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: ['❤️', '👍', '😂', '😮', '😢', '🙏']
                .map(
                  (e) => GestureDetector(
                    onTap: () {
                      // Tap again to remove your reaction.
                      setState(() {
                        if (m.reactions.contains(e)) {
                          m.reactions.remove(e);
                        } else {
                          m.reactions.add(e);
                        }
                      });
                      _persist();
                      Navigator.pop(ctx);
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(e, style: const TextStyle(fontSize: 32)),
                    ),
                  ),
                )
                .toList(),
          ),
        ),
      ),
    );
  }

  /// Forward this message to another chat. The copy is really sent
  /// (live socket / offline outbox, same as a normal message) and
  /// saved in that chat's local history, so it is there when that
  /// chat is opened. Stickers forward as stickers.
  Future<void> _forwardMessage(ChatMessage m) async {
    await FriendRequestStore.instance.load();
    final targets = <(String, String)>[
      ('Note to self', 'note-to-self'),
      for (final u in FriendRequestStore.instance.accepted) ('@$u', 'live-$u'),
      for (final u in FriendRequestStore.instance.outgoingPending)
        if (!FriendRequestStore.instance.accepted.contains(u))
          ('@$u', 'live-$u'),
    ];
    if (!mounted) return;
    final picked = await showDialog<String?>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Forward to'),
        children: [
          for (final (name, id) in targets)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, id),
              child: Text(name),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    final isSticker = m.kind == MessageKind.sticker;
    final isMedia = m.kind == MessageKind.image ||
        m.kind == MessageKind.video ||
        m.kind == MessageKind.document ||
        m.kind == MessageKind.drawing ||
        m.kind == MessageKind.voice;
    final mediaKind = m.kind == MessageKind.drawing
        ? 'drawing'
        : (isMedia ? m.kind.name : null);
    final fwd = ChatMessage(
      id: 'm${DateTime.now().millisecondsSinceEpoch}',
      chatId: picked,
      text: m.text,
      isMine: true,
      time: DateTime.now(),
      kind: isSticker
          ? MessageKind.sticker
          : (isMedia ? m.kind : MessageKind.text),
      filePath: isMedia ? m.filePath : null,
      fileName: isMedia ? m.fileName : null,
      fileSizeBytes: isMedia ? m.fileSizeBytes : 0,
      mediaId: isMedia ? m.mediaId : null,
      mediaKind: mediaKind,
      durationSec: isMedia ? m.durationSec : 0,
      viewOnce: m.viewOnce,
      waveform: m.waveform,
      status: MessageStatus.pending,
      isSending: true,
    );
    if (picked == 'note-to-self') {
      await ChatStore.instance.upsert(picked, fwd);
    } else {
      final toUsername = picked.replaceFirst('live-', '');
      // Media forwards REALLY send the file: reuse the server
      // media id when there is one, else upload the local file
      // once and send the new id. No id and no file = text only.
      String? mediaId = isMedia ? m.mediaId : null;
      if (isMedia &&
          mediaId == null &&
          m.filePath != null &&
          await File(m.filePath!).exists()) {
        final token = AuthService.instance.token;
        if (token != null) {
          try {
            final bytes = await File(m.filePath!).readAsBytes();
            mediaId = (await ApiClient().uploadMedia(
              token: token,
              kind: mediaKind!,
              bytes: bytes,
            )).$1;
          } catch (_) {
            mediaId = null;
          }
        }
      }
      final liveId = _live?.send(
        toUsername: toUsername,
        text: m.text,
        kind: 'message',
        mediaId: mediaId,
        mediaKind: isSticker ? 'sticker' : mediaKind,
        fileName: isMedia ? m.fileName : null,
        chatId: picked,
        viewOnce: m.viewOnce,
        waveform: m.waveform,
      );
      await ChatStore.instance.upsert(
        picked,
        ChatMessage(
          id: liveId ?? fwd.id,
          chatId: picked,
          text: m.text,
          isMine: true,
          time: DateTime.now(),
          kind: fwd.kind,
          filePath: fwd.filePath,
          fileName: fwd.fileName,
          fileSizeBytes: fwd.fileSizeBytes,
          mediaId: mediaId,
          mediaKind: fwd.mediaKind,
          durationSec: fwd.durationSec,
          viewOnce: fwd.viewOnce,
          waveform: fwd.waveform,
          status: MessageStatus.pending,
          isSending: liveId != null,
          clientMsgId: liveId,
        ),
      );
    }
    if (mounted) showInfoSnack(context, 'Forwarded.');
  }

  static const _stickers = [
    '😀', '😂', '😍', '🥳', '😎', '🤗',
    '❤️', '🔥', '👍', '🙏', '🎉', '👋',
    '💪', '🌸', '⭐', '🎈', '🐱', '🚀',
  ];

  void _showStickerPicker() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: GridView.builder(
            shrinkWrap: true,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 6,
              crossAxisSpacing: 8,
              mainAxisSpacing: 8,
            ),
            itemCount: _stickers.length,
            itemBuilder: (context, i) => GestureDetector(
              onTap: () {
                Navigator.pop(ctx);
                _sendSticker(_stickers[i]);
              },
              child: Center(
                child: Text(
                  _stickers[i],
                  style: const TextStyle(fontSize: 36),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Send a sticker for real: a big-emoji message, saved locally
  /// and sent over the live socket (mediaKind 'sticker', no upload)
  /// so the other side also sees it large. Offline it queues in
  /// the outbox like any text message.
  Future<void> _sendSticker(String sticker) async {
    if (_isNote) {
      setState(() {
        _messages.add(
          ChatMessage(
            id: 'n${DateTime.now().millisecondsSinceEpoch}',
            chatId: widget.chat.id,
            text: sticker,
            isMine: true,
            time: DateTime.now(),
            kind: MessageKind.sticker,
          ),
        );
      });
      _scheduleDisappearing(_messages.last);
      _persist();
      _scrollToBottom();
      return;
    }
    if (_isGroup) {
      final token = AuthService.instance.token;
      if (token != null && widget.chat.groupId != null) {
        try {
          await ApiClient().sendGroupMessage(
            token,
            widget.chat.groupId!,
            sticker,
          );
        } catch (_) {}
      }
      setState(() {
        _messages.add(
          ChatMessage(
            id: 'g${DateTime.now().millisecondsSinceEpoch}',
            chatId: widget.chat.id,
            text: sticker,
            isMine: true,
            time: DateTime.now(),
            kind: MessageKind.sticker,
          ),
        );
      });
      _scheduleDisappearing(_messages.last);
      _persist();
      _scrollToBottom();
      return;
    }
    final store = FriendRequestStore.instance;
    if (_incomingRequest) await _acceptRequest();
    final isRequest =
        !store.isAccepted(widget.chat.username) && !_incomingRequest;
    final liveId = _live?.send(
      toUsername: widget.chat.username,
      text: sticker,
      kind: isRequest ? 'request' : 'message',
      mediaKind: 'sticker',
      chatId: widget.chat.id,
    );
    if (isRequest && liveId != null) {
      await store.markOutgoing(widget.chat.username);
    }
    setState(() {
      if (isRequest) _outgoingPending = true;
      _messages.add(
        ChatMessage(
          id: liveId ?? 'm${DateTime.now().millisecondsSinceEpoch}',
          chatId: widget.chat.id,
          text: sticker,
          isMine: true,
          time: DateTime.now(),
          kind: MessageKind.sticker,
          isSending: true,
          status: MessageStatus.pending,
          clientMsgId: liveId,
        ),
      );
    });
    _scheduleDisappearing(_messages.last);
    _persist();
    _scrollToBottom();
  }

  void _showAttachments() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_rounded),
              title: const Text('Photo'),
              onTap: () {
                Navigator.pop(ctx);
                _pickPhoto(ImageSource.gallery);
              },
            ),
            ListTile(
              leading: const Icon(Icons.camera_alt_rounded),
              title: const Text('Camera'),
              onTap: () {
                Navigator.pop(ctx);
                _pickPhoto(ImageSource.camera);
              },
            ),
            ListTile(
              leading: const Icon(Icons.videocam_rounded),
              title: const Text('Video'),
              onTap: () {
                Navigator.pop(ctx);
                _pickVideo();
              },
            ),
            ListTile(
              leading: const Icon(Icons.brush_rounded),
              title: const Text('Drawing'),
              onTap: () {
                Navigator.pop(ctx);
                _openDrawing();
              },
            ),
            ListTile(
              leading: const Icon(Icons.insert_drive_file_rounded),
              title: const Text('Document'),
              onTap: () {
                Navigator.pop(ctx);
                _pickDocument();
              },
            ),
            ListTile(
              leading: const Icon(Icons.emoji_emotions_rounded),
              title: const Text('Sticker'),
              onTap: () {
                Navigator.pop(ctx);
                _showStickerPicker();
              },
            ),
          ],
        ),
      ),
    );
  }

  /// Disappearing timer: presets + any custom duration (number +
  /// unit). Messages are really deleted from this phone when the
  /// timer runs out — counted from when the message was sent/received.
  void _showDisappearing() async {
    const options = <String, int>{
      'Off': 0,
      '5 seconds': 5,
      '30 seconds': 30,
      '1 minute': 60,
      '5 minutes': 300,
      '1 hour': 3600,
      '8 hours': 8 * 3600,
      '1 day': 86400,
      '7 days': 7 * 86400,
    };
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Disappearing messages'),
        children: [
          ...options.entries.map(
            (e) => SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, e.value),
              child: Text(e.key),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, -1),
            child: const Text('Custom time…'),
          ),
        ],
      ),
    );
    if (picked == null) return;
    var secs = picked;
    if (secs < 0) {
      secs = await _pickCustomDuration() ?? -1;
      if (secs < 0) return;
    }
    await _saveDisappearing(secs);
    if (!mounted) return;
    setState(() {
      _disappearingSecs = secs;
      _messages.add(
        ChatMessage(
          id: 'sys${_messages.length}',
          chatId: widget.chat.id,
          text: 'Disappearing time changed to $_disappearingLabel',
          isMine: true,
          time: DateTime.now(),
          kind: MessageKind.system,
        ),
      );
    });
    _pruneDisappearing();
    _persist();
    showInfoSnack(
      context,
      'Messages disappear $_disappearingLabel after they are sent.',
    );
  }

  /// Custom duration: any number + Seconds / Minutes / Hours / Days.
  Future<int?> _pickCustomDuration() async {
    final ctrl = TextEditingController();
    var unit = 'Minutes';
    const units = ['Seconds', 'Minutes', 'Hours', 'Days'];
    final result = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Custom time'),
        content: StatefulBuilder(
          builder: (ctx, setDialogState) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(hintText: 'e.g. 10'),
              ),
              const SizedBox(height: 12),
              DropdownButton<String>(
                value: unit,
                isExpanded: true,
                items: units
                    .map((u) => DropdownMenuItem(value: u, child: Text(u)))
                    .toList(),
                onChanged: (v) => setDialogState(() => unit = v ?? 'Minutes'),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  _quickChip(ctx, '1 second', 1),
                  _quickChip(ctx, '1 minute', 60),
                  _quickChip(ctx, '10 minutes', 600),
                  _quickChip(ctx, '5 hours', 5 * 3600),
                  _quickChip(ctx, '10 hours', 10 * 3600),
                  _quickChip(ctx, '24 hours', 86400),
                  _quickChip(ctx, '15 days', 15 * 86400),
                  _quickChip(ctx, '30 days', 30 * 86400),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final n = int.tryParse(ctrl.text.trim());
              if (n == null || n <= 0) {
                Navigator.pop(ctx);
                return;
              }
              final mult = switch (unit) {
                'Seconds' => 1,
                'Hours' => 3600,
                'Days' => 86400,
                _ => 60,
              };
              Navigator.pop(ctx, n * mult);
            },
            child: const Text('Set'),
          ),
        ],
      ),
    );
    return result;
  }

  Widget _quickChip(BuildContext ctx, String label, int secs) =>
      ActionChip(label: Text(label), onPressed: () => Navigator.pop(ctx, secs));

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = chatScheme(context, _chatAccent);
    final bubbleMine = scheme.primary;
    final width = Responsive.widthOf(context);
    final narrow = width < 400;
    final narrowInput = width < 380;
    return Scaffold(
      // Signal dark chat background (#1B1B1B) in dark mode.
      backgroundColor: Theme.of(context).brightness == Brightness.dark
          ? const Color(0xFF1B1B1B)
          : null,
      appBar: AppBar(
        // Back button (48) + avatar (32/36) = 84 max. The old 72/88
        // was too narrow, so Flutter drew the red OVERFLOWED strip
        // over the avatar on small phones.
        leadingWidth: narrow ? 88 : 96,
        leading: Row(
          children: [
            const BackButton(),
            if (_isGroup)
              CircleAvatar(
                radius: narrow ? 16 : 18,
                backgroundColor: widget.chat.avatarColor,
                child: const Icon(Icons.group_rounded, color: Colors.white),
              )
            else
              GestureDetector(
                // Tap the avatar to visit this person's profile.
                // Notes have no username, groups have no profile.
                onTap: _isNote
                    ? null
                    : () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              ProfileScreen(username: widget.chat.username),
                        ),
                      ),
                child: UserAvatar(
                  name: _titleName,
                  color: widget.chat.avatarColor,
                  radius: narrow ? 16 : 18,
                  online: widget.chat.online,
                ),
              ),
          ],
        ),
        // Tap the name to visit this person's profile — the same
        // page as tapping the avatar. Groups have no profile, and
        // notes have no username, so the title is not tappable there.
        title: GestureDetector(
          onTap: (_isGroup || _isNote) ? null : _openProfile,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _titleName,
                style: const TextStyle(fontSize: 16),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              // 1-1 chats show ONLY the display name — the username
              // lives on the profile page, not under the title.
              if (_isNote || _isGroup)
                Text(
                  _isNote
                      ? 'Only on this phone'
                      : '${widget.chat.members.length} member${widget.chat.members.length == 1 ? '' : 's'}',
                  style: const TextStyle(fontSize: 12),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
            ],
          ),
        ),
        actions: [
          // Audio call sits next to video call, always visible.
          IconButton(
            icon: const Icon(Icons.call_rounded),
            tooltip: 'Audio call',
            onPressed: () => _startCall(false),
          ),
          IconButton(
            icon: const Icon(Icons.videocam_rounded),
            tooltip: 'Video call',
            onPressed: () => _startCall(true),
          ),
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'rename') _editDisplayName();
              if (v == 'disappearing') _showDisappearing();
              if (v == 'theme') _pickChatAccent();
            },
            itemBuilder: (_) => [
              if (!_isNote && !_isGroup)
                const PopupMenuItem(
                  value: 'rename',
                  child: Text('Rename display name'),
                ),
              const PopupMenuItem(
                value: 'disappearing',
                child: Text('Disappearing messages'),
              ),
              const PopupMenuItem(
                value: 'theme',
                child: Text('Chat accent colour'),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          // No warning banner here any more — the user asked for no
          // extra text at the top of every chat.
          // Friend-request banners (animated in/out).
          AnimatedSize(
            duration: const Duration(milliseconds: 250),
            child: FadeTransition(
              opacity: AlwaysStoppedAnimation(
                _outgoingPending || _incomingRequest ? 1.0 : 0.0,
              ),
              child: _outgoingPending
                  ? Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        vertical: 8,
                        horizontal: 12,
                      ),
                      color: Theme.of(
                        context,
                      ).colorScheme.surfaceContainerHighest,
                      child: const Text(
                        'Request sent — waiting for a reply',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12),
                      ),
                    )
                  : _incomingRequest
                  ? Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        vertical: 8,
                        horizontal: 12,
                      ),
                      color: Theme.of(
                        context,
                      ).colorScheme.surfaceContainerHighest,
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '@${widget.chat.username} wants to chat',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          FilledButton(
                            onPressed: _acceptRequest,
                            child: const Text('Accept'),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: _declineRequest,
                            child: const Text('Decline'),
                          ),
                        ],
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ),
          if (_uploadingMedia) const LinearProgressIndicator(),
          if (_disappearingSecs > 0)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
              color: scheme.primaryContainer,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.timer_rounded, size: 14),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      'Disappearing: $_disappearingLabel',
                      style: const TextStyle(fontSize: 12),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 800),
                child: _messages.isEmpty
                    ? EmptyState(
                        icon: Icons.chat_bubble_outline_rounded,
                        title: _isNote ? 'No notes yet' : 'No messages yet',
                        subtitle: _isNote
                            ? 'Write yourself a note — it stays on this phone.'
                            : 'Say hi to start the chat.',
                      )
                    : ListView.builder(
                        controller: _scroll,
                        padding: const EdgeInsets.all(12),
                        // +1 for "Load earlier messages" when older
                        // history exists in SQLite (pagination cap).
                        itemCount:
                            _messages.length +
                            (_typing ? 1 : 0) +
                            (_messages.length < _totalCount ? 1 : 0),
                        itemBuilder: (context, i) {
                          final hasEarlier = _messages.length < _totalCount;
                          if (hasEarlier && i == 0) {
                            return Center(
                              child: TextButton(
                                onPressed: _loadingEarlier
                                    ? null
                                    : _loadEarlier,
                                child: Text(
                                  _loadingEarlier
                                      ? 'Loading…'
                                      : 'Load earlier messages',
                                ),
                              ),
                            );
                          }
                          final mi = hasEarlier ? i - 1 : i;
                          if (_typing && mi == _messages.length) {
                            return const _TypingBubble();
                          }
                          return _bubble(_messages[mi], bubbleMine);
                        },
                      ),
              ),
            ),
          ),
          if (_replying != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Replying to: ${_replying!.text}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () => setState(() => _replying = null),
                  ),
                ],
              ),
            ),
          // Signal-style composer, compact height: one dark pill with
          // the text field + camera + mic inside, and a blue circle
          // button on the right — + when empty, send when typing.
          // (Long-press the send button to schedule a message.)
          SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 800),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    narrowInput ? 4 : 8,
                    2,
                    narrowInput ? 4 : 8,
                    6,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: Container(
                          decoration: BoxDecoration(
                            color:
                                Theme.of(context).brightness == Brightness.dark
                                ? const Color(0xFF262626)
                                : Theme.of(
                                    context,
                                  ).colorScheme.surfaceContainerHigh,
                            borderRadius: BorderRadius.circular(24),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              // While a voice recording runs, the
                              // Message field and the camera hide and
                              // the recording panel takes the FULL
                              // width (WhatsApp-style) — that is what
                              // fixes the old 14 px overflow, where
                              // the field + camera + panel + green
                              // send + blue + button all fought for
                              // the same row.
                              if (!_voiceRecording)
                                Expanded(
                                  child: TextField(
                                    controller: _input,
                                    minLines: 1,
                                    maxLines: 4,
                                    textCapitalization:
                                        TextCapitalization.sentences,
                                    decoration: const InputDecoration(
                                      hintText: 'Message',
                                      border: InputBorder.none,
                                      isDense: true,
                                      contentPadding: EdgeInsets.symmetric(
                                        horizontal: 16,
                                        vertical: 10,
                                      ),
                                    ),
                                    onChanged: (_) => _onTyping(),
                                    onSubmitted: (_) => _send(),
                                  ),
                                ),
                              if (!_voiceRecording)
                                IconButton(
                                  icon: const Icon(
                                    Icons.camera_alt_outlined,
                                    size: 22,
                                  ),
                                  tooltip: 'Take a photo',
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 40,
                                    minHeight: 40,
                                  ),
                                  onPressed: () =>
                                      _pickPhoto(ImageSource.camera),
                                ),
                              VoiceRecorderBar(
                                onSendVoice: (path, secs, viewOnce, waveform) =>
                                    _sendVoice(
                                      path,
                                      secs,
                                      viewOnce: viewOnce,
                                      waveform: waveform,
                                    ),
                                onRecordingChanged: (recording) {
                                  if (_voiceRecording != recording) {
                                    setState(
                                      () => _voiceRecording = recording,
                                    );
                                  }
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                      // The + / send button hides while recording —
                      // the green send circle inside the panel is the
                      // only send button then.
                      if (!_voiceRecording) ...[
                        const SizedBox(width: 8),
                        GestureDetector(
                          onLongPress: _hasText ? _pickSchedule : null,
                          child: Material(
                            color: Theme.of(context).colorScheme.primary,
                            shape: const CircleBorder(),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              onTap: _hasText
                                  ? () => _send()
                                  : _showAttachments,
                              child: SizedBox(
                                width: 44,
                                height: 44,
                                child: AnimatedSwitcher(
                                  duration: const Duration(milliseconds: 200),
                                  child: Icon(
                                    _hasText
                                        ? Icons.send_rounded
                                        : Icons.add_rounded,
                                    key: ValueKey(_hasText),
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onPrimary,
                                    size: 24,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _pickChatAccent() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text(
                'Chat accent — only on this phone, only for this chat',
              ),
            ),
            Wrap(
              spacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('Global'),
                  selected: _chatAccent == null,
                  onSelected: (_) {
                    setState(() => _chatAccent = null);
                    Navigator.pop(ctx);
                  },
                ),
                ...accentPresets.map(
                  (a) => ChoiceChip(
                    label: Text(a.name),
                    selected: _chatAccent == a.color,
                    onSelected: (_) {
                      setState(() => _chatAccent = a.color);
                      Navigator.pop(ctx);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }

  /// "Tap to download" for a received media message whose file has
  /// not arrived yet (e.g. the first download failed while offline).
  Widget _downloadButton(ChatMessage m) {
    return FilledButton.icon(
      onPressed: () => _downloadIncoming(m),
      icon: const Icon(Icons.download_rounded, size: 18),
      label: const Text('Tap to download'),
    );
  }

  Widget _bubble(ChatMessage m, Color bubbleMine) {
    if (m.kind == MessageKind.system) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: Responsive.bubbleMaxWidth(context),
            ),
            child: Chip(
              label: Text(
                m.text,
                style: const TextStyle(fontSize: 12),
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ),
      );
    }
    final align = m.isMine ? Alignment.centerRight : Alignment.centerLeft;
    // Signal colours: own bubble = accent blue, other side = dark grey
    // (#262626) in dark mode.
    // Stickers have no bubble — just the big emoji on the chat
    // background, like other messengers.
    final bg = m.kind == MessageKind.sticker
        ? Colors.transparent
        : m.isMine
        ? bubbleMine
        : Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF262626)
        : Theme.of(context).colorScheme.surfaceContainerHighest;
    final fg = m.isMine
        ? Theme.of(context).colorScheme.onPrimary
        : Theme.of(context).colorScheme.onSurface;
    final hasLocalFile = m.filePath != null && File(m.filePath!).existsSync();
    final showTimestamp = _expandedTimestamps.contains(m.id);
    return Column(
      crossAxisAlignment: m.isMine
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Align(
          alignment: align,
          child: GestureDetector(
            // Tap toggles the full timestamp under the bubble
            // (hidden by default); long-press = menu, double-tap =
            // react — those are untouched. EXCEPT: a pending media
            // message I sent never left the phone, so tapping it
            // retries the send instead of showing the timestamp.
            onTap: () {
              if (m.isMine &&
                  !_isGroup &&
                  m.status == MessageStatus.pending &&
                  m.mediaId == null &&
                  m.filePath != null &&
                  (m.kind == MessageKind.image ||
                      m.kind == MessageKind.video ||
                      m.kind == MessageKind.voice ||
                      m.kind == MessageKind.document ||
                      m.kind == MessageKind.drawing)) {
                unawaited(_retryMediaSend(m));
                return;
              }
              setState(() {
                if (showTimestamp) {
                  _expandedTimestamps.remove(m.id);
                } else {
                  _expandedTimestamps.add(m.id);
                }
              });
            },
            onLongPress: () => _showMessageMenu(m),
            onDoubleTap: () => _showReact(m),
            child: Container(
              constraints: BoxConstraints(
                maxWidth: Responsive.bubbleMaxWidth(context),
              ),
              margin: const EdgeInsets.symmetric(vertical: 4),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (m.replyTo != null)
                    Text(
                      '↩ ${m.replyTo!}',
                      style: TextStyle(
                        fontSize: 12,
                        color: fg.withOpacity(0.75),
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  if (m.isScheduled)
                    Chip(
                      label: Text(
                        'Scheduled · ${m.scheduledFor != null ? TimeFormat.clockLabel(m.scheduledFor!) : ''}',
                        style: const TextStyle(fontSize: 11),
                      ),
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                    ),
                  // --- real media preview ---
                  if (m.kind == MessageKind.image ||
                      m.kind == MessageKind.drawing)
                    hasLocalFile
                        ? GestureDetector(
                            onTap: () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => MediaViewerScreen(
                                  message: m,
                                  onForward: () => _forwardMessage(m),
                                ),
                              ),
                            ),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: Image.file(
                                File(m.filePath!),
                                height: Responsive.bubbleMediaHeight(context),
                                width: Responsive.bubbleMediaWidth(context),
                                fit: BoxFit.cover,
                              ),
                            ),
                          )
                        : m.mediaId != null
                        ? _downloadButton(m)
                        : const Icon(Icons.broken_image_rounded),
                  if (m.kind == MessageKind.video)
                    hasLocalFile
                        ? GestureDetector(
                            // Tap the video bubble to open it full
                            // screen (pause button + Save / Forward
                            // in the 3-dot menu there).
                            onTap: () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => MediaViewerScreen(
                                  message: m,
                                  onForward: () => _forwardMessage(m),
                                ),
                              ),
                            ),
                            child: _VideoBubble(path: m.filePath!),
                          )
                        : m.mediaId != null
                        ? _downloadButton(m)
                        : const Icon(Icons.broken_image_rounded),
                  if (m.kind == MessageKind.voice)
                    hasLocalFile || m.filePath == null && m.mediaId == null
                        ? VoiceBubble(
                            durationSec: m.durationSec,
                            isMine: m.isMine,
                            filePath: m.filePath,
                            viewOnce: m.viewOnce,
                            viewOnceOpened: m.viewOnceOpened,
                            waveform: m.waveform,
                            // Sender avatar on the left, WhatsApp-style.
                            avatarName: m.isMine
                                ? (AuthService.instance.username ?? '')
                                : widget.chat.name,
                            avatarColor: m.isMine
                                ? Theme.of(context).colorScheme.primary
                                : widget.chat.avatarColor,
                            avatarUrl: ApiClient().avatarUrl(
                              m.isMine
                                  ? (AuthService.instance.username ?? '')
                                  : widget.chat.username,
                            ),
                            // Received view-once voices: one full
                            // play uses them up (file deleted).
                            onViewOnceOpened: !m.isMine && m.viewOnce
                                ? () => _markViewOnceOpened(m)
                                : null,
                          )
                        : _downloadButton(m),
                  if (m.kind == MessageKind.document)
                    hasLocalFile
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.insert_drive_file_rounded,
                                size: 32,
                              ),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      m.fileName ?? 'Document',
                                      style: TextStyle(
                                        color: fg,
                                        fontWeight: FontWeight.w600,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    Text(
                                      _formatSize(m.fileSizeBytes),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: fg.withOpacity(0.7),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          )
                        : m.mediaId != null
                        ? _downloadButton(m)
                        : const Icon(Icons.insert_drive_file_rounded),
                  // Caption / text under the media (or the message itself).
                  // Emoji: verified rendering — the bubble sizes to its
                  // content (no fixed height, no clipping/overlap); the
                  // text runs at 15px so emoji glyphs sit on the same
                  // baseline as the words instead of overflowing them.
                  if (m.text.isNotEmpty && m.kind != MessageKind.voice)
                    Padding(
                      padding: EdgeInsets.only(
                        top: (m.kind == MessageKind.text) ? 0 : 6,
                      ),
                      child: Text(
                        m.text,
                        style: TextStyle(
                          color: fg,
                          fontSize: m.kind == MessageKind.sticker ? 56 : 15,
                        ),
                      ),
                    ),
                  // Voice bubbles show the WhatsApp footer: clock
                  // time + tick at the bottom-RIGHT, inside the
                  // bubble. Other bubbles keep the old footer (tick
                  // only, time hidden until tapped).
                  if (m.kind == MessageKind.voice)
                    Row(
                      mainAxisSize: MainAxisSize.max,
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        Text(
                          TimeFormat.clockLabel(m.time),
                          style: TextStyle(
                            fontSize: 11,
                            color: fg.withOpacity(0.7),
                          ),
                        ),
                        if (m.isMine) ...[
                          const SizedBox(width: 4),
                          _tickIcon(m, fg),
                        ],
                      ],
                    )
                  else
                    // Ticks are REAL only (see MessageStatus): pending =
                    // clock, sent = single tick (server ack), delivered =
                    // double tick, read = double tick in blue. The clock
                    // time itself is hidden until the bubble is tapped.
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (m.edited)
                          Text(
                            'Edited',
                            style: TextStyle(
                              fontSize: 11,
                              color: fg.withOpacity(0.7),
                            ),
                          ),
                        if (m.isMine) ...[
                          const SizedBox(width: 4),
                          _tickIcon(m, fg),
                        ],
                      ],
                    ),
                  // Full timestamp, shown only after a tap, with a
                  // subtle expand animation. Tap again to hide.
                  AnimatedSize(
                    duration: const Duration(milliseconds: 200),
                    alignment: Alignment.topCenter,
                    child: showTimestamp
                        ? Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              _fullTimestamp(m.time),
                              style: TextStyle(
                                fontSize: 11,
                                color: fg.withOpacity(0.7),
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                  if (m.reactions.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      // Reactions at 20px with line height so multi-emoji
                      // rows never overlap the bubble text above them.
                      child: Text(
                        m.reactions.join(' '),
                        style: const TextStyle(fontSize: 20, height: 1.2),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        // Seen: the reader's small profile pic under a read message
        // (1-1: the other person's pic; group: pics of everyone who
        // read it). Only on my own read messages.
        if (m.isMine && m.status == MessageStatus.read)
          Padding(
            padding: const EdgeInsets.only(top: 2, bottom: 2, right: 2),
            child: _readAvatars(m),
          ),
      ],
    );
  }

  /// Full timestamp for the tap-to-show row, e.g. "12 May 2026 · 21:00".
  String _fullTimestamp(DateTime t) {
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    return '${t.day} ${months[t.month - 1]} ${t.year} · '
        '${TimeFormat.clockLabel(t)}';
  }

  /// The tick icon for one of my messages. Driven ONLY by
  /// [MessageStatus] — the server ack / delivered / read frames.
  Widget _tickIcon(ChatMessage m, Color fg) {
    switch (m.status) {
      case MessageStatus.pending:
        return Icon(
          Icons.schedule_rounded,
          size: 14,
          color: fg.withOpacity(0.7),
        );
      case MessageStatus.sent:
        return Icon(Icons.done_rounded, size: 14, color: fg.withOpacity(0.7));
      case MessageStatus.delivered:
        return Icon(
          Icons.done_all_rounded,
          size: 14,
          color: fg.withOpacity(0.7),
        );
      case MessageStatus.read:
        // Blue double tick on the blue bubble: white reads as the
        // "seen" state, matching the old isRead rendering.
        return Icon(
          Icons.done_all_rounded,
          size: 14,
          color: Theme.of(context).colorScheme.onPrimary,
        );
    }
  }

  /// Small profile pics of the reader(s) under a read message.
  Widget _readAvatars(ChatMessage m) {
    final names = <String>[];
    if (_isGroup) {
      names.addAll(m.readBy);
    } else {
      names.add(_titleName);
    }
    if (names.isEmpty) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final name in names.take(5))
          Padding(
            padding: const EdgeInsets.only(left: 2),
            child: CircleAvatar(
              radius: 8,
              backgroundColor: widget.chat.avatarColor,
              child: Text(
                name.isNotEmpty ? name[0].toUpperCase() : '?',
                style: const TextStyle(fontSize: 9, color: Colors.white),
              ),
            ),
          ),
      ],
    );
  }
}

/// Inline video preview + play/pause (real file, video_player).
class _VideoBubble extends StatefulWidget {
  const _VideoBubble({required this.path});
  final String path;

  @override
  State<_VideoBubble> createState() => _VideoBubbleState();
}

class _VideoBubbleState extends State<_VideoBubble> {
  VideoPlayerController? _controller;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    final c = VideoPlayerController.file(File(widget.path));
    _controller = c;
    c
        .initialize()
        .then((_) {
          if (mounted) setState(() => _ready = true);
        })
        .catchError((_) {});
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready || _controller == null) {
      return Container(
        height: Responsive.bubbleMediaHeight(context),
        width: Responsive.bubbleMediaWidth(context),
        alignment: Alignment.center,
        child: const CircularProgressIndicator(),
      );
    }
    final c = _controller!;
    return GestureDetector(
      onTap: () {
        if (c.value.isPlaying) {
          c.pause();
        } else {
          c.play();
        }
        setState(() {});
      },
      child: Stack(
        alignment: Alignment.center,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: AspectRatio(
              aspectRatio: c.value.aspectRatio,
              child: VideoPlayer(c),
            ),
          ),
          if (!c.value.isPlaying)
            Container(
              decoration: BoxDecoration(
                color: Colors.black45,
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.play_arrow_rounded,
                size: 40,
                color: Colors.white,
              ),
            ),
        ],
      ),
    );
  }
}

/// Messenger-style typing indicator: three dots bouncing up and down
/// like waves inside a bubble, instead of the old "Typing…" chip.
/// The sender's app already sends a typing event (see _onTyping);
/// this is only the receiving side's animation.
class _TypingBubble extends StatefulWidget {
  const _TypingBubble();

  @override
  State<_TypingBubble> createState() => _TypingBubbleState();
}

class _TypingBubbleState extends State<_TypingBubble>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF262626)
        : scheme.surfaceContainerHighest;
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(16),
        ),
        child: AnimatedBuilder(
          animation: _ctrl,
          builder: (context, _) {
            return Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < 3; i++)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: Transform.translate(
                      offset: Offset(
                        0,
                        -4 *
                            math.sin(
                              (_ctrl.value * 2 * math.pi) + (i * 2.1),
                            ),
                      ),
                      child: Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: scheme.onSurfaceVariant,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}
