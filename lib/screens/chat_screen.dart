import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';

import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/avatar_cache.dart';
import '../services/black_hole_service.dart';
import '../services/call_service.dart';
import '../services/chat_pins.dart';
import '../services/group_meta.dart';
import '../services/photo_key_service.dart';
import '../services/share_service.dart';
import '../services/chat_service.dart';
import '../services/disappearing_timer.dart';
import '../services/e2ee_service.dart';
import '../services/chat_store.dart';
import '../services/friend_requests.dart';
import '../services/local_db.dart';
import '../services/media_compress.dart';
import '../services/media_convert.dart';
import '../services/media_downloader.dart';
import '../services/notification_service.dart';
import '../theme/app_theme.dart';
import '../utils/links.dart';
import '../utils/time_format.dart';
import '../models/models.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import '../widgets/voice_recorder.dart';
import 'avatar_viewer.dart';
import 'document_picker_screen.dart';
import 'drawing_screen.dart';
import 'calls_screen.dart';
import 'camera_screen.dart';
import 'image_viewer.dart';
import 'media_gallery_panel.dart';
import 'photo_editor_screen.dart';
import 'group_call_screen.dart';
import 'group_info_screen.dart';
import 'profile_screen.dart';
import 'share_screen.dart';

/// Chat screen. Messages are PERSISTED locally (ChatStore) — text,
/// media and voice survive leaving the chat and restarting the app.
/// Attachments are real: photos/videos/documents are picked from the
/// phone, copied into the app documents dir, previewed for real, and
/// (live chats) uploaded to the server media endpoint. Voice is
/// really recorded and played back. Calls / screen share are NOT
/// real yet — their buttons say "Coming soon", they never open a
/// fake call screen.
class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.chat, this.initialJumpMessageId});

  final ChatItem chat;

  /// Message to scroll to (and highlight) once history loads —
  /// used when the profile's Pinned-messages modal returns here
  /// from a profile opened outside this chat (v1.6.23).
  final String? initialJumpMessageId;

  /// Per-chat display-name override, stored locally in
  /// SharedPreferences as '<prefix><username>'. Only this phone sees
  /// it; the server username never changes.
  static const displayNameKeyPrefix = 'chat_display_name_';

  static MessageKind _kindFromMedia(String? mediaKind) {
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

  /// Build a ChatMessage from a live envelope. Static so Home can
  /// persist messages that arrive while this chat is NOT open, with
  /// exactly the same kind/media/waveform mapping as the open chat
  /// uses — one mapping, no drift between the two paths.
  static ChatMessage messageFromLive(LiveMessage msg, String chatId) {
    // Sticker by TEXT (v1.4.37): the group envelope never carried
    // media_kind (server 0.6.11 and older), so a group sticker
    // arrived as plain text and rendered as raw "sticker:...".
    // The ref in the text is the source of truth — a message whose
    // text IS a sticker ref is a sticker, whatever the envelope
    // said. (Server 0.6.12 now carries media_kind for groups too;
    // this stays as the safety net for old senders.)
    final stickerName = stickerNameFromRef(msg.text);
    return ChatMessage(
      id: msg.id.isEmpty
          ? 'live${DateTime.now().millisecondsSinceEpoch}'
          : msg.id,
      chatId: chatId,
      // Group messages show who sent them, in the bubble.
      text: msg.kind == 'group' && msg.fromUsername.isNotEmpty
          ? '@${msg.fromUsername}: ${msg.text}'
          : msg.text,
      isMine: false,
      time: msg.time,
      kind: stickerName != null
          ? MessageKind.sticker
          : msg.mediaKind == 'sticker'
          ? MessageKind.sticker
          : msg.mediaId == null
          ? MessageKind.text
          : _kindFromMedia(msg.mediaKind),
      fileName: msg.fileName,
      mediaId: msg.mediaId,
      mediaKind: stickerName != null ? 'sticker' : msg.mediaKind,
      viewOnce: msg.viewOnce,
      waveform: msg.waveform,
      durationSec: msg.durationSec,
      replyTo: msg.replyTo,
      replySenderName: msg.replySenderName,
      replySenderIsMine: msg.replySenderIsMine,
      replyKind: msg.replyKind,
      replyId: msg.replyId,
      // E2EE (v2.0.9/2.1.0): the bubble shows a lock for encrypted
      // messages, and the "couldn't decrypt" placeholder for
      // decryptFailed ones. The media key rides along so the
      // downloader can open an encrypted file.
      encrypted: msg.encrypted,
      decryptFailed: msg.decryptFailed,
      mediaKey: msg.mediaKey,
      mediaDecryptFailed: msg.mediaDecryptFailed,
    );
  }

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  List<ChatMessage> _messages = <ChatMessage>[];
  final _input = TextEditingController();

  /// Auto-download switch (v1.4.37, Settings → Chat): cached from
  /// SharedPreferences on open; ON by default. OFF means media
  /// waits for an explicit tap instead of downloading by itself.
  bool _autoDownloadEnabled = true;

  /// Messages whose auto-download was already kicked off (v1.4.37):
  /// the bubble schedules it once per message id, so rebuilds
  /// never re-fire a download — a transient failure falls through
  /// to the manual retry button instead.
  final Set<String> _autoDownloadStarted = <String>{};

  /// Auto-download trigger (v1.4.37): voice, files, images,
  /// videos — every media kind downloads by itself when it
  /// arrives or when the chat opens. Manual retry taps call
  /// [_downloadIncoming] directly and never go through here.
  void _autoDownload(ChatMessage m) {
    if (!_autoDownloadEnabled) return;
    if (m.mediaId == null || m.mediaUnavailable) return;
    // E2EE media (v2.1.0): the file is ciphertext but its key
    // could not be decrypted — downloading would burn the server's
    // download-once copy for nothing, and retrying on every open
    // would spam "Could not download this file". Never start it.
    if (m.mediaDecryptFailed) return;
    // A stale filePath (file deleted since) still needs a
    // download — only a file that really exists skips it.
    if (m.filePath != null && File(m.filePath!).existsSync()) return;
    if (m.downloadInProgress || _autoDownloadStarted.contains(m.id)) return;
    _autoDownloadStarted.add(m.id);
    unawaited(_downloadIncoming(m));
  }

  final _scroll = ScrollController();
  // Keyboard image/GIF insertion + clipboard image paste
  // (v1.4.26, channel "burak/clipboard" in MainActivity.kt):
  // Gboard's GIF button and its clipboard images arrive via
  // InputConnection.commitContent, which Flutter only offers
  // when the field declares a contentInsertionConfiguration —
  // without it the keyboard says "app does not support images
  // here". The long-press Paste menu cannot read an image
  // through Flutter's Clipboard API (text only), so the
  // "Paste image" menu item reads it through this channel.
  static const _clipboardChannel = MethodChannel('burak/clipboard');
  // Gboard sometimes fires the same commitContent twice — a
  // repeat of the same URI within 3s is ignored.
  String? _lastInsertedUri;
  DateTime? _lastInsertedAt;
  // True while the composer has text — drives the + / send button.
  bool _hasText = false;
  // True while a voice recording is running — the composer hides
  // the Message field, the camera button and the + button, and the
  // recording panel takes the full width (WhatsApp-style).
  bool _voiceRecording = false;
  // Local display-name override for this chat (null = username).
  String? _displayName;
  ChatMessage? _replying;

  // Tap-to-jump (v1.4.30): one GlobalKey per loaded bubble so
  // tapping a reply quote scrolls to the original message.
  final Map<String, GlobalKey> _bubbleKeys = <String, GlobalKey>{};
  // Id of the message a quote jump just landed on — its bubble
  // gets a primary ring until the timer below clears it.
  String? _jumpHighlight;
  bool _typing = false;

  // Auto-scroll to the bottom (v1.4.40): the "new message" pill
  // shown when the user is reading old history and a message lands
  // below; the last keyboard height, so didChangeMetrics can tell
  // a keyboard-open apart from any other metrics change; and a
  // generation counter so only the latest keyboard-open re-scroll
  // (after the keyboard animation) may run.
  bool _showJumpToBottom = false;
  double _lastKeyboardHeight = 0;
  int _keyboardScrollGen = 0;

  /// Who is typing right now (group chats: "X is typing…").
  String? _typingUser;

  /// Group meta (v1.4.12): nicknames, pinned message, mute. Loaded
  /// for group chats only.
  GroupMeta? _groupMeta;

  /// Group name + photo, refreshed from the server (v1.8.9):
  /// the name a member set (any member may rename) and the photo
  /// URL (with the server's ?v= version). Null = fall back to the
  /// ChatItem Home passed in. Refreshed when Group Info closes
  /// and live on group-meta events, so the header follows a
  /// rename / photo change without reopening the chat.
  String? _groupName;
  String? _groupPhotoUrl;
  StreamSubscription<String>? _groupMetaSub;

  /// Pinned messages for this chat (v1.6.23, multi-pin list —
  /// 1-1 and groups). Loaded in [_loadPersisted].
  ChatPins? _pins;

  /// Disappearing messages: seconds after a message is sent/received
  /// before it is deleted from this phone. 0 = Off. Stored per chat.
  int _disappearingSecs = 0;
  final Map<String, Timer> _disappearingTimers = {};

  // Live WebSocket (real server, shared singleton — see ChatService).
  ChatService? _live;
  bool _liveConnected = false;
  StreamSubscription<LiveMessage>? _incomingSub;
  StreamSubscription<String>? _ackSub;
  StreamSubscription<String>? _typingSub;
  StreamSubscription<DeliveryReceipt>? _receiptSub;
  // Call-history rows written by CallService (v1.1.35): a
  // connected / missed call lands in this open chat at once.
  StreamSubscription<ChatMessage>? _callHistorySub;
  StreamSubscription<Map<String, dynamic>>? _signalSub;
  DateTime? _lastTypingSent;

  /// The peer's profile photo for the header avatar (v1.1.35):
  /// the old header never passed a photo at all, so it always
  /// showed the initial letter. Seeded from the ChatItem Home
  /// already resolved, then refreshed live below.
  String? _peerAvatarUrl;
  String? _peerAvatarPath;
  bool _peerHasAvatar = false;

  /// True once _loadPeerAvatar's live fetch finished: from then
  /// on the fields above are authoritative and Home's possibly
  /// stale ChatItem values must not override them.
  bool _peerAvatarLoaded = false;

  /// Presence (v1.4.31, 1-1 chats only): is the peer online right
  /// now, and when were they last seen? Seeded from the ChatItem
  /// (usually offline), then refreshed from GET /presence on open
  /// and live from the server's presence broadcasts. A null
  /// _peerLastSeen means "never seen" — the header shows no
  /// subtitle rather than a wrong time.
  bool _peerOnline = false;
  DateTime? _peerLastSeen;
  StreamSubscription<Map<String, dynamic>>? _presenceSub;
  Timer? _presenceTimer;
  late final AnimationController _presencePulse;

  /// Disappearing-timer changes arriving from the peer (v1.6.0).
  StreamSubscription<Map<String, dynamic>>? _disappearingSub;

  /// Message ids whose timestamp row is expanded (tap a bubble to
  /// toggle). Timestamps are hidden by default — only the tick row
  /// shows until the user taps.
  final Set<String> _expandedTimestamps = <String>{};

  /// Clickable links (v1.6.20): one cached TapGestureRecognizer per
  /// URL, so a link tap opens the phone's default browser. The
  /// recognizers are created lazily in [_linkifiedSpans] and
  /// disposed with the screen — creating a fresh recognizer per
  /// build would leak one per rebuild. [_linkTapDownAt] records a
  /// pointer-down on a link: the bubble's own onTap (timestamp
  /// toggle / retry / select) must ignore a tap that was really a
  /// link tap — both recognizers fire on the same tap, so the flag
  /// (set on pointer-down, before either onTap fires) is what
  /// separates them. Long-press / double-tap selection is
  /// untouched: a link press-and-hold still selects the message.
  final Map<String, TapGestureRecognizer> _linkRecognizers = {};
  DateTime? _linkTapDownAt;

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
  // v1.6.0 (Bug 3): in-flight Accept guard (see _acceptRequest).
  bool _accepting = false;
  bool _incomingRequest = false;

  /// Message selected by long-press (v1.4.2): the composer hides
  /// and an emoji row + Edit / Delete-for-both / Delete-for-me bar
  /// takes its place. Null = nothing selected.
  ChatMessage? _selected;

  @override
  void initState() {
    super.initState();
    // v2.0.6: the buddy store must be loaded before any
    // isAccepted check below — an unloaded store reads as "not
    // a buddy" and sends a request instead of a message.
    unawaited(FriendRequestStore.instance.load());
    // Realtime on return from background (v1.4.29): a message
    // that arrived while this chat was backgrounded must appear
    // without leaving and reopening the chat.
    WidgetsBinding.instance.addObserver(this);
    // Auto-download setting (v1.4.37): cached once on open.
    unawaited(
      MediaDownloader.shouldAutoDownload().then((enabled) {
        if (mounted) setState(() => _autoDownloadEnabled = enabled);
      }),
    );
    // This chat is open on screen — Home uses this to decide
    // whether an incoming message needs a notification.
    ChatService.currentOpenChatId = widget.chat.id;
    // v1.6.6 (Task 6): opening the chat = seen — drop this chat's
    // notification from the shade at once, whether the chat was
    // opened from the notification tap or from Home. Per-chat id,
    // so other chats' notifications are untouched.
    unawaited(NotificationService.instance.cancelMessage(widget.chat.id));
    // Chat accent REMOVED (v1.1.35): every chat uses the default
    // Buraq blue. A custom accent saved by an older build is
    // deleted here so it can never come back.
    unawaited(
      SharedPreferences.getInstance().then(
        (prefs) => prefs.remove('chat_accent_${widget.chat.id}'),
      ),
    );
    _loadDisappearing();
    _input.addListener(_onInputChanged);
    _scroll.addListener(_onScrollChanged);
    _loadDisplayName();
    _loadPersisted();
    // Header avatar: what Home already resolved (may be null on a
    // first open); _loadPeerAvatar refreshes it live below.
    _peerAvatarUrl = widget.chat.avatarUrl;
    _peerAvatarPath = widget.chat.avatarPath;
    _peerHasAvatar =
        widget.chat.avatarUrl != null || widget.chat.avatarPath != null;
    if (!_isNote && !_isGroup) _loadPeerAvatar();
    // Presence (v1.4.31, 1-1 only): seed from the ChatItem, fetch
    // the live value, then follow the server's broadcasts. The
    // pulse controller drives the green online dot in the header.
    _peerOnline = widget.chat.online;
    _presencePulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    )..repeat();
    if (!_isNote && !_isGroup) {
      _loadPresence();
      _presenceSub = ChatService.instance.presence.listen((p) {
        if (!mounted) return;
        if (p['username'] != widget.chat.username) return;
        final online = p['online'] as bool? ?? false;
        final ts = p['last_seen_at'];
        setState(() {
          _peerOnline = online;
          if (ts is num) {
            _peerLastSeen = DateTime.fromMillisecondsSinceEpoch(
              ts.toInt() * 1000,
              isUtc: true,
            ).toLocal();
          } else if (!online) {
            // An offline broadcast with no stamp keeps the last
            // known time instead of inventing one.
          }
        });
      });
      // Re-poll while open: the broadcast covers connect /
      // disconnect, this covers a missed frame and keeps the
      // "Last seen …" text fresh as minutes pass.
      _presenceTimer = Timer.periodic(
        const Duration(seconds: 60),
        (_) => _loadPresence(),
      );
    }
    // Call-history rows (connected / missed) land here live, with
    // the same dedup by id as the envelope path below.
    _callHistorySub = CallService.instance.callHistoryRows.listen((row) {
      if (!mounted || row.chatId != widget.chat.id) return;
      if (_messages.any((m) => m.id == row.id)) return;
      setState(() => _messages.add(row));
      _persist();
      _scrollToBottom();
    });
    // Disappearing-timer sync (v1.6.0): the peer changed the timer
    // on their phone — apply it to this open chat at once (header
    // badge + prune timers), no reopen needed. The service already
    // saved the prefs value; this only updates live state.
    _disappearingSub = ChatService.instance.disappearingChanged.listen((e) {
      if (!mounted || e['chatId'] != widget.chat.id) return;
      _applyDisappearingSecs(e['seconds'] as int? ?? 0);
    });
    // Group-meta sync (v1.8.9 / server 1.0.4): a member changed
    // this group — refresh the header (name + photo) at once.
    if (_isGroup) {
      _groupMetaSub = ChatService.instance.groupMetaChanged.listen((gid) {
        if (!mounted || gid != widget.chat.groupId) return;
        unawaited(_refreshGroupMeta());
      });
      unawaited(_refreshGroupMeta());
    }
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
    // Typing (v1.4.40): the composer grows as lines wrap, which
    // shrinks the list viewport — keep the latest message pinned
    // to the bottom while I type (near-bottom only, so it never
    // yanks me out of old history I am reading).
    _scrollToBottom();
  }

  String get _titleName => _isGroup
      ? (_groupName ?? widget.chat.name)
      : (_displayName ?? widget.chat.name);

  /// Refresh this group's name + photo from the server (v1.8.9):
  /// a member may have renamed it or changed its photo. Also
  /// syncs nicknames into [_groupMeta], so bubbles + the typing
  /// label show the same names as the member list. Silent on
  /// failure — the ChatItem values stay as the fallback.
  Future<void> _refreshGroupMeta() async {
    if (!_isGroup || widget.chat.groupId == null) return;
    final token = AuthService.instance.token;
    if (token == null) return;
    try {
      final data = await ApiClient().getGroup(token, widget.chat.groupId!);
      if (!mounted) return;
      final name = data['name'] as String?;
      final hasPhoto = data['has_photo'] as bool? ?? false;
      final version = (data['photo_version'] as num?)?.toInt() ?? 0;
      // v2.0.6: Home paints the chat list from these prefs keys
      // — the header here refreshed from getGroup, but Home kept
      // the old version until its next myGroups poll, so the list
      // showed the old photo while the chat showed the new one.
      // Group Info already writes these (v1.9.9); the chat
      // header refresh must too.
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool('group_photo_${widget.chat.groupId!}', hasPhoto);
        await prefs.setInt('group_photo_v_${widget.chat.groupId!}', version);
      } catch (_) {}
      final nicks = data['nicknames'] as Map?;
      if (nicks != null && _groupMeta != null) {
        await _groupMeta!.syncNicknames({
          for (final e in nicks.entries) e.key.toString(): e.value.toString(),
        });
      }
      setState(() {
        if (name != null && name.isNotEmpty) _groupName = name;
        _groupPhotoUrl = hasPhoto
            ? ApiClient().groupPhotoUrl(widget.chat.groupId!, version)
            : null;
      });
      // Photo E2EE (v2.3.0): make sure the group photo key is
      // held — if not, members are asked for it, and the photo
      // appears when it arrives (GroupAvatar rebuilds on the
      // keysVersion bump).
      if (hasPhoto) {
        unawaited(
          PhotoKeyService.instance.ensureGroupPhotoKey(
            widget.chat.groupId!,
            widget.chat.members,
          ),
        );
      }
    } catch (_) {}
  }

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

  /// Presence fetch (v1.4.31, 1-1 only): GET /users/:username/
  /// presence. Silent on failure — an old server (no endpoint) or
  /// a dead network just leaves the header without a subtitle
  /// instead of showing a wrong time.
  Future<void> _loadPresence() async {
    if (_isNote || _isGroup) return;
    try {
      final data = await ApiClient().getPresence(widget.chat.username);
      if (!mounted) return;
      final online = data['online'] as bool? ?? false;
      final ts = data['last_seen_at'];
      setState(() {
        _peerOnline = online;
        if (ts is num) {
          _peerLastSeen = DateTime.fromMillisecondsSinceEpoch(
            ts.toInt() * 1000,
            isUtc: true,
          ).toLocal();
        }
      });
    } catch (_) {}
  }

  /// Header subtitle for 1-1 chats (v1.4.31): "Online" while the
  /// peer is connected, otherwise "Last seen 11:37 PM". Null when
  /// there is nothing true to show (never seen) — the header then
  /// shows the name alone, as before.
  String? get _presenceLabel {
    if (_isNote || _isGroup) return null;
    if (_peerOnline) return 'Online';
    final seen = _peerLastSeen;
    if (seen == null) return null;
    return 'Last seen ${_formatLastSeen(seen)}';
  }

  /// WhatsApp-style last-seen time: today "11:37 PM", yesterday
  /// "yesterday, 11:37 PM", older "2 Dec, 11:37 PM" (year added
  /// when it is not this year). 12-hour clock, like the
  /// screenshot the user sent.
  String _formatLastSeen(DateTime t) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(t.year, t.month, t.day);
    final diffDays = today.difference(day).inDays;
    var h = t.hour % 12;
    if (h == 0) h = 12;
    final ampm = t.hour < 12 ? 'AM' : 'PM';
    final clock = '$h:${t.minute.toString().padLeft(2, '0')} $ampm';
    if (diffDays == 0) return clock;
    if (diffDays == 1) return 'yesterday, $clock';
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
    final date = '${t.day} ${months[t.month - 1]}';
    if (t.year == now.year) return '$date, $clock';
    return '$date ${t.year}, $clock';
  }

  /// Active dot on the header DP (v1.4.31, 1-1 only; v1.4.38:
  /// GREEN, ring-only pulse): a GREEN dot while the peer is
  /// online, and a grey dot at reduced opacity (no pulse) while
  /// they are not. The UserAvatar's own green dot is not used
  /// here.
  ///
  /// v1.4.38 root cause of the shaking ("sore nore") dot: the
  /// old widget's SIZE grew with the pulse ring (13 -> 25px)
  /// while it was anchored with Positioned(right: 0, bottom: 0),
  /// so the dot — centred in that growing box — moved up-left
  /// and back every 1.6s cycle. This widget is now a FIXED
  /// 25x25 box: the dot sits static at the bottom-right corner
  /// and only the ring grows and fades around it. The dot
  /// itself has no animation on its position or size.
  Widget _presenceDotWidget() {
    if (_isNote || _isGroup) return const SizedBox.shrink();
    // WhatsApp-style online green (AppColors.onlineGreen).
    const dotSize = 13.0;
    const boxSize = 25.0;
    // Centre of the dot inside the fixed box (the dot is pinned
    // to the box's bottom-right corner, exactly where the old
    // 13px dot sat, so online/offline never shifts it).
    const dotCentre = boxSize - dotSize / 2;
    final dot = Positioned(
      right: 0,
      bottom: 0,
      child: Container(
        width: dotSize,
        height: dotSize,
        decoration: BoxDecoration(
          color: _peerOnline
              ? AppColors.onlineGreen
              : Colors.grey.withValues(alpha: 0.55),
          shape: BoxShape.circle,
          border: Border.all(
            color: Theme.of(context).scaffoldBackgroundColor,
            width: 2,
          ),
        ),
      ),
    );
    if (!_peerOnline) {
      return SizedBox(
        width: boxSize,
        height: boxSize,
        child: Stack(children: [dot]),
      );
    }
    return SizedBox(
      width: boxSize,
      height: boxSize,
      child: AnimatedBuilder(
        animation: _presencePulse,
        builder: (context, child) {
          final t = _presencePulse.value;
          final ringSize = dotSize + 12 * t;
          return Stack(
            children: [
              // Ring only: grows and fades around the stationary
              // dot, centred on the dot's centre.
              Positioned(
                left: dotCentre - ringSize / 2,
                top: dotCentre - ringSize / 2,
                width: ringSize,
                height: ringSize,
                child: Container(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: AppColors.onlineGreen.withValues(
                        alpha: 0.6 * (1 - t),
                      ),
                      width: 2,
                    ),
                  ),
                ),
              ),
              child!,
            ],
          );
        },
        child: dot,
      ),
    );
  }

  /// The peer's profile photo for the header avatar (v1.1.35).
  /// Cached profile + saved file first (works offline), then the
  /// live profile + AvatarCache refresh — the same chain Home
  /// uses, so the header and the inbox agree. A photo set after
  /// the cache was written still shows up via the live fetch.
  Future<void> _loadPeerAvatar() async {
    final username = widget.chat.username;
    if (username.isEmpty) return;
    try {
      final cached = await LocalDb.instance.getProfileCached(username);
      if (cached != null && cached.hasAvatar && mounted) {
        final path = await AvatarCache.instance.localPath(username);
        if (mounted) {
          setState(() {
            _peerHasAvatar = true;
            _peerAvatarUrl = ApiClient().avatarUrl(username);
            _peerAvatarPath = path;
          });
        }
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
      final path = await AvatarCache.instance.refresh(username, has);
      if (!mounted) return;
      setState(() {
        _peerHasAvatar = has;
        _peerAvatarUrl = has ? ApiClient().avatarUrl(username) : null;
        _peerAvatarPath = path;
        _peerAvatarLoaded = true;
      });
    } catch (_) {}
    // Live fetch failed (offline): _peerAvatarLoaded stays false
    // and Home's ChatItem values stay in charge.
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

  /// Short disappearing badge for the top bar (v1.4.2): 1D / 1h /
  /// 1min / 30s inside a small circle next to the call buttons.
  String get _disappearingShort {
    final s = _disappearingSecs;
    if (s >= 86400) return '${s ~/ 86400}D';
    if (s >= 3600) return '${s ~/ 3600}h';
    if (s >= 60) return '${s ~/ 60}min';
    return '${s}s';
  }

  Future<void> _loadDisappearing() async {
    final prefs = await SharedPreferences.getInstance();
    final secs = prefs.getInt('chat_disappearing_secs_${widget.chat.id}') ?? 0;
    if (!mounted) return;
    // v2.0.6: seed the shared live copy (Home row tag).
    DisappearingTimers.set(widget.chat.id, secs);
    setState(() => _disappearingSecs = secs);
    // Nothing loaded yet here — the real prune runs in
    // _loadPersisted; this only arms timers for rows already in
    // memory (none on first open).
    unawaited(_pruneDisappearing());
  }

  /// Apply a disappearing-timer value received from the peer
  /// (v1.6.0, via _disappearingSub): update the header badge and
  /// re-arm prune timers. Turning it Off cancels every armed timer
  /// so nothing disappears after the peer switched it off.
  void _applyDisappearingSecs(int secs) {
    // v2.0.6: the peer's change reaches the Home row tag too.
    DisappearingTimers.set(widget.chat.id, secs);
    setState(() => _disappearingSecs = secs);
    if (secs <= 0) {
      for (final t in _disappearingTimers.values) {
        t.cancel();
      }
      _disappearingTimers.clear();
      return;
    }
    unawaited(_pruneDisappearing());
  }

  /// Delete messages older than the timer, and arm a timer for the rest.
  /// Uses the shared [ChatStore.pruneExpired] (v1.4.29) so expired
  /// rows are really deleted from SQLite — the old version only
  /// dropped them from this list and then called save(), which
  /// never deletes, so they came back on the next load and Home
  /// kept showing them as the inbox preview.
  Future<void> _pruneDisappearing() async {
    if (_disappearingSecs <= 0) return;
    final before = _messages.length;
    final remaining = await ChatStore.instance.pruneExpired(
      widget.chat.id,
      _disappearingSecs,
    );
    if (!mounted) return;
    if (remaining.length != before) {
      setState(() => _messages = remaining);
      _syncContactPreview();
    }
    for (final m in List.of(_messages)) {
      _scheduleDisappearing(m);
    }
  }

  /// Keep the Home inbox preview in the contacts table in sync
  /// with what this chat actually still shows (v1.4.29): when the
  /// last message disappears, the preview must fall back to the
  /// newest remaining message instead of showing the deleted text
  /// forever. Unread counts are untouched (delta 0).
  void _syncContactPreview() {
    final owner = AuthService.instance.username;
    if (owner == null || owner.isEmpty) return;
    unawaited(() async {
      if (_messages.isEmpty) {
        final existing = await LocalDb.instance.getContact(
          owner,
          widget.chat.id,
        );
        await LocalDb.instance.updateLastMessage(
          owner,
          widget.chat.id,
          text: 'Tap to open chat',
          time: existing?.lastTime ?? DateTime.now(),
        );
        return;
      }
      final m = _messages.last;
      await LocalDb.instance.updateLastMessage(
        owner,
        widget.chat.id,
        // v1.4.42: media-kind label ("🎤 Voice message"), never the
        // raw kind name ("voice") or the generic "New message".
        text: previewLabelFor(m.text, m.mediaKind ?? m.kind.name),
        time: m.time,
      );
    }());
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
    final wasLast = i == _messages.length - 1;
    setState(() => _messages.removeAt(i));
    // Delete the row for real (v1.4.29) — save() alone never
    // deletes, so a timer-fired removal used to come back on
    // the next open.
    unawaited(ChatStore.instance.deleteMessage(id));
    if (wasLast) _syncContactPreview();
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
    if (_isGroup && widget.chat.groupId != null) {
      _groupMeta = await GroupMeta.load(widget.chat.groupId!);
    }
    // Pinned messages (v1.6.23): per-chat list; the first load
    // for a group migrates the legacy single pin into it.
    _pins = await ChatPins.load(widget.chat.id, groupId: widget.chat.groupId);
    var loaded = await ChatStore.instance.load(widget.chat.id);
    final total = await ChatStore.instance.count(widget.chat.id);
    if (loaded.isNotEmpty) {
      // Dedup (v1.4.29): older builds saved the same "accepted
      // your request" system row twice — Home used the envelope
      // id, the open chat used a length-based id — so some chats
      // show it twice (see the user's screenshot). Collapse
      // identical system rows, keeping the earliest, and delete
      // the duplicates from the store for real.
      final seenSystem = <String>{};
      final dupIds = <String>[];
      for (final m in loaded) {
        if (m.kind == MessageKind.system) {
          if (!seenSystem.add(m.text)) dupIds.add(m.id);
        }
      }
      if (dupIds.isNotEmpty) {
        unawaited(ChatStore.instance.deleteMessages(dupIds));
        loaded = loaded.where((m) => !dupIds.contains(m.id)).toList();
      }
      if (mounted) {
        setState(() {
          _messages = loaded;
          _totalCount = total;
        });
      }
      // v1.4.35: await the prune (it was fire-and-forget) and
      // recount afterwards. _totalCount above was counted BEFORE
      // the prune deleted expired rows, so "Load earlier messages"
      // showed with nothing behind it — devil's chat in the
      // user's video: only system rows + the button, and tapping
      // it loaded nothing. The button now only shows when older
      // rows really exist.
      await _pruneDisappearing();
      if (mounted) {
        final freshTotal = await ChatStore.instance.count(widget.chat.id);
        if (freshTotal != _totalCount) {
          setState(() => _totalCount = freshTotal);
        }
      }
      // Entry: always land on the latest message (v1.6.0) — see
      // _scrollToBottomOnEntry. The old plain _scrollToBottom()
      // here could return early and leave only the jump pill.
      _scrollToBottomOnEntry();
      // v1.6.6 (Bug A): this history was just read — send its
      // read receipts now. (No-op until _connectLive runs; the
      // _connectLive tail calls this again, and _readSentFor
      // dedups whichever runs second.)
      _resyncReadReceipts();
      // v1.6.7: receipts already known for newer messages
      // backfill the middle ones on open.
      _backfillFromNewestKnown();
      // v2.0.6: retry the send outbox too — a text whose flush
      // was missed sat Pending (clock icon) forever.
      ChatService.instance.retryPending();
      // Retry pending media downloads (v1.1.35, offline-first): a
      // message that arrived while this chat was closed — or while
      // the phone was offline — may still be waiting for its file.
      // Download it now so it shows offline later.
      for (final m in List.of(_messages)) {
        if (m.mediaId != null && m.filePath == null) {
          _autoDownload(m);
        }
      }
      // Entry jump (v1.6.23): the profile's Pinned-messages
      // modal asked for this message — land on it instead of
      // the latest message.
      final jumpId = widget.initialJumpMessageId;
      if (jumpId != null && jumpId.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_jumpToMessage(jumpId));
        });
      }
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
    // v1.6.6 (Bug A): these older messages are on screen now, so
    // they were just read too — their receipts go out as well.
    _resyncReadReceipts();
    // v1.6.7: a newer message's known receipt backfills the
    // just-loaded older page too.
    _backfillFromNewestKnown();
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
      // v1.6.7: the receipt for this message backfills earlier
      // own ones too (see _upgradeEarlierOwn).
      _upgradeEarlierOwn(i, status);
    });
    _persist();
  }

  /// Backfill (v1.6.7): a delivered/read receipt names ONE
  /// message id, but receipts arrive in send order — if message
  /// N is delivered, every earlier own message was delivered
  /// too (same for read). A single lost receipt used to leave a
  /// middle message stuck on one tick forever while earlier AND
  /// later messages showed delivered/read. So a real receipt
  /// upgrades ALL earlier own messages in this chat to at least
  /// that status. Only ever from a real receipt for a newer
  /// message — never a timer, never a guess — and never a
  /// downgrade. 1-1 only: in a group one member reading a later
  /// message says nothing about the others. Callers persist.
  /// Returns true when anything changed. Must run inside the
  /// caller's setState (it only mutates list items).
  bool _upgradeEarlierOwn(int index, MessageStatus status) {
    if (_isGroup) return false;
    var changed = false;
    for (var i = 0; i < index && i < _messages.length; i++) {
      final m = _messages[i];
      if (!m.isMine) continue;
      if (status.index > m.status.index) {
        m.status = status;
        m.isSending = false;
        m.isRead = status == MessageStatus.read;
        changed = true;
      }
    }
    return changed;
  }

  /// Re-apply receipts already known (v1.6.7): take the newest
  /// own message that already carries a real delivered/read
  /// status and backfill everything earlier to it — a receipt
  /// that arrived while this chat was closed, or landed in the
  /// store while the socket was down, still upgrades the middle
  /// messages. No status is invented: the newest message's
  /// status came from a real receipt. Called after history
  /// loads, after older pages load, and on reconnect refresh.
  void _backfillFromNewestKnown() {
    if (_isGroup || _messages.isEmpty) return;
    MessageStatus? best;
    var bestIndex = -1;
    for (var i = _messages.length - 1; i >= 0; i--) {
      final m = _messages[i];
      if (!m.isMine) continue;
      if (m.status == MessageStatus.delivered ||
          m.status == MessageStatus.read) {
        best = m.status;
        bestIndex = i;
        break;
      }
    }
    if (best == null) return;
    final changed = _upgradeEarlierOwn(bestIndex, best);
    if (changed) _persist();
  }

  /// One incoming 'missed-call' envelope for this open chat.
  /// The gate + dedup live in CallService.recordMissedCall (null
  /// = premature / answered / duplicate — show nothing). The
  /// broadcast from the same write may already have added the row
  /// via _callHistorySub, so dedup by id again before appending.
  Future<void> _handleMissedCall(LiveMessage msg) async {
    if (msg.id.isNotEmpty && _messages.any((m) => m.id == msg.id)) return;
    final label = msg.text.isNotEmpty ? msg.text : 'Missed voice call';
    final isVideo = label.toLowerCase().contains('video');
    final row = await CallService.instance.recordMissedCall(
      peer: widget.chat.username,
      label: label,
      envelopeId: msg.id,
      time: msg.time,
      isVideo: isVideo,
    );
    if (row == null || !mounted) return;
    if (_messages.any((m) => m.id == row.id)) return;
    setState(() => _messages.add(row));
    _persist();
    _scrollToBottom();
  }

  /// This chat is open, so an incoming message is seen at once:
  /// tell the sender it was read (real `read` receipt — the blue
  /// double tick / seen avatar on their side). Once per message.
  void _markIncomingRead(ChatMessage m, String senderUsername) {
    if (m.isMine || senderUsername.isEmpty) return;
    if (_readSentFor.contains(m.id)) return;
    _readSentFor.add(m.id);
    if (_isGroup) {
      _sendGroupRead(m);
      return;
    }
    _live?.sendRead(m.id, senderUsername);
  }

  /// Re-send read receipts for every incoming message currently on
  /// screen (v1.6.6, Bug A + reconnect re-sync). Opening the chat
  /// means these were seen — but the old code only ever sent a
  /// read for messages that arrived LIVE while the chat was open,
  /// so a message that arrived while the chat was CLOSED (saved by
  /// Home, notification shown) never got a read receipt at all,
  /// and the sender's ticks stayed grey forever no matter how
  /// long the receiver stared at the chat. Called after the
  /// history loads, after older pages load, after a store refresh,
  /// and on every socket reconnect (with [force], which re-sends
  /// even ids this session already sent — a receipt handed to a
  /// half-open socket can vanish without a trace). Without [force]
  /// ids already sent this session are skipped, so the two call
  /// sites that can race on open (load finishing before/after the
  /// socket connects) never double-send. Groups are capped at the
  /// newest 20 incoming messages — a group-read is one signal per
  /// member per message, and an uncapped burst would spam every
  /// member on every open.
  void _resyncReadReceipts({bool force = false}) {
    if (_isNote || _live == null) return;
    var sent = 0;
    for (var i = _messages.length - 1; i >= 0; i--) {
      final m = _messages[i];
      if (m.isMine || m.kind == MessageKind.system) continue;
      if (_isGroup && sent >= 20) break;
      if (!force && _readSentFor.contains(m.id)) continue;
      _readSentFor.add(m.id);
      sent++;
      if (_isGroup) {
        _sendGroupRead(m);
      } else {
        _live!.sendRead(m.id, widget.chat.username);
      }
    }
  }

  Future<void> _persist() => ChatStore.instance.save(widget.chat.id, _messages);

  void _connectLive() {
    final auth = AuthService.instance;
    if (!auth.isLoggedIn || auth.token == null) return;
    final live = ChatService.instance;
    _live = live;
    live.connect(auth.token!, username: auth.username ?? '');
    _liveConnected = live.isConnected;
    // E2EE (v2.0.9/2.1.0): warm the peer's public key now, so the
    // first message typed here can already be encrypted. Groups
    // warm every member's key for the same reason.
    if (!_isGroup) {
      E2eeService.instance.warmPeerKey(widget.chat.username);
    } else {
      E2eeService.instance.warmGroupKeys(widget.chat.members);
    }
    _incomingSub = live.incoming.listen((msg) {
      if (!mounted) return;
      // Group event (v1.9.0): a member changed this group — the
      // server fans the event out to every member, actor included.
      // Render it as a system row, like the accept / decline
      // rows. Dedup by envelope id: Home's listener upserts the
      // same row into the store, and a reconnect can re-deliver
      // a stored envelope.
      if (_isGroup &&
          msg.kind == 'group-event' &&
          msg.groupId == widget.chat.groupId &&
          msg.text.isNotEmpty) {
        if (msg.id.isNotEmpty && _messages.any((m) => m.id == msg.id)) {
          return;
        }
        final row = ChatMessage(
          id: msg.id.isEmpty
              ? 'event-${msg.groupId}-${msg.text.hashCode}'
              : msg.id,
          chatId: widget.chat.id,
          text: msg.text,
          isMine: false,
          time: msg.time,
          kind: MessageKind.system,
        );
        setState(() => _messages.add(row));
        _persist();
        _scrollToBottom();
        return;
      }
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
        // Auto-download (v1.4.37): group media used to wait for a
        // tap even though Home already downloads on arrival — the
        // open chat never triggered it itself.
        _autoDownload(incoming);
        return;
      }
      // Only messages from THIS chat's user belong here (the shared
      // connection delivers everyone's messages to every listener).
      if (msg.fromUsername != widget.chat.username) return;
      // Missed call: the server stored this when the call signal
      // found this phone offline and delivered it on connect. A
      // system row in the chat — NOT a friend request, and never
      // swallowed by the request check below. Routed through
      // CallService.recordMissedCall (v1.1.35) — same gate + dedup
      // as Home: premature (still ringing), answered, or
      // re-delivered rows return null and change nothing.
      if (msg.kind == 'missed-call') {
        unawaited(_handleMissedCall(msg));
        return;
      }
      if (msg.kind == 'accept') {
        FriendRequestStore.instance.markAccepted(widget.chat.username);
        // Deterministic id (v1.4.29): the old length-based id
        // ('sys<N>') never matched the row Home saved with the
        // envelope id, so the same accept showed twice. A
        // re-delivered accept now replaces the same row instead
        // of adding another one.
        final acceptId = msg.id.isNotEmpty
            ? msg.id
            : 'accept-${widget.chat.username}';
        final acceptText = '@${widget.chat.username} accepted your request';
        final already = _messages.any(
          (m) =>
              m.id == acceptId ||
              (m.kind == MessageKind.system && m.text == acceptText),
        );
        setState(() => _outgoingPending = false);
        if (already) return;
        setState(() {
          _messages.add(
            ChatMessage(
              id: acceptId,
              chatId: widget.chat.id,
              text: acceptText,
              isMine: false,
              time: DateTime.now(),
              kind: MessageKind.system,
            ),
          );
        });
        _persist();
        return;
      }
      // Declined (v1.6.0, Bug 1): the peer declined my request.
      // Drop the pending banner — I am no longer waiting — and
      // leave a system row, like the accept row, so the decline
      // is visible in the chat instead of silently vanishing.
      // (v1.8.5: the chat itself stays in the sender's list
      // whether the request is accepted or not.) Deterministic
      // id, deduped like 'accept' — Home's listener upserts the
      // same row when the chat is closed, so a re-delivered
      // decline never doubles it.
      if (msg.kind == 'decline') {
        unawaited(
          FriendRequestStore.instance.clearOutgoing(widget.chat.username),
        );
        final declineId = msg.id.isNotEmpty
            ? msg.id
            : 'decline-${widget.chat.username}';
        final declineText = '@${widget.chat.username} declined your request';
        final already = _messages.any(
          (m) =>
              m.id == declineId ||
              (m.kind == MessageKind.system && m.text == declineText),
        );
        setState(() => _outgoingPending = false);
        if (already) return;
        setState(() {
          _messages.add(
            ChatMessage(
              id: declineId,
              chatId: widget.chat.id,
              text: declineText,
              isMine: false,
              time: DateTime.now(),
              kind: MessageKind.system,
            ),
          );
        });
        _persist();
        return;
      }
      // Reaction from the peer (v1.4.5): one emoji per person —
      // an empty emoji clears their reaction. Same in-place apply
      // as edit/delete, then persist — never a new bubble.
      if (msg.kind == 'react') {
        try {
          final payload = jsonDecode(msg.text) as Map<String, dynamic>;
          final targetId = payload['id'] as String?;
          final i = targetId == null
              ? -1
              : _messages.indexWhere((x) => x.id == targetId);
          if (i >= 0) {
            final emoji = payload['emoji'] as String? ?? '';
            setState(() {
              if (emoji.isEmpty) {
                _messages[i].reactions.remove(msg.fromUsername);
              } else {
                _messages[i].reactions[msg.fromUsername] = emoji;
              }
            });
            _persist();
          }
        } catch (_) {}
        return;
      }
      // Chat-delete for everyone (v1.6.7): the peer deleted this
      // whole chat (see LiveMessage.isChatDelete) — close back
      // to the list. Home's own listener deletes the local
      // history for the same envelope, so this screen only pops.
      if (msg.isChatDelete) {
        if (mounted) Navigator.pop(context);
        return;
      }
      // Delete / edit for both (v1.4.2): the peer deleted or edited
      // one of THEIR messages. Apply in place — tombstone shows who
      // deleted it ("@x deleted this message") — never a new bubble.
      if (msg.kind == 'delete' || msg.kind == 'edit') {
        try {
          final payload = jsonDecode(msg.text) as Map<String, dynamic>;
          final targetId = payload['id'] as String?;
          final i = targetId == null
              ? -1
              : _messages.indexWhere((x) => x.id == targetId);
          if (i >= 0) {
            final target = _messages[i];
            if (msg.kind == 'delete') {
              setState(() {
                target.text = '@${msg.fromUsername} deleted this message';
                target.deletedBy = msg.fromUsername;
                target.reactions.clear();
              });
              // v1.6.23: a message the peer deleted drops out of
              // the pinned list too — a tombstone never stays pinned.
              unawaited(_pins?.unpin(target.id));
            } else {
              final newText = payload['text'] as String?;
              if (newText != null) {
                setState(() {
                  target.text = newText;
                  target.edited = true;
                });
              }
            }
            _persist();
          }
        } catch (_) {}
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
      _autoDownload(incoming);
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
        // v1.6.7: backfill — this real receipt upgrades all
        // earlier own messages to at least this status, so one
        // lost receipt can never leave a middle message stuck
        // on a single tick.
        _upgradeEarlierOwn(i, status);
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
    _typingSub = live.typingFrom.listen((from) {
      if (!mounted) return;
      // Group chats: only show it when the typer is a member of
      // THIS group (typing frames carry no group id, so membership
      // is the filter). 1-1: any typing event is the peer.
      if (_isGroup && !widget.chat.members.contains(from)) return;
      setState(() {
        _typing = true;
        _typingUser = _isGroup ? _nicknameFor(from) : null;
      });
      // Typing indicator (v1.4.40): the bubble is appended as the
      // LAST item, so without this it landed below the visible
      // area and the user never saw it. Near-bottom only — a user
      // reading old history gets the pill instead.
      _scrollToBottom();
      Future.delayed(const Duration(seconds: 3), () {
        if (mounted) {
          setState(() {
            _typing = false;
            _typingUser = null;
          });
        }
      });
    });
    // Group read receipts + group-call invites ride the signal
    // channel (v1.4.12): the server has no group-receipt endpoint,
    // so members tell each other directly — 'group-read' {groupId,
    // msgId, by} updates the readBy list on every open phone.
    _signalSub = live.signals.listen((frame) {
      if (!mounted || !_isGroup) return;
      final payload = frame['payload'] as Map<String, dynamic>?;
      if (payload == null) return;
      if (payload['kind'] == 'group-read' &&
          payload['group_id'] == widget.chat.groupId) {
        final msgId = payload['msg_id'] as String? ?? '';
        final by = payload['by'] as String? ?? '';
        if (msgId.isEmpty || by.isEmpty) return;
        final i = _messages.indexWhere((m) => m.id == msgId);
        if (i < 0) return;
        setState(() {
          final m = _messages[i];
          if (!m.readBy.contains(by)) m.readBy.add(by);
          if (m.status.index < MessageStatus.read.index) {
            m.status = MessageStatus.read;
          }
        });
        _persist();
      }
    });
    live.connected.addListener(() {
      if (!mounted) return;
      final nowConnected = live.isConnected;
      final reconnected = nowConnected && !_liveConnected;
      setState(() => _liveConnected = nowConnected);
      // v1.6.6 (re-sync on reconnect): the socket just came back
      // — re-send read receipts for everything on screen (a
      // receipt handed to a dying socket can vanish without a
      // trace, and the service queue only covers failures it
      // saw), and pull any ticks that landed in the store while
      // the socket was down.
      if (reconnected) {
        _resyncReadReceipts(force: true);
        unawaited(_refreshFromStore());
      }
    });
    // v1.6.6 (Bug A): the history may already be loaded (see
    // _loadPersisted) — its incoming messages were seen on open,
    // so their read receipts go out now.
    _resyncReadReceipts();
  }

  ChatMessage _messageFromLive(LiveMessage msg) =>
      ChatScreen.messageFromLive(msg, widget.chat.id);

  /// Download a received media file once from the server and save it
  /// into the app documents dir, then attach it to the message.
  /// Delegates to MediaDownloader (v1.1.35, offline-first): the
  /// same download runs from Home for chats that are NOT open, so
  /// the file is on the phone the moment the message arrives.
  /// Download a received file (v1.4.5): shows live progress on the
  /// bubble (amount + speed) while it downloads, instead of a
  /// silent wait behind the "Tap to download" button.
  Future<void> _downloadIncoming(ChatMessage m) async {
    final startedAt = DateTime.now();
    if (mounted) {
      setState(() {
        m.downloadInProgress = true;
        m.downloadFailed = false;
        m.downloadReceivedBytes = 0;
        m.downloadTotalBytes = 0;
        m.downloadSpeedBps = 0;
      });
    }
    final (attached, gone) = await MediaDownloader.downloadAndAttach(
      m,
      onProgress: (received, total) {
        m.downloadReceivedBytes = received;
        m.downloadTotalBytes = total;
        final elapsed =
            DateTime.now().difference(startedAt).inMilliseconds / 1000;
        m.downloadSpeedBps = elapsed > 0 ? received / elapsed : 0;
        if (mounted) setState(() {});
      },
    );
    if (attached == null) {
      if (mounted) {
        final wasGone = gone;
        setState(() {
          m.downloadInProgress = false;
          // Gone for good (v1.4.37): the bubble itself says the
          // media is no longer available — no snackbar, no retry
          // loop. Anything else is transient: the bubble offers
          // a retry tap, and opening the chat retries again.
          if (wasGone) {
            m.mediaUnavailable = true;
            m.downloadFailed = false;
          } else {
            m.downloadFailed = true;
          }
        });
        // A failed download used to fail SILENTLY (no message at
        // all) — the user tapped "Tap to download" and nothing
        // happened. Say so plainly (v1.4.8). No snackbar when the
        // file is undecryptable (v2.1.0): the bubble itself says
        // so, and a retry cannot help.
        if (!wasGone && !m.mediaDecryptFailed) {
          showInfoSnack(context, 'Could not download this file.');
        }
        _persist();
      }
      return;
    }
    if (!mounted) return;
    _replaceMessage(m.id, attached);
  }

  /// MIME type for a document extension (v2.5.9): OpenFilex
  /// guesses the type from the file's own extension, so a file
  /// saved as `.PDF` (uppercase, from the sender's file name)
  /// or with no extension at all got NO app offered — "Could not
  /// open this file" with no way forward. The extension is now
  /// lowercased and the type passed explicitly.
  static String? _mimeForExtension(String ext) {
    return switch (ext.toLowerCase()) {
      'pdf' => 'application/pdf',
      'doc' => 'application/msword',
      'docx' =>
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'xls' => 'application/vnd.ms-excel',
      'xlsx' =>
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      'ppt' => 'application/vnd.ms-powerpoint',
      'pptx' =>
        'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      'csv' => 'text/csv',
      'txt' => 'text/plain',
      'rtf' => 'application/rtf',
      'odt' => 'application/vnd.oasis.opendocument.text',
      'ods' => 'application/vnd.oasis.opendocument.spreadsheet',
      'odp' => 'application/vnd.oasis.opendocument.presentation',
      'epub' => 'application/epub+zip',
      'zip' => 'application/zip',
      'rar' => 'application/vnd.rar',
      '7z' => 'application/x-7z-compressed',
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      'mp4' => 'video/mp4',
      'mp3' => 'audio/mpeg',
      'm4a' => 'audio/mp4',
      _ => null,
    };
  }

  /// Tap a document bubble (v1.4.5): download it first (with
  /// progress) when it has not arrived yet, then open it with the
  /// phone's system apps — OpenFilex picks by file type, so a PDF
  /// offers PDF readers, a spreadsheet offers Sheets, and so on.
  /// v2.5.9: the open is MIME-explicit and extension-repaired —
  /// the stored file can carry the sender's uppercase extension
  /// (`.PDF`) or none, which used to leave OpenFilex with no type
  /// and the tap dead with "Could not open this file". The file
  /// is copied to a temp file with the right lowercase extension
  /// when its own extension is wrong, and a failure now says WHY
  /// (no app / not found / the system error) instead of the bare
  /// "Could not open this file".
  Future<void> _openDocument(ChatMessage m) async {
    if (m.downloadInProgress) return;
    // A failed send still retries on tap (same as the bubble tap).
    if (m.isMine &&
        !_isGroup &&
        m.status == MessageStatus.pending &&
        m.mediaId == null &&
        m.filePath != null) {
      unawaited(_retryMediaSend(m));
      return;
    }
    var target = m;
    if (target.filePath == null || !File(target.filePath!).existsSync()) {
      await _downloadIncoming(target);
      final i = _messages.indexWhere((x) => x.id == target.id);
      if (i < 0) return;
      target = _messages[i];
      if (target.filePath == null || !File(target.filePath!).existsSync()) {
        if (mounted) {
          showInfoSnack(context, 'Could not download this file.');
        }
        return;
      }
    }
    // The extension the file SHOULD have: the sent file name
    // first (what the sender picked), the stored path second.
    final namedExt = (target.fileName ?? '').contains('.')
        ? target.fileName!.split('.').last.toLowerCase()
        : '';
    final storedExt = target.filePath!.contains('.')
        ? target.filePath!.split('.').last.toLowerCase()
        : '';
    final ext = namedExt.isNotEmpty ? namedExt : storedExt;
    var openPath = target.filePath!;
    if (ext.isNotEmpty && storedExt != ext) {
      // Wrong / missing extension on the stored file: copy to a
      // temp file with the right one — the original is untouched.
      try {
        final tmp = await getTemporaryDirectory();
        final repaired = File(
          '${tmp.path}/open_${DateTime.now().millisecondsSinceEpoch}.$ext',
        );
        await File(target.filePath!).copy(repaired.path);
        openPath = repaired.path;
      } catch (_) {
        // Repair failed — try the original path as before.
      }
    }
    // open_filex can THROW (v1.4.8: a missing FileProvider
    // authority used to kill this tap silently with no message
    // at all) — catch it and say so, like any other open failure.
    try {
      final result = await OpenFilex.open(
        openPath,
        type: ext.isEmpty ? null : _mimeForExtension(ext),
      );
      if (result.type != ResultType.done && mounted) {
        final detail = result.message.isNotEmpty
            ? ' (${result.message})'
            : '';
        showInfoSnack(
          context,
          result.type == ResultType.noAppToOpen
              ? 'No app on this phone can open .$ext files.'
              : 'Could not open this file$detail',
        );
      }
    } catch (e) {
      if (mounted) {
        showInfoSnack(context, 'Could not open this file: $e');
      }
    }
  }

  void _replaceMessage(String id, ChatMessage replacement) {
    final i = _messages.indexWhere((m) => m.id == id);
    if (i < 0) return;
    setState(() => _messages[i] = replacement);
    _persist();
  }

  @override
  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    // Keyboard open (v1.4.40): this was the reported bug — NOTHING
    // listened for the keyboard before. Flutter's ScrollPhysics
    // keeps the old pixel offset when the viewport shrinks
    // (adjustPositionForNewDimensions returns it unchanged), so
    // when the keyboard covered the bottom of the list the latest
    // messages stayed under it until the user dragged the list up
    // by hand. Now a keyboard-open ALWAYS scrolls to the bottom.
    // The keyboard animates in over ~250 ms and the list's
    // maxScrollExtent only settles at the end, so scroll once now
    // and once more after the animation, or the last message still
    // ends up under the keyboard.
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isEmpty) return;
    final bottom = views.first.viewInsets.bottom;
    final opened = bottom > 0 && bottom > _lastKeyboardHeight;
    _lastKeyboardHeight = bottom;
    if (!opened) return;
    _scrollToBottom(force: true);
    final gen = ++_keyboardScrollGen;
    Future.delayed(const Duration(milliseconds: 350), () {
      if (!mounted || gen != _keyboardScrollGen) return;
      final viewsNow = WidgetsBinding.instance.platformDispatcher.views;
      if (viewsNow.isEmpty) return;
      if (viewsNow.first.viewInsets.bottom > 0) {
        _scrollToBottom(force: true);
      }
    });
  }

  /// Reading position saved when the app goes to the
  /// background (v2.0.6) — restored on resume, so the user lands
  /// on the same message they were reading.
  double? _savedScrollOffset;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      if (_scroll.hasClients) {
        _savedScrollOffset = _scroll.offset;
      }
      return;
    }
    // Back from background: merge anything that landed in the
    // store while this chat was away (Home saves every arrival).
    if (state == AppLifecycleState.resumed) {
      unawaited(
        _refreshFromStore().then((_) {
          // Restore the saved reading position after the merge —
          // arrivals must not yank the list to the bottom.
          if (_savedScrollOffset != null && mounted && _scroll.hasClients) {
            final target = _savedScrollOffset!.clamp(
              0.0,
              _scroll.position.maxScrollExtent,
            );
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _scroll.hasClients) {
                _scroll.jumpTo(target);
              }
            });
            _savedScrollOffset = null;
          }
        }),
      );
      // Presence may have flipped while away — refresh it too.
      _loadPresence();
    }
  }

  /// Merge the store into the open list (v1.4.29): append messages
  /// that arrived while backgrounded, drop rows that expired or
  /// were deleted elsewhere, and refresh edited/deleted text in
  /// place. No scroll jump unless new messages arrive at the
  /// bottom while the user is already there.
  Future<void> _refreshFromStore() async {
    if (!mounted) return;
    final fresh = await ChatStore.instance.pruneExpired(
      widget.chat.id,
      _disappearingSecs,
    );
    if (!mounted) return;
    final known = _messages.map((m) => m.id).toSet();
    final added = fresh.where((m) => !known.contains(m.id)).toList();
    final removedIds = _messages
        .where((m) => !fresh.any((f) => f.id == m.id))
        .map((m) => m.id)
        .toSet();
    var changed = added.isNotEmpty || removedIds.isNotEmpty;
    for (final f in fresh) {
      final i = _messages.indexWhere((m) => m.id == f.id);
      if (i >= 0) {
        final m = _messages[i];
        if (m.text != f.text ||
            m.status != f.status ||
            m.deletedBy != f.deletedBy) {
          m.text = f.text;
          m.status = f.status;
          m.deletedBy = f.deletedBy;
          changed = true;
        }
      }
    }
    if (!changed) return;
    setState(() {
      _messages.removeWhere((m) => removedIds.contains(m.id));
      _messages.addAll(added);
      _messages.sort((a, b) => a.time.compareTo(b.time));
    });
    for (final m in added) {
      _scheduleDisappearing(m);
    }
    // v1.6.6 (Bug A): messages that landed while this chat was
    // backgrounded are on screen now — mark them read.
    _resyncReadReceipts();
    // v1.6.7: store statuses that landed while the socket was
    // down backfill the middle messages on reconnect refresh.
    _backfillFromNewestKnown();
    if (added.isNotEmpty) _scrollToBottom();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final r in _linkRecognizers.values) {
      r.dispose();
    }
    _linkRecognizers.clear();
    if (ChatService.currentOpenChatId == widget.chat.id) {
      ChatService.currentOpenChatId = null;
    }
    _incomingSub?.cancel();
    _ackSub?.cancel();
    _receiptSub?.cancel();
    _typingSub?.cancel();
    _signalSub?.cancel();
    _callHistorySub?.cancel();
    _presenceSub?.cancel();
    _disappearingSub?.cancel();
    _groupMetaSub?.cancel();
    _presenceTimer?.cancel();
    _presencePulse.dispose();
    // Do NOT dispose _live: ChatService is a shared singleton — the
    // Home screen still needs the connection after this screen pops.
    for (final t in _disappearingTimers.values) {
      t.cancel();
    }
    _disappearingTimers.clear();
    _input.removeListener(_onInputChanged);
    _input.dispose();
    _scroll.removeListener(_onScrollChanged);
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _acceptRequest() async {
    if (_accepting) return;
    _accepting = true;
    try {
      await FriendRequestStore.instance.accept(widget.chat.username);
      _live?.sendSystem(
        toUsername: widget.chat.username,
        kind: 'accept',
        clientMsgId: 'accept-${widget.chat.username}',
      );
      if (mounted) setState(() => _incomingRequest = false);
    } finally {
      _accepting = false;
    }
  }

  Future<void> _declineRequest() async {
    await FriendRequestStore.instance.decline(widget.chat.username);
    // v1.6.0 (Bug 1): tell the requester, like Home's decline.
    _live?.sendSystem(
      toUsername: widget.chat.username,
      kind: 'decline',
      clientMsgId: 'decline-${widget.chat.username}',
    );
    if (mounted) Navigator.pop(context);
  }

  void _comingSoon(String feature) {
    showInfoSnack(context, '$feature — coming soon.');
  }

  /// 1-1 call to the person in this chat. Groups and notes have no
  /// call yet — the buttons keep saying so there.
  Future<void> _startCall(bool isVideo) async {
    if (_isGroup) {
      // Group call (v1.4.12): small-group mesh, up to 4 members —
      // see GroupCallService. The old code showed "coming soon".
      if (widget.chat.groupId == null) return;
      if (!mounted) return;
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => GroupCallScreen(
            groupId: widget.chat.groupId!,
            groupName: _titleName,
            members: widget.chat.members,
            isVideo: isVideo,
            startAsCaller: true,
          ),
        ),
      );
      return;
    }
    if (_isNote) {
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
        // lastError carries the real reason (v1.1.24): 'No
        // connection…', 'Camera unavailable…', or the generic
        // mic/camera fallback. Never show a hardcoded message
        // that contradicts what CallService actually found.
        showInfoSnack(
          context,
          CallService.instance.lastError.isEmpty
              ? 'Could not start the call. Check mic/camera permission.'
              : CallService.instance.lastError,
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
  /// v1.6.23: the profile may return a pinned message id (the
  /// user tapped one in the Pinned-messages modal) — jump to it.
  Future<void> _openProfile() async {
    if (_isGroup || _isNote) return;
    final jumpId = await Navigator.push<String?>(
      context,
      MaterialPageRoute(
        builder: (_) => ProfileScreen(
          username: widget.chat.username,
          fromChat: true,
          // v1.9.10: seed the DP from the ChatItem Home built
          // (cached hasAvatar + saved file) so the first paint
          // shows the real photo, never the illustration.
          initialAvatarUrl: widget.chat.avatarUrl,
          initialAvatarPath: widget.chat.avatarPath,
        ),
      ),
    );
    if (jumpId != null && jumpId.isNotEmpty && mounted) {
      unawaited(_jumpToMessage(jumpId));
    }
  }

  /// Open the group info page (v1.6.23: same pinned-jump return
  /// as [_openProfile]).
  Future<void> _openGroupInfo() async {
    if (!_isGroup) return;
    final jumpId = await Navigator.push<String?>(
      context,
      MaterialPageRoute(builder: (_) => GroupInfoScreen(chat: widget.chat)),
    );
    // Group Info may have renamed the group / changed its photo /
    // members — refresh the header at once (v1.8.9), so the new
    // name and photo show without reopening the chat.
    if (mounted) unawaited(_refreshGroupMeta());
    if (jumpId != null && jumpId.isNotEmpty && mounted) {
      unawaited(_jumpToMessage(jumpId));
    }
  }

  Future<void> _send({bool schedule = false, DateTime? when}) async {
    final text = _input.text.trim();
    if (text.isEmpty) return;
    // v1.6.0 (Bug 3): clear the composer BEFORE any await — a
    // second tap/Enter in the await window used to re-read the
    // same text and send a duplicate request envelope.
    if (mounted) setState(() => _input.clear());
    if (schedule) {
      // Scheduled send is local-only — the server has no
      // scheduled-send endpoint yet; it stays pending on this phone.
      final quote = _replying == null ? null : _replyFieldsOf(_replying!);
      setState(() {
        _messages.add(
          ChatMessage(
            id: 'm${_messages.length + 1}',
            chatId: widget.chat.id,
            text: text,
            isMine: true,
            time: DateTime.now(),
            replyTo: quote?.text,
            replySenderName: quote?.senderName,
            replySenderIsMine: quote?.senderIsMine ?? false,
            replyKind: quote?.kind,
            replyId: quote?.id,
            isScheduled: true,
            scheduledFor: when,
          ),
        );
        _input.clear();
        _replying = null;
      });
      _scheduleDisappearing(_messages.last);
      _persist();
      _scrollToBottom(force: true);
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
      _scrollToBottom(force: true);
      return;
    }
    // Groups: text goes to the server, which fans it out to every
    // other member (live over their socket, or stored for delivery).
    if (_isGroup) {
      final quote = _replying == null ? null : _replyFieldsOf(_replying!);
      final token = AuthService.instance.token;
      // E2EE (v2.1.0): encrypt the text (+ quote) once per member
      // — the server fans the map out opaquely and never sees
      // plaintext. Plaintext fallback when nobody has a key yet
      // (members on an old app version).
      final me = (AuthService.instance.username ?? '').toLowerCase();
      final members = widget.chat.members
          .where((u) => u.toLowerCase() != me)
          .toList();
      final groupCipher = await E2eeService.instance.encryptGroupEnvelope(
        members,
        text,
        replyTo: quote?.text,
      );
      if (token != null && widget.chat.groupId != null) {
        try {
          await ApiClient().sendGroupMessage(
            token,
            widget.chat.groupId!,
            groupCipher?.map ?? text,
            // The quote rides INSIDE the map when encrypted — the
            // server must not also fan it out as plaintext.
            replyTo: groupCipher == null ? quote?.text : null,
            replySenderName: quote?.senderName,
            replySenderIsMine: quote?.senderIsMine ?? false,
            replyKind: quote?.kind,
            replyId: quote?.id,
          );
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
            replyTo: quote?.text,
            replySenderName: quote?.senderName,
            replySenderIsMine: quote?.senderIsMine ?? false,
            replyKind: quote?.kind,
            replyId: quote?.id,
            encrypted: groupCipher != null,
          ),
        );
        _input.clear();
        _replying = null;
      });
      _scheduleDisappearing(_messages.last);
      _persist();
      _scrollToBottom(force: true);
      return;
    }
    final store = FriendRequestStore.instance;
    // Replying to a request accepts it — the chat unlocks.
    if (_incomingRequest) {
      await _acceptRequest();
    }
    // First message to someone new is a REQUEST, not a free chat.
    // v2.0.6: await the store first — a not-yet-loaded store
    // reads every buddy as "not accepted" and the message goes
    // out as a request instead (the reported "buddy list e
    // thakar porew sms jacce na" bug).
    await store.load();
    final isRequest =
        !store.isAccepted(widget.chat.username) && !_incomingRequest;
    // send() ALWAYS returns a UUID id now: online it goes out at
    // once, offline it is queued in the SQLite outbox as Pending
    // and flushed in order on reconnect (ChatService). The bubble
    // shows immediately either way — never a lost message.
    final quote = _replying == null ? null : _replyFieldsOf(_replying!);
    final liveId = _live?.send(
      toUsername: widget.chat.username,
      text: text,
      kind: isRequest ? 'request' : 'message',
      chatId: widget.chat.id,
      replyTo: quote?.text,
      replySenderName: quote?.senderName,
      replySenderIsMine: quote?.senderIsMine ?? false,
      replyKind: quote?.kind,
      replyId: quote?.id,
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
          replyTo: quote?.text,
          replySenderName: quote?.senderName,
          replySenderIsMine: quote?.senderIsMine ?? false,
          replyKind: quote?.kind,
          replyId: quote?.id,
          // E2EE (v2.0.9): the lock shows exactly when the wire
          // copy is encrypted — kind 'message' with a ready peer
          // key. 'request' messages are never encrypted.
          encrypted:
              !isRequest &&
              E2eeService.instance.isReadyFor(widget.chat.username),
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
    _scrollToBottom(force: true);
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

  /// Send a media message (v1.4.2): the bubble appears at once with
  /// a small circular upload ring in its corner, then:
  /// 1. photos / drawings compress to lossy WebP (max 1280 px),
  ///    videos to Medium quality — smaller file, faster upload;
  /// 2. the compressed file uploads in 4 MB chunks and the ring
  ///    fills with real progress;
  /// 3. the envelope goes out with the media id.
  /// Note to self / groups skip the upload (local-only by design)
  /// but still get the compression.
  /// Keyboard image/GIF insertion (v1.4.26, preview first v1.4.36):
  /// Gboard's GIF button (and an image tapped in Gboard's
  /// clipboard) calls commitContent with the image bytes and/or a
  /// content:// URI. The image does NOT send at once — it opens
  /// the same PhotoEditorScreen preview the gallery photo flow
  /// uses, so the user can look at it, mark it up, add a caption
  /// and only then send (or cancel and send nothing).
  Future<void> _onKeyboardContentInserted(
    KeyboardInsertedContent content,
  ) async {
    if (!mounted) return;
    if (!content.mimeType.toLowerCase().startsWith('image/')) return;
    final now = DateTime.now();
    if (_lastInsertedUri == content.uri &&
        _lastInsertedAt != null &&
        now.difference(_lastInsertedAt!).inSeconds < 3) {
      return;
    }
    _lastInsertedUri = content.uri;
    _lastInsertedAt = now;
    Uint8List? bytes = content.hasData ? content.data : null;
    // Gboard GIFs usually carry the bytes; a bare content:// URI
    // (no bytes) is read through the native channel instead.
    bytes ??= await _readContentUri(content.uri);
    if (bytes == null || bytes.isEmpty) {
      if (mounted) {
        showInfoSnack(context, 'Could not insert that image.');
      }
      return;
    }
    await _previewInsertedImage(bytes, content.mimeType);
  }

  /// Long-press menu "Paste image" (v1.4.26, preview first
  /// v1.4.36): Flutter's Clipboard API only returns text, so an
  /// image copied to the clipboard is read through the native
  /// channel and opened in the photo preview instead of sending
  /// at once. No image on the clipboard → a plain note.
  Future<void> _pasteClipboardImage() async {
    if (!mounted) return;
    Map<String, dynamic>? res;
    try {
      res = await _clipboardChannel.invokeMapMethod<String, dynamic>(
        'getClipboardImage',
      );
    } catch (_) {
      res = null;
    }
    final bytes = res?['data'] as Uint8List?;
    final mime = res?['mime'] as String? ?? 'image/png';
    if (bytes == null || bytes.isEmpty) {
      if (mounted) {
        showInfoSnack(context, 'No image in the clipboard.');
      }
      return;
    }
    await _previewInsertedImage(bytes, mime);
  }

  /// Write inserted/pasted image bytes to app files and open the
  /// SAME photo preview the gallery/camera flow uses
  /// (v1.4.36 — before this the image sent at once with no chance
  /// to look at it, crop it, mark it or add a caption). The editor
  /// returns the file to send (the original, the cropped copy, or
  /// the marked-up copy) + caption; null = the user cancelled and
  /// nothing is sent.
  /// A GIF with no marks keeps its original file, so it still
  /// animates (see _sendMedia); drawing on a GIF flattens it to
  /// a still PNG, exactly like a marked-up gallery photo.
  Future<void> _previewInsertedImage(Uint8List bytes, String mimeType) async {
    if (!mounted) return;
    final ext = _extensionForMime(mimeType);
    final dir = await getApplicationDocumentsDirectory();
    final name = 'keyboard_${DateTime.now().millisecondsSinceEpoch}.$ext';
    final file = File('${dir.path}/media/$name');
    await file.create(recursive: true);
    await file.writeAsBytes(bytes);
    if (!mounted) return;
    // The keyboard must not pop back up over the preview.
    FocusScope.of(context).unfocus();
    final edited = await Navigator.push<PhotoEditResult?>(
      context,
      MaterialPageRoute(
        builder: (_) => PhotoEditorScreen(imagePath: file.path),
      ),
    );
    if (edited == null || !mounted) return;
    await _sendMedia(
      kind: MessageKind.image,
      filePath: edited.path,
      fileName: edited.path.split('/').last,
      caption: edited.caption,
    );
  }

  static String _extensionForMime(String mimeType) {
    switch (mimeType.toLowerCase()) {
      case 'image/gif':
        return 'gif';
      case 'image/jpeg':
      case 'image/jpg':
        return 'jpg';
      case 'image/webp':
        return 'webp';
      case 'image/bmp':
        return 'bmp';
      case 'image/tiff':
        return 'tif';
      case 'image/png':
      default:
        return 'png';
    }
  }

  /// Read a content:// URI (keyboard insert without bytes) through
  /// the native channel. Returns null when it cannot be read.
  Future<Uint8List?> _readContentUri(String uri) async {
    try {
      return await _clipboardChannel.invokeMethod<Uint8List>('readContentUri', {
        'uri': uri,
      });
    } catch (_) {
      return null;
    }
  }

  Future<void> _sendMedia({
    required MessageKind kind,
    required String filePath,
    String? fileName,
    String caption = '',
    int durationSec = 0,
    bool viewOnce = false,
    List<double> waveform = const [],
  }) async {
    // The keyboard must NOT pop back up after a media send
    // (v1.4.4): the text field loses focus the moment a send
    // starts, so the sheet/picker closing cannot refocus it.
    FocusScope.of(context).unfocus();
    final store = FriendRequestStore.instance;
    if (_incomingRequest) await _acceptRequest();
    await store.load();
    final isRequest =
        !_isNote &&
        !store.isAccepted(widget.chat.username) &&
        !_incomingRequest;
    final mediaKind = kind == MessageKind.drawing ? 'drawing' : kind.name;
    final isLive = !_isNote && !_isGroup;
    final tempId = 'm${DateTime.now().millisecondsSinceEpoch}';
    final isCompressible =
        kind == MessageKind.image ||
        kind == MessageKind.video ||
        kind == MessageKind.drawing;
    // The bubble goes in FIRST so the user sees it (and its progress
    // ring) while compression + upload run underneath.
    // Media never carried the reply before (v1.4.30 fix): replying
    // with a photo left the quote off the bubble and the reply bar
    // stuck in the composer.
    final quote = _replying == null ? null : _replyFieldsOf(_replying!);
    final placeholder = ChatMessage(
      id: tempId,
      chatId: widget.chat.id,
      text: caption,
      isMine: true,
      time: DateTime.now(),
      kind: kind,
      filePath: filePath,
      fileName: fileName,
      fileSizeBytes: await File(filePath).length().catchError((_) => 0),
      mediaKind: mediaKind,
      durationSec: durationSec,
      viewOnce: viewOnce,
      waveform: waveform,
      replyTo: quote?.text,
      replySenderName: quote?.senderName,
      replySenderIsMine: quote?.senderIsMine ?? false,
      replyKind: quote?.kind,
      replyId: quote?.id,
      // -2 = compressing (indeterminate ring); -1 = not uploading.
      uploadProgress: isCompressible && isLive ? -2 : -1,
      // Pending until the server acks the envelope. An offline
      // media message NEVER shows as sent: it never left the
      // phone (upload needs a connection), so it stays pending
      // and the bubble tap retries the send (see _retryMediaSend).
      // Note to self and groups are local-only by design and keep
      // showing as sent.
      isSending: isLive,
      status: isLive ? MessageStatus.pending : MessageStatus.sent,
      clientMsgId: tempId,
    );
    if (!mounted) return;
    setState(() {
      _messages.add(placeholder);
      _replying = null;
    });
    _scheduleDisappearing(placeholder);
    _persist();
    _scrollToBottom(force: true);

    // 1. Compress in place. The preview is the same picture, so the
    // swap is silent; only the file behind it gets smaller.
    // GIFs are NEVER compressed (v1.4.26): MediaCompress re-encodes
    // to lossy WebP, which keeps only the first frame and kills the
    // animation — a keyboard GIF must stay a GIF to animate in the
    // bubble (Image.file animates GIF bytes natively).
    var sendPath = filePath;
    final isGif = filePath.toLowerCase().endsWith('.gif');
    if (isCompressible && !isGif) {
      final File? compressed = kind == MessageKind.video
          ? await MediaCompress.compressVideo(File(filePath))
          : await MediaCompress.compressImage(File(filePath));
      if (compressed != null && mounted) {
        sendPath = compressed.path;
        placeholder.filePath = sendPath;
        placeholder.fileName = sendPath.split('/').last;
        placeholder.fileSizeBytes = await compressed.length();
        setState(() {});
        _persist();
      }
    }
    if (!mounted) return;

    // 2. Upload with real progress on the bubble's corner ring.
    String? mediaId;
    String? liveId;
    // E2EE media (v2.1.0): the per-file key material + its
    // encrypted wire string (filled below when the peer can
    // decrypt). Requests are never encrypted.
    String? mediaKeyMaterial;
    String? mediaKeyWire;
    if (isLive && _liveConnected) {
      final token = AuthService.instance.token;
      if (token != null) {
        try {
          final bytes = await File(sendPath).readAsBytes();
          // E2EE media (v2.1.0): when the peer can decrypt (key
          // cached + my key uploaded), the file is encrypted
          // BEFORE upload with a fresh per-file key — the server
          // stores ciphertext only, and the key itself rides
          // encrypted in the message envelope. A plaintext
          // upload happens only when E2EE is unavailable.
          List<int> uploadBytes = bytes;
          if (!isRequest &&
              E2eeService.instance.isReadyFor(widget.chat.username)) {
            final material =
                await E2eeService.generateMediaKeyMaterial();
            mediaKeyMaterial = material;
            mediaKeyWire = await E2eeService.instance.encryptMediaKeyFor(
              widget.chat.username,
              material,
            );
            if (mediaKeyWire != null) {
              uploadBytes = await E2eeService.encryptMediaBytes(
                bytes,
                material,
              );
              placeholder.mediaKey = mediaKeyMaterial;
              placeholder.encrypted = true;
              if (mounted) setState(() {});
            } else {
              // The key could not be encrypted (key fetch failed
              // between the check and now) — fall back to a
              // plaintext upload, like a plaintext message.
              mediaKeyMaterial = null;
            }
          }
          final uploadStartedAt = DateTime.now();
          placeholder.uploadProgress = 0;
          if (mounted) setState(() {});
          final uploaded = await ApiClient().uploadMedia(
            token: token,
            kind: mediaKind,
            bytes: uploadBytes,
            onProgress: (sent, total) {
              placeholder.uploadProgress = total > 0 ? sent / total : 0;
              placeholder.uploadSentBytes = sent;
              placeholder.uploadTotalBytes = total;
              final elapsed =
                  DateTime.now().difference(uploadStartedAt).inMilliseconds /
                  1000;
              placeholder.uploadSpeedBps = elapsed > 0 ? sent / elapsed : 0;
              if (mounted) setState(() {});
            },
          );
          mediaId = uploaded.$1;
          liveId = _live?.send(
            toUsername: widget.chat.username,
            text: caption,
            kind: isRequest ? 'request' : 'message',
            mediaId: mediaId,
            mediaKind: mediaKind,
            fileName: placeholder.fileName,
            viewOnce: viewOnce,
            waveform: waveform,
            durationSec: durationSec,
            clientMsgId: tempId,
            replyTo: placeholder.replyTo,
            replySenderName: placeholder.replySenderName,
            replySenderIsMine: placeholder.replySenderIsMine,
            replyKind: placeholder.replyKind,
            replyId: placeholder.replyId,
            mediaKeyWire: mediaKeyWire,
          );
          if (isRequest && liveId != null) {
            await store.markOutgoing(widget.chat.username);
            // v1.6.0 (Bug 2): the pending banner only goes up
            // AFTER the envelope actually sent — the old code set
            // it before upload, so an offline/failed media send
            // still claimed "Request sent" while the peer got
            // nothing.
            if (mounted) setState(() => _outgoingPending = true);
          }
        } catch (e) {
          if (mounted) {
            showInfoSnack(
              context,
              'Could not upload media — saved on this phone only.',
            );
          }
        } finally {
          placeholder.uploadProgress = -1;
          if (mounted) setState(() {});
        }
      }
    }
    // 2b. Groups (v1.4.37): media used to stay local-only — the
    // upload + fan-out never ran for groups, so members never got
    // the photo at all ("group media delivery is coming" was a
    // permanent lie). Upload, then fan the media id out with the
    // caption like a text message (server 0.6.12 carries
    // media_kind/media_id/file_name in the group envelope).
    if (_isGroup && mounted && widget.chat.groupId != null) {
      final token = AuthService.instance.token;
      if (token != null) {
        try {
          final bytes = await File(sendPath).readAsBytes();
          // E2EE media (v2.1.0): one map for all members — the
          // caption, the quote AND the file's key, each encrypted
          // per member. Build it BEFORE upload: a non-null map
          // means the file goes up as ciphertext.
          final me = (AuthService.instance.username ?? '').toLowerCase();
          final members = widget.chat.members
              .where((u) => u.toLowerCase() != me)
              .toList();
          final material = await E2eeService.generateMediaKeyMaterial();
          final groupCipher =
              await E2eeService.instance.encryptGroupEnvelope(
            members,
            caption,
            replyTo: placeholder.replyTo,
            mediaKeyMaterial: material,
          );
          final uploadBytes = groupCipher == null
              ? bytes
              : await E2eeService.encryptMediaBytes(bytes, material);
          if (groupCipher != null) {
            placeholder.mediaKey = material;
            placeholder.encrypted = true;
            if (mounted) setState(() {});
          }
          final uploaded = await ApiClient().uploadMedia(
            token: token,
            kind: mediaKind,
            bytes: uploadBytes,
          );
          mediaId = uploaded.$1;
          await ApiClient().sendGroupMessage(
            token,
            widget.chat.groupId!,
            groupCipher?.map ?? caption,
            // The quote rides INSIDE the map when encrypted.
            replyTo: groupCipher == null ? placeholder.replyTo : null,
            replySenderName: placeholder.replySenderName,
            replySenderIsMine: placeholder.replySenderIsMine,
            replyKind: placeholder.replyKind,
            replyId: placeholder.replyId,
            mediaKind: mediaKind,
            mediaId: mediaId,
            fileName: placeholder.fileName,
            durationSec: durationSec,
          );
        } catch (_) {
          if (mounted) {
            showInfoSnack(
              context,
              'Could not upload media — saved on this phone only.',
            );
          }
        }
      }
    }
    if (!mounted) return;
    if (mediaId != null) placeholder.mediaId = mediaId;
    placeholder.isSending = liveId != null || isLive;
    placeholder.status = liveId != null || isLive
        ? MessageStatus.pending
        : MessageStatus.sent;
    setState(() {});
    _persist();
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
    var file = File(m.filePath!);
    if (!await file.exists()) {
      if (mounted) {
        showInfoSnack(context, 'That file is no longer on this phone.');
      }
      return;
    }
    final mediaKind =
        m.mediaKind ??
        (m.kind == MessageKind.drawing ? 'drawing' : m.kind.name);
    // v1.6.4: the first send converts in _sendMedia, but a
    // message that failed before that (or was saved uncompressed)
    // must not upload the big original on retry — convert here
    // too. GIF / voice / document pass through untouched (the
    // converter returns null for them), and a file that is
    // already WebP / MP4 is left alone when it would not shrink.
    final converted = await MediaConvert.convertMediaFile(file, mediaKind);
    if (converted != null) {
      file = converted;
      m.filePath = converted.path;
      m.fileName = converted.path.split('/').last;
      m.fileSizeBytes = await converted.length();
      if (mounted) setState(() {});
      _persist();
    }
    try {
      final bytes = await file.readAsBytes();
      // The corner ring fills with real progress here too.
      final retryStartedAt = DateTime.now();
      m.uploadProgress = 0;
      if (mounted) setState(() {});
      final uploaded = await ApiClient().uploadMedia(
        token: token,
        kind: mediaKind,
        bytes: bytes,
        onProgress: (sent, total) {
          m.uploadProgress = total > 0 ? sent / total : 0;
          m.uploadSentBytes = sent;
          m.uploadTotalBytes = total;
          final elapsed =
              DateTime.now().difference(retryStartedAt).inMilliseconds / 1000;
          m.uploadSpeedBps = elapsed > 0 ? sent / elapsed : 0;
          if (mounted) setState(() {});
        },
      );
      m.uploadProgress = -1;
      final store = FriendRequestStore.instance;
      await store.load();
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
        durationSec: m.durationSec,
        replyTo: m.replyTo,
        replySenderName: m.replySenderName,
        replySenderIsMine: m.replySenderIsMine,
        replyKind: m.replyKind,
        replyId: m.replyId,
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
          replyTo: m.replyTo,
          replySenderName: m.replySenderName,
          replySenderIsMine: m.replySenderIsMine,
          replyKind: m.replyKind,
          replyId: m.replyId,
          isSending: true,
          status: MessageStatus.pending,
          clientMsgId: liveId,
        ),
      );
    } catch (_) {
      m.uploadProgress = -1;
      if (mounted) {
        setState(() {});
        showInfoSnack(
          context,
          'Could not send media — tap the message to try again.',
        );
      }
    }
  }

  /// In-app camera (v1.1.35): opens Buraq's own CameraScreen —
  /// never the phone's camera app. The captured photo then goes
  /// through the same copy → caption → send flow as a picked
  /// photo, so it is stored locally and shows offline.
  Future<void> _openCamera() async {
    FocusScope.of(context).unfocus();
    final path = await Navigator.push<String?>(
      context,
      MaterialPageRoute(builder: (_) => const CameraScreen()),
    );
    if (path == null || !mounted) return;
    final saved = await _copyToAppFiles(path, 'media');
    if (!mounted) return;
    final edited = await Navigator.push<PhotoEditResult?>(
      context,
      MaterialPageRoute(builder: (_) => PhotoEditorScreen(imagePath: saved)),
    );
    if (edited == null || !mounted) return;
    await _sendMedia(
      kind: MessageKind.image,
      filePath: edited.path,
      fileName: edited.path.split('/').last,
      caption: edited.caption,
    );
  }

  /// Photo / video gallery panel (v1.1.35, multi-select v1.4.4):
  /// a bottom sheet exactly 1/3 of the screen high with the
  /// phone's gallery grid (see media_gallery_panel.dart). Tapping
  /// selects (never sends at once); Preview / Send in the panel
  /// hands the whole selection back here, in grid order.
  void _showGalleryPanel({required bool video}) {
    // The keyboard must not come back after picking (v1.4.4):
    // the text field loses focus before the sheet opens.
    FocusScope.of(context).unfocus();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SizedBox(
        height: MediaQuery.of(context).size.height / 3,
        child: MediaGalleryPanel(
          type: video ? RequestType.video : RequestType.image,
          onPickMultiple: (entities) {
            Navigator.pop(ctx);
            unawaited(_sendPickedAssets(entities, video: video));
          },
          // Files edited in the full-screen preview (v1.4.44):
          // cropped / marked in the preview, so they are sent
          // directly here — never through the editor again.
          onPickEdited: (files, captions) {
            Navigator.pop(ctx);
            unawaited(_sendEditedFiles(files, captions, video: video));
          },
        ),
      ),
    );
  }

  /// Send a whole gallery selection, in grid order: one photo
  /// goes through the caption + mark editor as before; several
  /// photos or any videos send directly, one by one.
  Future<void> _sendPickedAssets(
    List<AssetEntity> entities, {
    required bool video,
  }) async {
    if (entities.isEmpty || !mounted) return;
    if (!video && entities.length == 1) {
      await _sendPickedAsset(entities.first, video: false);
      return;
    }
    for (final entity in entities) {
      final file = await entity.loadFile();
      if (file == null || !mounted) continue;
      final path = await _copyToAppFiles(file.path, 'media');
      if (!mounted) return;
      await _sendMedia(
        kind: video ? MessageKind.video : MessageKind.image,
        filePath: path,
        fileName: file.path.split('/').last,
      );
    }
  }

  /// Send files edited in the full-screen preview (v1.4.44):
  /// the preview already cropped / marked them and took the
  /// caption, so each file goes straight to _sendMedia — the
  /// editor must NOT open a second time for them.
  Future<void> _sendEditedFiles(
    List<File> files,
    Map<int, String> captions, {
    required bool video,
  }) async {
    if (files.isEmpty || !mounted) return;
    for (var i = 0; i < files.length; i++) {
      final path = await _copyToAppFiles(files[i].path, 'media');
      if (!mounted) return;
      await _sendMedia(
        kind: video ? MessageKind.video : MessageKind.image,
        filePath: path,
        fileName: files[i].path.split('/').last,
        caption: captions[i] ?? '',
      );
    }
  }

  /// Send one gallery asset picked from the panel above: copy it
  /// into app files (local-first, offline rule), photos go
  /// through the caption + mark editor like before, videos send
  /// at once (the panel only calls onPick after Preview / Send).
  Future<void> _sendPickedAsset(
    AssetEntity entity, {
    required bool video,
  }) async {
    final file = await entity.loadFile();
    if (file == null || !mounted) return;
    final path = await _copyToAppFiles(file.path, 'media');
    if (!mounted) return;
    if (video) {
      await _sendMedia(
        kind: MessageKind.video,
        filePath: path,
        fileName: file.path.split('/').last,
      );
      return;
    }
    final edited = await Navigator.push<PhotoEditResult?>(
      context,
      MaterialPageRoute(builder: (_) => PhotoEditorScreen(imagePath: path)),
    );
    if (edited == null || !mounted) return;
    await _sendMedia(
      kind: MessageKind.image,
      filePath: edited.path,
      fileName: edited.path.split('/').last,
      caption: edited.caption,
    );
  }

  /// Document (v2.5.9): the Document Manager — a list of every
  /// document on the phone (PDF, Office, CSV, …), newest first,
  /// with search — instead of the bare system file picker. The
  /// manager itself offers "Browse files…" for anything its scan
  /// cannot reach. The picked file is copied into the app files
  /// and sent exactly as before.
  Future<void> _pickDocument() async {
    FocusScope.of(context).unfocus();
    final path = await Navigator.push<String?>(
      context,
      MaterialPageRoute(builder: (_) => const DocumentPickerScreen()),
    );
    if (path == null || !mounted) return;
    final copied = await _copyToAppFiles(path, 'media');
    if (!mounted) return;
    await _sendMedia(
      kind: MessageKind.document,
      filePath: copied,
      fileName: path.split('/').last,
    );
  }

  Future<void> _openDrawing() async {
    FocusScope.of(context).unfocus();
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

  /// The voice bubble probed the audio file and found the real
  /// length (v1.4.41): heal the message in place and persist it,
  /// so the bubble shows the real duration on every later open
  /// instead of probing again. Only fills in a missing (0)
  /// duration — a sent duration is never overwritten.
  void _onVoiceDurationProbed(ChatMessage m, int secs) {
    if (secs <= 0 || m.durationSec > 0) return;
    m.durationSec = secs;
    if (mounted) setState(() {});
    _persist();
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
        replyTo: m.replyTo,
        replySenderName: m.replySenderName,
        replySenderIsMine: m.replySenderIsMine,
        replyKind: m.replyKind,
        replyId: m.replyId,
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
    if (_isGroup) {
      // Typing has no group channel server-side: tell every member
      // directly (v1.4.12). Their chat screen filters by membership.
      final me = AuthService.instance.username ?? '';
      for (final member in widget.chat.members) {
        if (member != me) _live?.sendTyping(member);
      }
      return;
    }
    _live?.sendTyping(widget.chat.username);
  }

  /// Tell the other members I read this group message (v1.4.12):
  /// a 'group-read' signal per member — the server has no
  /// group-receipt endpoint, so this is the receipt channel.
  void _sendGroupRead(ChatMessage m) {
    if (!_isGroup || _live == null) return;
    final me = AuthService.instance.username ?? '';
    for (final member in widget.chat.members) {
      if (member == me) continue;
      _live!.sendSignal(
        toUsername: member,
        payload: {
          'kind': 'group-read',
          'group_id': widget.chat.groupId,
          'msg_id': m.id,
          'by': me,
        },
      );
    }
  }

  /// Near the bottom of the list (v1.4.40, reversed v2.5.9): the
  /// list is reversed, so the bottom (latest message) is offset
  /// 0 — within 120 px of it, or no scrollable yet (fresh open —
  /// the list starts at the bottom anyway). Auto-scroll on
  /// arrivals only applies when this is true; otherwise the "new
  /// message" pill shows.
  bool _isNearBottom() {
    if (!_scroll.hasClients) return true;
    final pos = _scroll.position;
    if (!pos.hasContentDimensions) return true;
    return pos.pixels <= 120;
  }

  /// Hides the "new message" pill once the user scrolls back to
  /// the bottom themselves (v1.4.40). Only rebuilds when the flag
  /// actually changes — this fires on every scroll event.
  void _onScrollChanged() {
    if (!_showJumpToBottom) return;
    if (_isNearBottom() && mounted) {
      setState(() => _showJumpToBottom = false);
    }
  }

  /// Scroll to the latest message (v1.4.40).
  ///
  /// `force: true` — keyboard opening and my own sends: ALWAYS go
  /// to the bottom, even if I was reading old history.
  ///
  /// Default (arrivals, typing, call rows, background refresh):
  /// only when I am already near the bottom. If I am reading old
  /// history, do NOT yank the list — show the "new message ↓"
  /// pill instead, and let me tap it when I want to go down.
  void _scrollToBottom({bool force = false}) {
    if (!force &&
        (!_scroll.hasClients ||
            !_scroll.position.hasContentDimensions ||
            !_isNearBottom())) {
      if (mounted && _scroll.hasClients && !_showJumpToBottom) {
        setState(() => _showJumpToBottom = true);
      }
      return;
    }
    if (mounted && _showJumpToBottom) {
      setState(() => _showJumpToBottom = false);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        // Reversed list (v2.5.9): the bottom is offset 0.
        _scroll.animateTo(
          0.0,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  /// Entry jump (v1.6.0): after the initial history load, ALWAYS
  /// land on the latest message. The plain _scrollToBottom() is
  /// not enough here: it returns early (showing only the jump
  /// pill) when _isNearBottom() is false, and on entry the list
  /// has not laid out yet, so one attempt can land short — media
  /// still loading shifts maxScrollExtent afterwards. So: a forced
  /// jump now (post-frame) plus a second forced attempt ~300ms
  /// later, after images/layout settle. New arrivals while the
  /// user is reading old history are untouched — only the entry
  /// jump is forced.
  void _scrollToBottomOnEntry() {
    _scrollToBottom(force: true);
    Future.delayed(const Duration(milliseconds: 300), () {
      if (mounted) _scrollToBottom(force: true);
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

  /// Message selection (v1.4.2): long-press (or double-tap) a bubble
  /// selects it — the composer hides and an emoji row + an action
  /// bar (Edit / Delete / Copy) takes its place.
  /// There is no popup menu any more: React lives in the emoji row,
  /// Reply is a swipe, Forward is the small icon beside every bubble.
  void _selectMessage(ChatMessage m) {
    if (m.deletedBy != null) return;
    setState(() => _selected = m);
  }

  /// Reactions by BOTH people (v1.4.5): one emoji per person,
  /// keyed by username — tapping the same emoji again removes
  /// mine, tapping another swaps it. The legacy local-only
  /// reaction (stored under 'me') is replaced by my real
  /// username. Sent to the other phone as a 'react' envelope
  /// (1-1 only, like edit/delete — the server relays it opaquely,
  /// no server change); empty emoji clears my reaction.
  void _toggleReaction(ChatMessage m, String emoji) {
    final me = AuthService.instance.username ?? '';
    setState(() {
      m.reactions.remove('me');
      if (m.reactions[me] == emoji) {
        m.reactions.remove(me);
      } else {
        m.reactions[me] = emoji;
      }
      _selected = null;
    });
    _persist();
    if (!_isGroup && !_isNote && me.isNotEmpty) {
      _live?.send(
        toUsername: widget.chat.username,
        text: jsonEncode({'id': m.id, 'emoji': m.reactions[me] ?? ''}),
        kind: 'react',
      );
    }
  }

  /// Edit my own text message — NO time limit any more (v1.4.2).
  /// The new text is also sent to the other phone as an 'edit'
  /// envelope, so both sides see the edit (1-1 chats; groups and
  /// Note to self stay local-only, as before).
  ///
  /// Editor (v1.6.1): a modern bottom sheet instead of the bare
  /// AlertDialog — rounded top, drag handle, theme-aware grey
  /// text field, Cancel text button + filled app-blue Save.
  /// Autofocus, Cancel discards, Save saves — behaviour unchanged.
  void _editMessage(ChatMessage m) {
    if (!m.isMine || m.kind != MessageKind.text) return;
    final ctrl = TextEditingController(text: m.text);
    void save(BuildContext ctx) {
      final newText = ctrl.text.trim();
      if (newText.isEmpty) return;
      setState(() {
        m.text = newText;
        m.edited = true;
        _selected = null;
      });
      _persist();
      if (!_isGroup && !_isNote) {
        _live?.send(
          toUsername: widget.chat.username,
          text: jsonEncode({'id': m.id, 'text': newText}),
          kind: 'edit',
        );
      }
      Navigator.pop(ctx);
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        final isDark = Theme.of(ctx).brightness == Brightness.dark;
        // v1.6.1: % sizes — on a 360px phone: title 20, field
        // text 17, buttons 15.
        final titleSize = math.min(Responsive.wPct(ctx, 0.05), 20.0);
        final fieldSize = math.min(Responsive.wPct(ctx, 0.045), 17.0);
        final buttonSize = math.min(Responsive.wPct(ctx, 0.042), 16.0);
        return Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                Responsive.wPct(ctx, 0.05),
                Responsive.hPct(ctx, 0.012),
                Responsive.wPct(ctx, 0.05),
                Responsive.hPct(ctx, 0.025),
              ),
              child: SlideFadeIn(
                delay: const Duration(milliseconds: 40),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: math.min(Responsive.wPct(ctx, 0.11), 40.0),
                      height: math.max(Responsive.hPct(ctx, 0.006), 4.0),
                      decoration: BoxDecoration(
                        color: scheme.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    SizedBox(height: Responsive.hPct(ctx, 0.018)),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Edit message',
                            style: TextStyle(
                              fontSize: titleSize,
                              fontWeight: FontWeight.bold,
                              color: scheme.onSurface,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: Icon(
                            Icons.close_rounded,
                            size: math.min(Responsive.wPct(ctx, 0.06), 24.0),
                            color: scheme.onSurfaceVariant,
                          ),
                          tooltip: 'Cancel',
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                    SizedBox(height: Responsive.hPct(ctx, 0.012)),
                    TextField(
                      controller: ctrl,
                      autofocus: true,
                      maxLines: 4,
                      minLines: 3,
                      style: TextStyle(
                        fontSize: fieldSize,
                        color: scheme.onSurface,
                      ),
                      decoration: InputDecoration(
                        filled: true,
                        fillColor: isDark
                            ? AppColors.surfaceDark
                            : AppColors.surfaceLightLow,
                        // v1.6.2: visible 1px outline — the borderless
                        // #F6F6F6 fill on a white sheet was invisible.
                        border: OutlineInputBorder(
                          borderRadius: const BorderRadius.all(
                            Radius.circular(20),
                          ),
                          borderSide: BorderSide(color: scheme.outlineVariant),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: const BorderRadius.all(
                            Radius.circular(20),
                          ),
                          borderSide: BorderSide(color: scheme.outlineVariant),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: const BorderRadius.all(
                            Radius.circular(20),
                          ),
                          borderSide: BorderSide(
                            color: scheme.primary,
                            width: 1.5,
                          ),
                        ),
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: Responsive.wPct(ctx, 0.04),
                          vertical: Responsive.hPct(ctx, 0.018),
                        ),
                      ),
                    ),
                    SizedBox(height: Responsive.hPct(ctx, 0.02)),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          style: TextButton.styleFrom(
                            padding: EdgeInsets.symmetric(
                              horizontal: Responsive.wPct(ctx, 0.04),
                              vertical: Responsive.hPct(ctx, 0.014),
                            ),
                          ),
                          child: Text(
                            'Cancel',
                            style: TextStyle(
                              fontSize: buttonSize,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        SizedBox(width: Responsive.wPct(ctx, 0.02)),
                        // v1.7.0: shared pill — primary (confirm
                        // side; Cancel stays a quiet TextButton).
                        BuraqPillButton(
                          label: 'Save',
                          onPressed: () => save(ctx),
                          variant: BuraqPillVariant.primary,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// Delete for both (v1.4.2, replaces "Unsend"): my message becomes
  /// a tombstone on BOTH phones — "You deleted this message" here,
  /// "@me deleted this message" there — and the inbox preview shows
  /// the same line, so it is visible who deleted it. The 'delete'
  /// envelope rides the normal relay (server stores it for an
  /// offline peer, no server change needed). Groups: no cross-phone
  /// delete yet, so the row is disabled in the delete modal there.
  Future<void> _deleteForBoth(ChatMessage m) async {
    if (!m.isMine || _isGroup || _isNote) return;
    final me = AuthService.instance.username ?? '';
    setState(() {
      m.text = 'You deleted this message';
      m.deletedBy = me.isEmpty ? 'You' : me;
      m.reactions.clear();
      _selected = null;
    });
    _persist();
    // v1.6.23: a deleted message drops out of the pinned list
    // too — a tombstone must never stay pinned.
    unawaited(_pins?.unpin(m.id));
    _live?.send(
      toUsername: widget.chat.username,
      text: jsonEncode({'id': m.id}),
      kind: 'delete',
    );
  }

  /// Delete for me: removes the message from THIS phone only.
  /// v1.4.12 — this button did NOTHING visible: it removed the
  /// bubble from the in-memory list and then called [_persist],
  /// but [_persist] -> ChatStore.save -> LocalDb.saveMessages only
  /// INSERTS/REPLACES rows — it never deletes a row that is absent
  /// from the list. The message came straight back on the next
  /// load. The fix deletes the SQLite row itself (and its outbox
  /// row when it was still pending), so it stays gone; the other
  /// phone is never told, so their copy is unaffected.
  Future<void> _deleteForMe(ChatMessage m) async {
    setState(() {
      _messages.removeWhere((x) => x.id == m.id);
      _selected = null;
    });
    await ChatStore.instance.deleteMessage(m.id);
    // v1.6.23: a deleted message drops out of the pinned list too.
    unawaited(_pins?.unpin(m.id));
    if (m.clientMsgId != null) {
      await LocalDb.instance.removeFromOutbox(m.clientMsgId!);
    }
    if (mounted) showInfoSnack(context, 'Deleted for you only.');
  }

  /// Delete chooser (v1.4.24): the selection bar has ONE Delete
  /// button now; tapping it opens this modal with exactly two
  /// rows — "Delete for everyone" and "Delete for me". The sheet
  /// slides up and its rows stagger in (see
  /// [_DeleteOptionsSheet]); dismissing it slides it back down.
  /// Delete for everyone is only offered for my own 1-1 messages
  /// (the row is shown disabled otherwise, with the reason).
  /// The 'delete' frame rides ChatService.send, which enqueues it
  /// in the SQLite outbox first — so deleting while offline still
  /// reaches the other phone on reconnect (the server stores the
  /// envelope for an offline peer, as for edits).
  Future<void> _showDeleteOptions(ChatMessage m) async {
    final canDeleteBoth = m.isMine && !_isGroup && !_isNote;
    final result = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _DeleteOptionsSheet(canDeleteBoth: canDeleteBoth),
    );
    if (!mounted) return;
    if (result == 'everyone') {
      await _deleteForBoth(m);
    } else if (result == 'me') {
      await _deleteForMe(m);
    }
  }

  /// Copy the selected text message (v1.4.12): the long-press bar
  /// had no Copy at all. Text only — media/stickers have no text
  /// to copy.
  Future<void> _copyMessage(ChatMessage m) async {
    if (m.text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: m.text));
    if (mounted) {
      setState(() => _selected = null);
      // v1.6.1: copy feedback is the themed TOP toast, not the
      // bottom black SnackBar.
      showTopToast(context, 'Copied.');
    }
  }

  /// Retry a TEXT message stuck on Pending (v1.4.12): tapping a
  /// pending text bubble now resends it with the SAME client_msg_id
  /// (the server dedups on it, so it can never double-send) and
  /// kicks the socket + outbox flush. Media already had this on
  /// tap; text never did — a network-issue text just sat there.
  Future<void> _retryTextSend(ChatMessage m) async {
    if (_isGroup || _isNote) return;
    final live = _live;
    if (live == null) return;
    live.retryPending();
    live.send(
      toUsername: widget.chat.username,
      text: m.text,
      kind: 'message',
      clientMsgId: m.clientMsgId ?? m.id,
      chatId: widget.chat.id,
      replyTo: m.replyTo,
      replySenderName: m.replySenderName,
      replySenderIsMine: m.replySenderIsMine,
      replyKind: m.replyKind,
      replyId: m.replyId,
    );
    if (mounted) showInfoSnack(context, 'Retrying…');
  }

  /// Pin / unpin a message (v1.4.12 groups, v1.6.23 also 1-1):
  /// pins live in [ChatPins] — a per-chat list, newest first,
  /// surviving restarts and updates. The group banner shows the
  /// most recent pin until it is unpinned.
  Future<void> _togglePin(ChatMessage m) async {
    final pins = _pins ??= await ChatPins.load(
      widget.chat.id,
      groupId: widget.chat.groupId,
    );
    if (pins.isPinned(m.id)) {
      await pins.unpin(m.id);
      if (mounted) showInfoSnack(context, 'Unpinned.');
    } else {
      await pins.pin(
        PinnedMessage(
          messageId: m.id,
          // v1.4.42: media-kind label, never the raw kind name.
          text: previewLabelFor(m.text, m.mediaKind ?? m.kind.name),
          by: m.isMine
              ? 'You'
              : _isGroup
              ? _nicknameFor(_senderOf(m))
              : (_displayName ?? widget.chat.username),
          time: m.time,
          pinnedAt: DateTime.now(),
        ),
      );
      if (mounted) showInfoSnack(context, 'Pinned.');
    }
    if (mounted) {
      setState(() => _selected = null);
    }
  }

  /// Sender username of a group message, from its "@user: text"
  /// prefix (see [ChatScreen.messageFromLive]).
  String _senderOf(ChatMessage m) {
    final match = RegExp(r'^@([^:]+): ').firstMatch(m.text);
    return match?.group(1) ?? '';
  }

  /// Per-group nickname for a member (v1.4.12), or the username.
  String _nicknameFor(String username) {
    if (username.isEmpty) return username;
    return _groupMeta?.nicknames[username] ?? username;
  }

  /// Group bubble text with nicknames applied: "@user: text"
  /// becomes "@nickname: text" where a nickname is set.
  String _groupDisplayText(ChatMessage m) {
    if (!_isGroup) return m.text;
    final sender = _senderOf(m);
    if (sender.isEmpty) return m.text;
    final nick = _groupMeta?.nicknames[sender];
    if (nick == null || nick == sender) return m.text;
    return m.text.replaceFirst('@$sender: ', '@$nick: ');
  }

  /// Forward this message to another chat. The copy is really sent
  /// (live socket / offline outbox, same as a normal message) and
  /// saved in that chat's local history, so it is there when that
  /// chat is opened. Stickers forward as stickers.
  ///
  /// Picker (v1.6.1): a modern bottom sheet, not the bare centered
  /// SimpleDialog — preview card of what is being forwarded, live
  /// search, big home-style avatar rows with real photos, rows
  /// staggering in. The SEND below is untouched.
  Future<void> _forwardMessage(ChatMessage m) async {
    await FriendRequestStore.instance.load();
    // Black Hole (v2.7.2): a hidden contact is not a forward
    // target — the picker is a contacts list, and a hidden
    // contact shows NOWHERE. Forwarding into the vault chat
    // would also drop a message in unseen.
    final hidden = await BlackHoleService.loadHiddenChatIds();
    final usernames = <String>[
      ...FriendRequestStore.instance.accepted.where(
        (u) => !BlackHoleService.isUsernameHidden(hidden, u),
      ),
      for (final u in FriendRequestStore.instance.outgoingPending)
        if (!FriendRequestStore.instance.accepted.contains(u)) u,
    ];
    // Display-name overrides (same prefs key Home uses) + cached
    // profiles + saved avatar files, all local — one batch, so the
    // sheet opens with real names and photos, never initials-only
    // while a photo exists.
    final prefs = await SharedPreferences.getInstance();
    final profiles = await LocalDb.instance.getAllProfiles();
    final paths = await Future.wait(
      usernames.map((u) => AvatarCache.instance.localPath(u)),
    );
    String displayName(String u) =>
        prefs.getString('${ChatScreen.displayNameKeyPrefix}$u') ?? u;
    final targets = <_ForwardTarget>[
      const _ForwardTarget(
        name: 'Note to self',
        username: '',
        id: 'note-to-self',
      ),
      for (var i = 0; i < usernames.length; i++)
        _ForwardTarget(
          name: displayName(usernames[i]),
          username: usernames[i],
          id: 'live-${usernames[i]}',
          imageUrl: (profiles[usernames[i]]?.hasAvatar ?? false)
              ? ApiClient().avatarUrl(usernames[i])
              : null,
          imageFile: paths[i] != null ? File(paths[i]!) : null,
        ),
    ];
    if (!mounted) return;
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => _ForwardSheet(message: m, targets: targets),
    );
    if (picked == null || !mounted) return;
    final isSticker = m.kind == MessageKind.sticker;
    final isMedia =
        m.kind == MessageKind.image ||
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
      // E2EE media (v2.1.0): a forwarded file keeps its key —
      // re-encrypt the SAME material for the new peer. When the
      // new peer cannot decrypt it, the ciphertext id is useless
      // to them — drop it and re-upload the local plaintext file
      // as a fresh plaintext id below instead.
      String? fwdMediaKey;
      String? fwdMediaKeyWire;
      var fwdEncrypted = false;
      if (isMedia && mediaId != null && m.mediaKey != null) {
        fwdMediaKey = m.mediaKey;
        fwdMediaKeyWire = await E2eeService.instance.encryptMediaKeyFor(
          toUsername,
          m.mediaKey!,
        );
        if (fwdMediaKeyWire != null) {
          fwdEncrypted = true;
        } else {
          mediaId = null;
          fwdMediaKey = null;
        }
      }
      if (isMedia &&
          mediaId == null &&
          m.filePath != null &&
          await File(m.filePath!).exists()) {
        final token = AuthService.instance.token;
        if (token != null) {
          try {
            // v1.6.4: a forwarded file with no mediaId is a local
            // original — convert it to WebP / MP4 before uploading,
            // like a fresh send. Files that already uploaded reuse
            // their mediaId above and are never re-converted.
            // GIF / voice / document pass through untouched.
            var sendFile = File(m.filePath!);
            final converted = await MediaConvert.convertMediaFile(
              sendFile,
              mediaKind ?? m.kind.name,
            );
            if (converted != null) {
              sendFile = converted;
              fwd.filePath = converted.path;
              fwd.fileName = converted.path.split('/').last;
              fwd.fileSizeBytes = await converted.length();
            }
            final bytes = await sendFile.readAsBytes();
            // E2EE media (v2.1.0): encrypt the file before
            // upload when the new peer can decrypt it.
            List<int> uploadBytes = bytes;
            if (E2eeService.instance.isReadyFor(toUsername)) {
              final material =
                  await E2eeService.generateMediaKeyMaterial();
              fwdMediaKey = material;
              fwdMediaKeyWire =
                  await E2eeService.instance.encryptMediaKeyFor(
                toUsername,
                material,
              );
              if (fwdMediaKeyWire != null) {
                uploadBytes = await E2eeService.encryptMediaBytes(
                  bytes,
                  material,
                );
                fwdEncrypted = true;
              } else {
                fwdMediaKey = null;
              }
            }
            mediaId = (await ApiClient().uploadMedia(
              token: token,
              kind: mediaKind!,
              bytes: uploadBytes,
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
        durationSec: fwd.durationSec,
        mediaKeyWire: fwdMediaKeyWire,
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
          mediaKey: fwdMediaKey,
          encrypted: fwdEncrypted,
        ),
      );
    }
    if (mounted) showInfoSnack(context, 'Forwarded.');
  }

  /// Sticker packs (v1.1.35): REAL sticker images, not emojis.
  /// The sticker button opens THIS panel — the old emoji grid is
  /// gone from the sticker path entirely. (There is no separate
  /// emoji button in the composer; emojis come from the keyboard.)
  /// Each pack is a tab in the panel; the built-in "Tabut Faces"
  /// pack ships as bundled PNG assets under
  /// assets/stickers/default/, so it works fully offline on both
  /// phones. "Tabut Animated" (v1.6.22) is the second pack:
  /// animated WebP faces in the same flat style, under
  /// assets/stickers/animated/. More packs plug in here as new
  /// entries — the record carries the ref pack id and the file
  /// extension, so the picker, the ref and the render path all
  /// follow the same record.
  static const _stickerPacks = [
    (
      name: 'Tabut Faces',
      pack: 'default',
      ext: 'png',
      stickers: <String>[
        'happy',
        'laugh',
        'love',
        'cool',
        'wow',
        'sad',
        'angry',
        'sleepy',
        // 8 more (v1.4.8): cry, wink, think, party, shy, kiss,
        // dizzy, plead — same flat style, drawn in code.
        'cry',
        'wink',
        'think',
        'party',
        'shy',
        'kiss',
        'dizzy',
        'plead',
      ],
    ),
    (
      name: 'Tabut Animated',
      pack: 'animated',
      ext: 'webp',
      stickers: <String>[
        'happy',
        'laugh',
        'love',
        'wow',
        'cry',
        'angry',
        'party',
        'sleepy',
      ],
    ),
    (
      // Animated cats (v2.5.9): orange cat faces, drawn in code
      // (tools/gen_animal_stickers.py) — animated WebP, same flat
      // style as the faces packs. Every name also exists in the
      // default pack, so the static face is the fallback.
      name: 'Cats',
      pack: 'cats',
      ext: 'webp',
      stickers: <String>[
        'happy',
        'laugh',
        'love',
        'sleepy',
        'angry',
        'cry',
      ],
    ),
    (
      // Animated mice (v2.5.9): grey mouse faces, same generator
      // and style as the cats — animated WebP.
      name: 'Mice',
      pack: 'mice',
      ext: 'webp',
      stickers: <String>[
        'happy',
        'laugh',
        'love',
        'wow',
        'sleepy',
        'party',
      ],
    ),
  ];

  /// The bundled asset for a sticker of a pack: the extension
  /// comes from the pack's own record (v2.5.9 — the old code
  /// hard-coded webp for 'animated' only, so new webp packs
  /// would have resolved to .png). Unknown pack: png.
  static String _stickerAsset(String pack, String name) {
    var ext = 'png';
    for (final p in _stickerPacks) {
      if (p.pack == pack) {
        ext = p.ext;
        break;
      }
    }
    return 'assets/stickers/$pack/$name.$ext';
  }

  /// A sticker reference, stored in the message text:
  /// `sticker:PACK:NAME`. Both phones have the bundled packs,
  /// so the ref renders offline with no download.
  static String _stickerRef(String pack, String name) => 'sticker:$pack:$name';

  /// The (pack, name) behind a ref, or null for anything that is
  /// not a sticker ref (v1.6.22). The render path needs the pack
  /// to pick the right asset directory. Delegates to the shared
  /// helper in models.dart (v1.4.37), which also strips a group
  /// '@sender: ' prefix — the old local check failed on group
  /// stickers for exactly that reason, so they rendered as raw
  /// "sticker:..." text.
  static ({String pack, String name})? _stickerRefParts(String text) =>
      stickerPackAndNameFromRef(text);

  /// The sticker image for a bubble (v1.6.22): the pack's bundled
  /// asset, 140x140 like the static pack. If an animated asset
  /// is missing (older APK, bad bundle), the SAME-NAMED static
  /// face from the default pack renders instead — every animated
  /// name exists there (v2.5.9: the cats and mice packs were
  /// named to match it) — and only if that is missing too does
  /// the neutral placeholder icon show. A sticker NEVER falls
  /// through to raw "sticker:..." text.
  Widget _buildStickerImage(String pack, String name, Color fg) {
    Widget placeholder() => Container(
      width: 140,
      height: 140,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: fg.withOpacity(0.12),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Icon(
        Icons.emoji_emotions_rounded,
        size: 56,
        color: fg.withOpacity(0.5),
      ),
    );
    return Image.asset(
      _stickerAsset(pack, name),
      width: 140,
      height: 140,
      errorBuilder: (_, __, ___) => pack == 'default'
          ? placeholder()
          : Image.asset(
              _stickerAsset('default', name),
              width: 140,
              height: 140,
              errorBuilder: (_, __, ___) => placeholder(),
            ),
    );
  }

  void _showStickerPicker() {
    FocusScope.of(context).unfocus();
    var packIndex = 0;
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final pack = _stickerPacks[packIndex];
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Pack tabs (v2.5.9: four packs now — the row
                  // scrolls horizontally so it cannot overflow a
                  // narrow phone).
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < _stickerPacks.length; i++)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ChoiceChip(
                              label: Text(_stickerPacks[i].name),
                              selected: packIndex == i,
                              onSelected: (_) =>
                                  setSheetState(() => packIndex = i),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  // Fixed height: the old shrinkWrap grid inside a
                  // bottom sheet could collapse to zero height on
                  // some phones, so the stickers never showed at
                  // all. A missing asset now falls back to its name
                  // instead of a blank cell.
                  SizedBox(
                    height: 220,
                    child: GridView.builder(
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 4,
                            crossAxisSpacing: 12,
                            mainAxisSpacing: 12,
                          ),
                      itemCount: pack.stickers.length,
                      itemBuilder: (context, i) {
                        final name = pack.stickers[i];
                        return GestureDetector(
                          onTap: () {
                            Navigator.pop(ctx);
                            _sendSticker(_stickerRef(pack.pack, name));
                          },
                          child: Image.asset(
                            _stickerAsset(pack.pack, name),
                            errorBuilder: (_, __, ___) => Center(
                              child: Text(
                                name,
                                style: const TextStyle(fontSize: 11),
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// Send a sticker for real: a sticker message (mediaKind
  /// 'sticker', no upload — the text IS the sticker ref, so the
  /// other phone renders the same bundled image). Saved locally
  /// and sent over the live socket like any message; offline it
  /// queues in the outbox like any text message.
  Future<void> _sendSticker(String sticker) async {
    // Stickers never cleared the reply bar before (v1.4.30 fix):
    // replying to a message with a sticker left "Replying to…"
    // stuck in the composer.
    final quote = _replying == null ? null : _replyFieldsOf(_replying!);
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
            replyTo: quote?.text,
            replySenderName: quote?.senderName,
            replySenderIsMine: quote?.senderIsMine ?? false,
            replyKind: quote?.kind,
            replyId: quote?.id,
          ),
        );
        _replying = null;
      });
      _scheduleDisappearing(_messages.last);
      _persist();
      _scrollToBottom(force: true);
      return;
    }
    if (_isGroup) {
      final token = AuthService.instance.token;
      // E2EE (v2.1.0): the sticker ref is a text message — it rides
      // the group map like any other text (the sticker art itself
      // is bundled in the app, not uploaded).
      final me = (AuthService.instance.username ?? '').toLowerCase();
      final members = widget.chat.members
          .where((u) => u.toLowerCase() != me)
          .toList();
      final groupCipher = await E2eeService.instance.encryptGroupEnvelope(
        members,
        sticker,
        replyTo: quote?.text,
      );
      if (token != null && widget.chat.groupId != null) {
        try {
          await ApiClient().sendGroupMessage(
            token,
            widget.chat.groupId!,
            groupCipher?.map ?? sticker,
            replyTo: groupCipher == null ? quote?.text : null,
            replySenderName: quote?.senderName,
            replySenderIsMine: quote?.senderIsMine ?? false,
            replyKind: quote?.kind,
            replyId: quote?.id,
            // Group stickers (v1.4.37, server 0.6.12): without
            // media_kind the server fanned the ref out as plain
            // text and members saw raw "sticker:...".
            mediaKind: 'sticker',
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
            replyTo: quote?.text,
            replySenderName: quote?.senderName,
            replySenderIsMine: quote?.senderIsMine ?? false,
            replyKind: quote?.kind,
            replyId: quote?.id,
            encrypted: groupCipher != null,
          ),
        );
        _replying = null;
      });
      _scheduleDisappearing(_messages.last);
      _persist();
      _scrollToBottom(force: true);
      return;
    }
    final store = FriendRequestStore.instance;
    if (_incomingRequest) await _acceptRequest();
    await store.load();
    final isRequest =
        !store.isAccepted(widget.chat.username) && !_incomingRequest;
    final liveId = _live?.send(
      toUsername: widget.chat.username,
      text: sticker,
      kind: isRequest ? 'request' : 'message',
      mediaKind: 'sticker',
      chatId: widget.chat.id,
      replyTo: quote?.text,
      replySenderName: quote?.senderName,
      replySenderIsMine: quote?.senderIsMine ?? false,
      replyKind: quote?.kind,
      replyId: quote?.id,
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
          replyTo: quote?.text,
          replySenderName: quote?.senderName,
          replySenderIsMine: quote?.senderIsMine ?? false,
          replyKind: quote?.kind,
          replyId: quote?.id,
          isSending: true,
          status: MessageStatus.pending,
          clientMsgId: liveId,
        ),
      );
      _replying = null;
    });
    _scheduleDisappearing(_messages.last);
    _persist();
    _scrollToBottom(force: true);
  }

  /// Attachment sheet (v1.1.35, Camera tile removed v1.4.2): a GRID
  /// of large icon tiles — 3 columns, each tile a big rounded icon
  /// with its label underneath. The camera lives ONLY on the
  /// composer's camera button outside this sheet (two camera icons
  /// was confusing), so there is no Camera tile here any more.
  void _showAttachments() {
    FocusScope.of(context).unfocus();
    final tiles = <_AttachmentTile>[
      _AttachmentTile(
        icon: Icons.photo_rounded,
        label: 'Photo',
        onTap: () => _showGalleryPanel(video: false),
      ),
      _AttachmentTile(
        icon: Icons.videocam_rounded,
        label: 'Video',
        onTap: () => _showGalleryPanel(video: true),
      ),
      _AttachmentTile(
        icon: Icons.brush_rounded,
        label: 'Drawing',
        onTap: _openDrawing,
      ),
      _AttachmentTile(
        icon: Icons.insert_drive_file_rounded,
        label: 'Document',
        onTap: _pickDocument,
      ),
      _AttachmentTile(
        icon: Icons.emoji_emotions_rounded,
        label: 'Sticker',
        onTap: _showStickerPicker,
      ),
    ];
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(context).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
            child: GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                crossAxisSpacing: 16,
                mainAxisSpacing: 16,
                childAspectRatio: 1.05,
              ),
              itemCount: tiles.length,
              itemBuilder: (context, i) {
                final tile = tiles[i];
                return InkWell(
                  onTap: () {
                    Navigator.pop(ctx);
                    tile.onTap();
                  },
                  borderRadius: BorderRadius.circular(20),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 64,
                        height: 64,
                        decoration: BoxDecoration(
                          color: scheme.primaryContainer,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Icon(
                          tile.icon,
                          size: 32,
                          color: scheme.onPrimaryContainer,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(tile.label, style: const TextStyle(fontSize: 13)),
                    ],
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  /// "1.2 MB/s" / "850 KB/s" — the live transfer speed (v1.4.5).
  String _formatSpeed(double bps) {
    if (bps <= 0) return '…';
    if (bps >= 1024 * 1024) {
      return '${(bps / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bps >= 1024) return '${(bps / 1024).toStringAsFixed(0)} KB/s';
    return '${bps.toStringAsFixed(0)} B/s';
  }

  /// "2.4 MB / 8.0 MB • 1.2 MB/s" — the amount transferred so far
  /// plus the speed; the total is omitted when unknown (v1.4.5).
  String _progressLabel(int done, int total, double speedBps) {
    final amount = total > 0
        ? '${_formatSize(done)} / ${_formatSize(total)}'
        : _formatSize(done);
    return '$amount • ${_formatSpeed(speedBps)}';
  }

  String _formatDuration(int seconds) {
    final min = seconds ~/ 60;
    final sec = seconds % 60;
    return '$min:${sec.toString().padLeft(2, '0')}';
  }

  /// True while this message's file is still compressing / uploading
  /// (v1.4.2, fixed v1.4.7): my media with no server media id yet
  /// and a live uploadProgress value. The sentinels are -2 =
  /// compressing, 0..1 = uploading — but -1 means NOT uploading,
  /// and `>= -2` wrongly caught it, so every own text / sticker
  /// bubble showed "Compressing…" forever.
  bool _isUploading(ChatMessage m) =>
      m.isMine &&
      m.mediaId == null &&
      (m.uploadProgress == -2 || m.uploadProgress >= 0);

  /// Small dark chip with the file size (and duration for video),
  /// overlaid on a media bubble corner (v1.4.2).
  Widget _sizeChip(int bytes, int? durationSec) {
    final label = durationSec != null && durationSec > 0
        ? '${_formatSize(bytes)} • ${_formatDuration(durationSec)}'
        : _formatSize(bytes);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: const TextStyle(color: Colors.white, fontSize: 11),
      ),
    );
  }

  /// Upload status row (v1.4.2, amount + speed v1.4.5): ring +
  /// "2.4 MB / 8.0 MB • 1.2 MB/s" / "Compressing…" text.
  Widget _uploadStatusRow(ChatMessage m, Color fg) {
    final p = m.uploadProgress;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            value: p >= 0 ? p : null,
            color: fg,
          ),
        ),
        const SizedBox(width: 6),
        Text(
          p >= 0
              ? _progressLabel(
                  m.uploadSentBytes,
                  m.uploadTotalBytes,
                  m.uploadSpeedBps,
                )
              : 'Compressing…',
          style: TextStyle(fontSize: 11, color: fg.withOpacity(0.8)),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = chatScheme(context);
    final bubbleMine = AppColors.ownBubble;
    // v1.6.6: the seen marker is computed ONCE here (see
    // _lastReadMessageId) and handed to each bubble — never
    // re-scanned per bubble.
    final lastReadId = _lastReadMessageId();
    final width = Responsive.widthOf(context);
    final narrow = width < 400;
    final narrowInput = width < 380;
    // Header avatar (v1.1.35): before the live load finishes,
    // Home's ChatItem values; after it, the live values rule.
    final headerAvatarUrl = _peerAvatarLoaded
        ? (_peerHasAvatar ? _peerAvatarUrl : null)
        : (_peerAvatarUrl ?? widget.chat.avatarUrl);
    final headerAvatarPath = _peerAvatarLoaded
        ? _peerAvatarPath
        : (_peerAvatarPath ?? widget.chat.avatarPath);
    return Scaffold(
      // Signal dark chat background (#1B1B1B) in dark mode.
      // Light mode: a light PURPLE chat background (v1.4.4) —
      // clearly purple, not white any more.
      backgroundColor: Theme.of(context).brightness == Brightness.dark
          ? AppColors.pageDark
          : AppColors.chatBackgroundLight,
      appBar: AppBar(
        // Back button (48) + avatar (32/36) = 84 max. The old 72/88
        // was too narrow, so Flutter drew the red OVERFLOWED strip
        // over the avatar on small phones.
        // v1.4.29: titleSpacing 0 — the default 16px gap plus the
        // leading slack left a big empty gap between the DP and
        // the name; the name now sits close to the avatar.
        // v1.4.31: the DP grew (radius 20/22), so the leading
        // width grew with it (back 48 + avatar 40/44 + slack).
        titleSpacing: 0,
        leadingWidth: narrow ? 92 : 98,
        leading: Row(
          children: [
            BackButton(
              // Back first clears a message selection (v1.4.2),
              // then leaves the chat.
              onPressed: () {
                if (_selected != null) {
                  setState(() => _selected = null);
                } else {
                  Navigator.maybePop(context);
                }
              },
            ),
            if (_isGroup)
              GestureDetector(
                // Tap the group photo to open it full screen
                // (v1.9.4) — Back + Save. The name next to it
                // still opens the group info page.
                onTap: () => openProfilePhotoViewer(
                  context,
                  displayName: _titleName,
                  imageUrl: _groupPhotoUrl ?? widget.chat.avatarUrl,
                  avatarKey: widget.chat.groupId,
                ),
                // Group photo (v1.8.9): the same GroupAvatar the
                // chat list and the group profile use — server
                // photo when the group has one, else the teal +
                // group icon. The old CircleAvatar here was one of
                // the three different renderings.
                child: GroupAvatar(
                  imageUrl: _groupPhotoUrl ?? widget.chat.avatarUrl,
                  radius: narrow ? 16 : 18,
                  avatarKey: widget.chat.groupId,
                ),
              )
            else
              GestureDetector(
                // Tap the avatar to open the photo full screen
                // (v1.9.4) — Back + Save. The name next to it
                // still opens this person's profile. Notes have
                // no username, so the DP is not tappable there.
                onTap: _isNote
                    ? null
                    : () => openProfilePhotoViewer(
                        context,
                        displayName: _titleName,
                        imageUrl: headerAvatarUrl,
                        imageFile: headerAvatarPath != null
                            ? File(headerAvatarPath)
                            : null,
                        avatarKey: widget.chat.username,
                      ),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    UserAvatar(
                      name: _titleName,
                      color: widget.chat.avatarColor,
                      // v1.4.31: the DP is a bit bigger (was 16/18).
                      radius: narrow ? 20 : 22,
                      // The presence dot is drawn below (green pulse
                      // / grey), not UserAvatar's green one.
                      online: false,
                      // The peer's real photo when there is one
                      // (v1.1.35): the saved file wins (offline),
                      // else the network URL; the assigned built-in
                      // illustration is only the fallback (v1.9.3).
                      avatarKey: widget.chat.username,
                      imageUrl: headerAvatarUrl,
                      imageFile: headerAvatarPath != null
                          ? File(headerAvatarPath)
                          : null,
                    ),
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: _presenceDotWidget(),
                    ),
                  ],
                ),
              ),
          ],
        ),
        // Tap the name to visit this person's profile — the same
        // page as tapping the avatar. Groups open the group info
        // page (v1.4.12: members, admin, media, mute, leave);
        // notes have no profile, so the title is not tappable there.
        title: GestureDetector(
          onTap: _isNote
              ? null
              : _isGroup
              ? _openGroupInfo
              : _openProfile,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _titleName,
                style: const TextStyle(fontSize: 16),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              // Presence (v1.4.31, 1-1 only): "Online" in green,
              // or "Last seen 11:37 PM" in the muted colour,
              // under the name — WhatsApp-style. Nothing shows
              // when the peer was never seen (no wrong time).
              if (!_isNote && !_isGroup && _presenceLabel != null)
                Text(
                  _presenceLabel!,
                  style: TextStyle(
                    fontSize: 12,
                    color: _peerOnline
                        ? (Theme.of(context).brightness == Brightness.dark
                              ? AppColors.onlineGreen
                              : Colors.green.shade700)
                        : Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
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
          // Disappearing-messages badge (v1.4.2, smaller in
          // v2.0.6 — the 34px circle dominated the header): a
          // 26px circle with the same 1D / 1h / 1min / 30s text.
          if (_disappearingSecs > 0)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Tooltip(
                message: 'Delete message: $_disappearingLabel',
                child: Container(
                  width: 26,
                  height: 26,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: scheme.primaryContainer,
                  ),
                  child: Text(
                    _disappearingShort,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: scheme.onPrimaryContainer,
                    ),
                  ),
                ),
              ),
            ),
          // Audio + video call, always visible — except Note to
          // self (v1.4.7): you cannot call yourself, so the two
          // buttons are hidden there.
          if (!_isNote) ...[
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
          ],
          // No 3-dot menu here any more (v1.1.14): Rename and
          // Disappearing messages live on the person's Profile
          // page instead. Call buttons stay (except Note to self).
        ],
      ),
      body: Column(
        children: [
          // Pinned message (v1.4.12, multi-pin v1.6.23, groups):
          // the MOST RECENT pin stays at the top of the chat
          // until unpinned. Tap it to jump to the message, X to
          // unpin it.
          if (_isGroup && _pins?.latest != null)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  const Icon(Icons.push_pin_rounded, size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: GestureDetector(
                      onTap: () =>
                          unawaited(_jumpToMessage(_pins!.latest!.messageId)),
                      child: Text(
                        '${_pins!.latest!.by}: ${_pins!.latest!.text}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: () async {
                      final latest = _pins?.latest;
                      if (latest == null) return;
                      await _pins!.unpin(latest.messageId);
                      if (mounted) setState(() {});
                    },
                    tooltip: 'Unpin',
                  ),
                ],
              ),
            ),
          // Current 1-1 call banner (v1.4.12): while a call is
          // active, the inbox shows this pill so the user can jump
          // back to the live call instead of losing it.
          ValueListenableBuilder<CallStatus>(
            valueListenable: CallService.instance.status,
            builder: (context, status, _) {
              if (status != CallStatus.calling &&
                  status != CallStatus.connected) {
                return const SizedBox.shrink();
              }
              return ValueListenableBuilder<Duration>(
                valueListenable: CallService.instance.elapsed,
                builder: (context, elapsed, _) => CurrentCallBanner(
                  peerName: CallService.instance.peerDisplayName.isNotEmpty
                      ? CallService.instance.peerDisplayName
                      : CallService.instance.peerUsername,
                  elapsed: elapsed,
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const CallScreen()),
                  ),
                ),
              );
            },
          ),
          // No warning banner here any more — the user asked for no
          // extra text at the top of every chat. Upload progress
          // lives on the sending bubble now (v1.4.2), and the
          // disappearing timer is a circle in the AppBar.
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
                          // v1.7.0: shared pills — Accept primary,
                          // Decline neutral.
                          BuraqPillButton(
                            label: 'Accept',
                            onPressed: _acceptRequest,
                            variant: BuraqPillVariant.primary,
                          ),
                          const SizedBox(width: 8),
                          BuraqPillButton(
                            label: 'Decline',
                            onPressed: _declineRequest,
                            variant: BuraqPillVariant.neutral,
                          ),
                        ],
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 800),
                child: Stack(
                  children: [
                    _messages.isEmpty
                        ? EmptyState(
                            useLogo: true,
                            title: _isNote ? 'No notes yet' : 'No messages yet',
                            subtitle: _isNote
                                ? 'Write yourself a note — it stays on this phone.'
                                : 'Say hi to start the chat.',
                          )
                        : ListView.builder(
                            controller: _scroll,
                            // Reversed (v2.5.9): index 0 is the
                            // LATEST message and offset 0 is the
                            // bottom — so a chat with only a few
                            // messages sits at the BOTTOM above the
                            // composer, WhatsApp-style, instead of
                            // floating at the top with a big empty
                            // gap below it (the "msg upore" bug the
                            // user filmed: two messages at the top,
                            // empty screen under them). The typing
                            // bubble is index 0 (below the latest
                            // message) and "Load earlier messages"
                            // is the last index (oldest end).
                            reverse: true,
                            padding: const EdgeInsets.all(12),
                            // +1 for "Load earlier messages" when older
                            // history exists in SQLite (pagination cap).
                            itemCount:
                                _messages.length +
                                (_typing ? 1 : 0) +
                                (_messages.length < _totalCount ? 1 : 0),
                            itemBuilder: (context, i) {
                              if (_typing && i == 0) {
                                return _TypingBubble(
                                  label: _isGroup ? _typingUser : null,
                                );
                              }
                              final miFromEnd =
                                  i - (_typing ? 1 : 0);
                              if (miFromEnd < _messages.length) {
                                final mi =
                                    _messages.length - 1 - miFromEnd;
                                return Container(
                                  // Tap-to-jump target (v1.4.30): the
                                  // quote box scrolls to this key.
                                  key: _bubbleKeys.putIfAbsent(
                                    _messages[mi].id,
                                    () => GlobalKey(),
                                  ),
                                  child: _bubble(
                                    _messages[mi],
                                    bubbleMine,
                                    isLastRead: _messages[mi].id == lastReadId,
                                  ),
                                );
                              }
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
                            },
                          ),
                    // Emoji reactions, centred on the screen
                    // (v1.4.4): the row floats in the middle of the
                    // chat, not at the bottom. Tapping anywhere
                    // outside the pill closes the selection; the
                    // pill itself reacts at once.
                    if (_selected != null)
                      Positioned.fill(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => setState(() => _selected = null),
                          child: Center(child: _emojiRow(scheme)),
                        ),
                      ),
                    // "New messages ↓" pill (v1.4.40): while the user
                    // is reading old history, arrivals do NOT yank
                    // the list — this pill floats above the composer
                    // instead, and tapping it jumps to the bottom.
                    if (_showJumpToBottom && _selected == null)
                      Positioned(
                        bottom: 8,
                        left: 0,
                        right: 0,
                        child: Center(
                          // v1.7.0: shared pill — neutral (was
                          // tonalIcon; same floating pill, one design).
                          child: BuraqPillButton(
                            icon: Icons.arrow_downward_rounded,
                            label: 'New messages',
                            onPressed: () => _scrollToBottom(force: true),
                            variant: BuraqPillVariant.neutral,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          // Replying bar (v1.4.30): same WhatsApp-style quote as
          // the bubble — coloured left border, bold sender name,
          // quoted text — instead of the plain "Replying to:" line.
          if (_replying != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              child: Row(
                children: [
                  Expanded(child: _composerQuote(_replying!)),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () => setState(() => _replying = null),
                  ),
                ],
              ),
            ),
          // Message selected (v1.4.2, v1.4.4, v1.4.24): the
          // composer hides and the selection bar takes its place
          // — Edit / Delete / Copy. The emoji row floats in the
          // middle of the screen (see the Stack around the list).
          if (_selected != null)
            _selectionBar(scheme)
          else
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
                                  Theme.of(context).brightness ==
                                      Brightness.dark
                                  ? AppColors.otherBubbleDark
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
                                      // Keyboard GIF/image insertion
                                      // (v1.4.26): without this the
                                      // keyboard refuses images with
                                      // "app does not support images
                                      // here". The default mime list
                                      // covers png/bmp/jpg/tiff/gif/
                                      // jpeg/webp. Inserts go through
                                      // _onKeyboardContentInserted.
                                      contentInsertionConfiguration:
                                          ContentInsertionConfiguration(
                                            onContentInserted:
                                                _onKeyboardContentInserted,
                                          ),
                                      // Long-press menu gains a
                                      // "Paste image" item (v1.4.26):
                                      // Flutter's Clipboard only
                                      // returns text, so a copied
                                      // image is pasted through the
                                      // native channel instead. The
                                      // default items are kept as-is.
                                      contextMenuBuilder:
                                          (context, editableTextState) {
                                            return AdaptiveTextSelectionToolbar.buttonItems(
                                              anchors: editableTextState
                                                  .contextMenuAnchors,
                                              buttonItems: [
                                                ...editableTextState
                                                    .contextMenuButtonItems,
                                                ContextMenuButtonItem(
                                                  label: 'Paste image',
                                                  onPressed: () {
                                                    editableTextState
                                                        .hideToolbar();
                                                    _pasteClipboardImage();
                                                  },
                                                ),
                                              ],
                                            );
                                          },
                                    ),
                                  ),
                                // The image icon lived here AND in
                                // the attachment sheet (v1.4.4): the
                                // outer one is gone, the sheet's
                                // Photo tile is the only way in.
                                if (!_voiceRecording) ...[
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
                                    onPressed: _openCamera,
                                  ),
                                ],
                                VoiceRecorderBar(
                                  onSendVoice:
                                      (path, secs, viewOnce, waveform) =>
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
                              // v1.6.6: the + / send circle is the
                              // sent-bubble blue (AppColors.ownBubble,
                              // #2D36EF via the variable) — the same
                              // blue as my own messages. Was
                              // colorScheme.primary (#0073E7). White
                              // icon on it is unchanged.
                              color: AppColors.ownBubble,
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

  /// Emoji reaction row (v1.4.4): floats in the MIDDLE of the
  /// screen as an overlay (see the Stack around the message
  /// list), not at the bottom. Tap one and it reacts on the
  /// selected message at once.
  Widget _emojiRow(ColorScheme scheme) {
    final m = _selected!;
    // My current reaction (legacy 'me' key included) — the row
    // scales up the emoji I already picked (v1.4.5).
    final me = AuthService.instance.username ?? '';
    final myEmoji = m.reactions[me] ?? m.reactions['me'];
    const emojis = ['❤️', '👍', '😂', '😮', '😢', '🙏', '😍', '🔥'];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.18),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          for (final e in emojis)
            GestureDetector(
              onTap: () => _toggleReaction(m, e),
              child: AnimatedScale(
                scale: myEmoji == e ? 1.25 : 1.0,
                duration: const Duration(milliseconds: 150),
                child: Text(e, style: const TextStyle(fontSize: 28)),
              ),
            ),
        ],
      ),
    );
  }

  /// Selection bar (v1.4.2, restyled v1.4.4, colors/labels
  /// v1.4.10, reworked v1.4.24): replaces the composer while a
  /// message is selected. Action order is now Edit | Delete |
  /// Copy (Delete opens the [_showDeleteOptions] modal with
  /// "Delete for everyone" / "Delete for me"). The bar itself
  /// animates in on every selection — fade + slight slide up +
  /// scale (250ms ease-out, keyed by message id so re-selecting
  /// a different message replays it). There is no X button any
  /// more (tapping outside, or Back, closes the selection), and
  /// the emoji row lives in the middle of the screen instead of
  /// here. Group chats keep the Pin button after Copy.
  Widget _selectionBar(ColorScheme scheme) {
    final m = _selected!;
    final canEdit = m.isMine && m.kind == MessageKind.text;
    // v1.6.10: the pills are ONE component now —
    // [BuraqPillButton] (lib/widgets/pill_button.dart), shared
    // with the update dialog, invite sheet and Leave group.
    // Colours: Delete dark red, Edit green, Pin + Copy THEME
    // colours (highest surface + 1px outline, v1.6.9 contrast
    // fix — never green/red, never blending into the bar).
    // % sizes — on a 360px phone: icon 20, label 14.
    final pillIconSize = math.min(Responsive.wPct(context, 0.055), 22.0);
    final pillLabelSize = math.min(Responsive.wPct(context, 0.038), 14.0);
    return SafeArea(
      child: TweenAnimationBuilder<double>(
        key: ValueKey('sel-${m.id}'),
        tween: Tween<double>(begin: 0, end: 1),
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
        builder: (ctx, t, child) => Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, 10 * (1 - t)),
            child: Transform.scale(scale: 0.96 + 0.04 * t, child: child),
          ),
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 800),
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                Responsive.wPct(context, 0.02),
                Responsive.hPct(context, 0.003),
                Responsive.wPct(context, 0.02),
                Responsive.hPct(context, 0.008),
              ),
              child: Row(
                // v1.6.10 — OVERRIDE of the v1.6.7 "buttons must
                // NOT be equal widths" rule: the user reversed
                // it himself ("majhkhane porjapto gap ache, ami
                // chai egula puron hoye button gular width boro
                // hok"). Text-sized + spaceEvenly left LARGE
                // empty gaps in the middle and at the sides (his
                // 2026-12-04 screenshot). Now every pill is
                // equal-flex Expanded, so the row fills its full
                // width with only ~8px gaps between pills (see
                // [_selectionPills]). Labels still never
                // truncate — BuraqPillButton's scale-down
                // FittedBox. Order (v1.6.23): Pin | Delete |
                // Edit | Copy — Pin FIRST, in 1-1 chats and
                // groups alike. Pin toggles: the label reads
                // Unpin on a message that is already pinned.
                children: _selectionPills(
                  m,
                  canEdit,
                  pillIconSize,
                  pillLabelSize,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The selection-bar pills as equal-flex Expanded widgets
  /// (v1.6.10 — see the Row comment in [_selectionBar] for why
  /// the v1.6.7 text-sized rule was reversed), joined with only
  /// ~8px gaps so the row fills its full width. Order (v1.6.23):
  /// Pin | Delete | Edit | Copy — Edit only for my own text
  /// messages, Copy only for text messages with text. All four
  /// are [BuraqPillButton]s: Delete dark red, Edit green, Pin /
  /// Copy theme-coloured with the 1px outline.
  List<Widget> _selectionPills(
    ChatMessage m,
    bool canEdit,
    double iconSize,
    double labelSize,
  ) {
    final pills = <Widget>[
      BuraqPillButton(
        icon: Icons.push_pin_rounded,
        label: _pins?.isPinned(m.id) == true ? 'Unpin' : 'Pin',
        onPressed: () => _togglePin(m),
        variant: BuraqPillVariant.neutral,
        expanded: true,
        iconSize: iconSize,
        labelSize: labelSize,
      ),
      BuraqPillButton(
        icon: Icons.delete_rounded,
        label: 'Delete',
        onPressed: () => _showDeleteOptions(m),
        variant: BuraqPillVariant.danger,
        expanded: true,
        iconSize: iconSize,
        labelSize: labelSize,
      ),
      if (canEdit)
        BuraqPillButton(
          icon: Icons.edit_rounded,
          label: 'Edit',
          onPressed: () => _editMessage(m),
          variant: BuraqPillVariant.success,
          expanded: true,
          iconSize: iconSize,
          labelSize: labelSize,
        ),
      if (m.kind == MessageKind.text && m.text.isNotEmpty)
        BuraqPillButton(
          icon: Icons.copy_rounded,
          label: 'Copy',
          onPressed: () => _copyMessage(m),
          variant: BuraqPillVariant.neutral,
          expanded: true,
          iconSize: iconSize,
          labelSize: labelSize,
        ),
    ];
    // Join with ~8px gaps only (2.2% of width, v1.7.0 % rule)
    // — no large empty space anywhere, and no trailing gap
    // when Edit/Copy are absent.
    final gap = Responsive.wPct(context, 0.022);
    final out = <Widget>[];
    for (var i = 0; i < pills.length; i++) {
      if (i > 0) out.add(SizedBox(width: gap));
      out.add(pills[i]);
    }
    return out;
  }

  /// Media state for a received message whose file has not
  /// arrived yet (v1.4.37, auto-download): there is NO "Tap to
  /// download" step any more. The bubble itself starts the
  /// download on first build and shows a spinner while it runs;
  /// a transient failure offers a retry tap; a file the server
  /// says is gone (404) says so honestly instead of a dead
  /// button. When the Settings switch is OFF, the old explicit
  /// "Tap to download" button is the only state.
  /// Voice footer (v2.5.9): lock + clock time + ticks, as one
  /// min-size row — passed INTO VoiceBubble so it sits at the end
  /// of the bubble's own size/duration row (one meta row total),
  /// and reused under the download/retry button while a voice
  /// has not landed yet.
  Widget _voiceFooter(ChatMessage m, Color fg) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        // E2EE (v2.0.9/2.1.0): a small lock before the time proves
        // this bubble travelled encrypted (text and/or voice file).
        if (m.encrypted) ...[
          Icon(
            Icons.lock_rounded,
            size: 11,
            color: fg.withValues(alpha: 0.7),
          ),
          const SizedBox(width: 3),
        ],
        Text(
          TimeFormat.clockLabel(m.time),
          style: TextStyle(fontSize: 11, color: fg.withValues(alpha: 0.7)),
        ),
        if (m.isMine) ...[const SizedBox(width: 4), _tickIcon(m)],
      ],
    );
  }

  Widget _downloadButton(ChatMessage m, Color fg) {
    // E2EE media (v2.1.0): the file is ciphertext but its key
    // could not be decrypted — never offer a download (it would
    // burn the server's download-once copy for nothing). Say so
    // plainly instead of a dead button.
    if (m.mediaDecryptFailed) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.lock_rounded,
            size: 16,
            color: fg.withOpacity(0.6),
          ),
          const SizedBox(width: 6),
          Text(
            'This media couldn\u2019t be decrypted.',
            style: TextStyle(fontSize: 12, color: fg.withOpacity(0.7)),
          ),
        ],
      );
    }
    if (m.mediaUnavailable) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.broken_image_rounded,
            size: 18,
            color: fg.withOpacity(0.6),
          ),
          const SizedBox(width: 6),
          Text(
            'No longer available',
            style: TextStyle(fontSize: 12, color: fg.withOpacity(0.7)),
          ),
        ],
      );
    }
    if (m.downloadInProgress) {
      final total = m.downloadTotalBytes;
      final received = m.downloadReceivedBytes;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              value: total > 0 ? received / total : null,
              color: fg,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            _progressLabel(received, total, m.downloadSpeedBps),
            style: TextStyle(fontSize: 11, color: fg.withOpacity(0.8)),
          ),
        ],
      );
    }
    if (_autoDownloadEnabled && !m.downloadFailed) {
      // Kick the download off once, then show the spinner above
      // on the next build (downloadInProgress flips in setState).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _autoDownload(m);
      });
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2, color: fg),
          ),
          const SizedBox(width: 6),
          Text(
            'Downloading…',
            style: TextStyle(fontSize: 12, color: fg.withOpacity(0.8)),
          ),
        ],
      );
    }
    if (m.downloadFailed) {
      // v1.7.0: shared pill — primary.
      return BuraqPillButton(
        icon: Icons.refresh_rounded,
        label: 'Tap to retry download',
        onPressed: () {
          m.downloadFailed = false;
          _autoDownloadStarted.remove(m.id);
          _downloadIncoming(m);
        },
        variant: BuraqPillVariant.primary,
      );
    }
    // v1.7.0: shared pill — primary.
    return BuraqPillButton(
      icon: Icons.download_rounded,
      label: 'Tap to download',
      onPressed: () => _downloadIncoming(m),
      variant: BuraqPillVariant.primary,
    );
  }

  // --- Emoji-only messages, WhatsApp-style (v1.4.27) -------------
  // WhatsApp shows an emoji-only message BIG with no bubble: one
  // emoji huge, 2-3 large, 4+ back to normal text in a bubble.
  // Detection walks the runes so ZWJ families (👨‍👩‍👧), skin tones
  // (👍🏽), flags (🇧🇩), keycaps (1️⃣) and VS16 hearts (❤️) each
  // count as ONE emoji; any letter, digit or punctuation fails.
  static bool _isEmojiBase(int r) =>
      (r >= 0x1F000 && r <= 0x1FAFF) ||
      (r >= 0x2600 && r <= 0x26FF) ||
      (r >= 0x2700 && r <= 0x27BF) ||
      (r >= 0x2B00 && r <= 0x2BFF) ||
      (r >= 0x2300 && r <= 0x23FF) ||
      r == 0x203C ||
      r == 0x2049 ||
      r == 0x00A9 ||
      r == 0x00AE ||
      r == 0x3030 ||
      r == 0x303D ||
      r == 0x3297 ||
      r == 0x3299;

  static bool _isRegional(int r) => r >= 0x1F1E6 && r <= 0x1F1FF;
  static bool _isSkinTone(int r) => r >= 0x1F3FB && r <= 0x1F3FF;
  static bool _isKeycapBase(int r) =>
      (r >= 0x30 && r <= 0x39) || r == 0x23 || r == 0x2A;

  /// Number of emojis if [text] is emoji-only (spaces between
  /// emojis allowed), else null.
  static int? _emojiOnlyCount(String text) {
    final runes = text.trim().runes.toList();
    if (runes.isEmpty) return null;
    var clusters = 0;
    var inCluster = false;
    var clusterValid = false;
    var pendingRegional = false;
    var prevWasZwj = false;
    for (var i = 0; i < runes.length; i++) {
      final r = runes[i];
      if (r == 0x20 || r == 0x0A || r == 0x09) {
        if (inCluster && !clusterValid) return null;
        inCluster = false;
        pendingRegional = false;
        prevWasZwj = false;
        continue;
      }
      if (r == 0xFE0F || _isSkinTone(r)) {
        if (!inCluster) return null;
        clusterValid = true;
        prevWasZwj = false;
        continue;
      }
      if (r == 0x20E3) {
        if (!inCluster) return null;
        clusterValid = true;
        prevWasZwj = false;
        continue;
      }
      if (r == 0x200D) {
        if (!inCluster || !clusterValid) return null;
        prevWasZwj = true;
        continue;
      }
      if (_isRegional(r)) {
        if (prevWasZwj) {
          prevWasZwj = false;
          pendingRegional = true;
          continue;
        }
        if (pendingRegional) {
          pendingRegional = false;
          clusterValid = true;
          continue;
        }
        if (inCluster && !clusterValid) return null;
        clusters++;
        inCluster = true;
        clusterValid = false;
        pendingRegional = true;
        continue;
      }
      if (_isEmojiBase(r)) {
        if (prevWasZwj) {
          prevWasZwj = false;
          clusterValid = true;
          continue;
        }
        if (inCluster && !clusterValid) return null;
        clusters++;
        inCluster = true;
        clusterValid = true;
        pendingRegional = false;
        continue;
      }
      if (_isKeycapBase(r)) {
        // Keycap: digit/#/* + 20E3, with an optional FE0F in
        // between (1️⃣ is 1 + FE0F + 20E3).
        final next = i + 1 < runes.length ? runes[i + 1] : -1;
        final next2 = i + 2 < runes.length ? runes[i + 2] : -1;
        if (next == 0x20E3 || (next == 0xFE0F && next2 == 0x20E3)) {
          if (inCluster && !clusterValid) return null;
          clusters++;
          inCluster = true;
          clusterValid = false;
          continue;
        }
        return null;
      }
      return null;
    }
    if (!inCluster || !clusterValid || prevWasZwj || pendingRegional) {
      return null;
    }
    return clusters;
  }

  /// The message text as shown in the bubble, without the group
  /// "@sender: " prefix — that prefix is not part of the message.
  String _emojiOnlySource(ChatMessage m) {
    final t = _groupDisplayText(m);
    if (!_isGroup) return t;
    final idx = t.indexOf(': ');
    return idx >= 0 ? t.substring(idx + 2) : t;
  }

  /// WhatsApp scale: 1 emoji huge, 2 large, 3 medium.
  static double _bigEmojiFontSize(int count) => count == 1
      ? 72
      : count == 2
      ? 56
      : 40;

  /// Reply-quote fields for the message being replied to (v1.4.30).
  /// Group messages carry their sender as an '@user: text' prefix
  /// (see [ChatScreen.messageFromLive]) — the prefix is stripped
  /// here so the quote shows the sender's name and the plain text.
  /// The returned values are what gets stored on the reply and
  /// sent in the envelope / group body, so the OTHER phone renders
  /// the same quote box.
  ({
    String text,
    String? senderName,
    bool senderIsMine,
    String kind,
    String? id,
  })
  _replyFieldsOf(ChatMessage q) {
    var text = q.text;
    String? senderName;
    if (_isGroup && !q.isMine && text.startsWith('@')) {
      final cut = text.indexOf(': ');
      if (cut > 1) {
        senderName = text.substring(1, cut);
        text = text.substring(cut + 2);
      }
    }
    senderName ??= q.isMine
        ? AuthService.instance.username
        : (_displayName ?? widget.chat.username);
    return (
      text: text,
      senderName: senderName,
      senderIsMine: q.isMine,
      kind: q.kind.name,
      id: q.id,
    );
  }

  /// Colour of a quote's left border + sender name, WhatsApp-style:
  /// my quotes in primary blue, the other side's in green. The
  /// green is theme-aware (v1.4.34): the old fixed #66BB6A was
  /// washed out on a light background — dark green in light mode.
  Color _quoteNameColor(bool senderIsMine) => senderIsMine
      ? Theme.of(context).colorScheme.primary
      : Theme.of(context).brightness == Brightness.dark
      ? AppColors.quoteGreenDark
      : AppColors.quoteGreenLight;

  /// Tap a quote -> scroll to the original message (v1.4.30). The
  /// original may not be loaded (pagination cap) — v1.6.23 pages
  /// older history in until it is found (bounded, newest page
  /// first), so a pinned message deep in the chat still lands;
  /// only when the whole history is exhausted does the note
  /// appear instead of jumping nowhere.
  Future<void> _jumpToMessage(String id) async {
    var ctx = _bubbleKeys[id]?.currentContext;
    var attempts = 0;
    while (ctx == null &&
        _messages.isNotEmpty &&
        _messages.length < _totalCount &&
        attempts < 10) {
      attempts++;
      final older = await ChatStore.instance.loadPage(
        widget.chat.id,
        _messages.first.time,
      );
      if (older.isEmpty) break;
      if (!mounted) return;
      setState(() => _messages = [...older, ..._messages]);
      // Let the new bubbles mount before re-checking the key.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      ctx = _bubbleKeys[id]?.currentContext;
    }
    if (ctx == null) {
      if (mounted) {
        showInfoSnack(context, 'That message is not in this chat any more.');
      }
      return;
    }
    unawaited(
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 300),
        alignment: 0.5,
        curve: Curves.easeInOut,
      ),
    );
    setState(() => _jumpHighlight = id);
    Future.delayed(const Duration(milliseconds: 1200), () {
      if (mounted && _jumpHighlight == id) {
        setState(() => _jumpHighlight = null);
      }
    });
  }

  /// WhatsApp-style reply quote box (v1.4.30, colours fixed v1.4.34):
  /// a distinct box at the top of the reply bubble — CLEARLY DARKER
  /// than the bubble it sits in, a thick coloured left border, the
  /// quoted sender's name in bold, then the quoted text (max 3
  /// lines). Quoted media shows a small thumbnail when the file is
  /// on this phone, else an icon + media label. Tapping the box
  /// jumps to the original message.
  ///
  /// The old colours were unreadable (v1.4.34): on my blue bubble
  /// the box was white 0.14 — a washed-out light blue — with the
  /// name in primary blue on top of it (~1.5:1 contrast). Now the
  /// box is a black overlay (deeper than the bubble in both themes)
  /// and the name/text on MY bubble are WHITE (9.1:1 light,
  /// 6.6:1 dark); on a received bubble the name stays green
  /// (theme-aware) and the text is the bubble foreground at 0.88.
  /// [attached] is for big-emoji replies: the box sits directly
  /// above the emoji with no gap, so quote + emoji read as ONE
  /// unit instead of a floating box detached from the reply.
  Widget _replyQuoteBox(ChatMessage m, Color fg, {bool attached = false}) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final senderIsMine = m.replySenderIsMine;
    // Name + border colour follow the BUBBLE the quote sits in, not
    // the sender: white on my blue bubble (readable), green on a
    // received bubble.
    final nameColor = m.isMine ? Colors.white : _quoteNameColor(senderIsMine);
    final quoteTextColor = m.isMine
        ? Colors.white.withValues(alpha: 0.88)
        : fg.withValues(alpha: 0.88);
    // The other side's name: the peer's display-name override
    // when the quote is from this 1-1 chat's peer.
    final name = senderIsMine
        ? 'You'
        : (m.replySenderName == widget.chat.username
              ? (_displayName ?? widget.chat.username)
              : m.replySenderName);
    // Clearly DARKER than the bubble (WhatsApp's contrast
    // relationship: dark-green quote on a green bubble). A black
    // overlay over the bubble colour, so it tracks light/dark.
    final quoteBg = m.isMine
        ? Colors.black.withValues(alpha: 0.28)
        : isDark
        ? Colors.black.withValues(alpha: 0.30)
        : Colors.black.withValues(alpha: 0.10);
    final kind = m.replyKind ?? 'text';
    final quotedText = kind == 'text'
        ? (m.replyTo ?? '')
        : _quoteMediaLabel(kind, m.replyTo);
    // Thumbnail of the quoted message when its file is on this
    // phone (my own sent media, or already-downloaded media).
    Widget? thumb;
    if (m.replyId != null) {
      ChatMessage? original;
      for (final x in _messages) {
        if (x.id == m.replyId) {
          original = x;
          break;
        }
      }
      final file = original?.filePath;
      if (original != null &&
          (original.kind == MessageKind.image ||
              original.kind == MessageKind.drawing) &&
          file != null &&
          File(file).existsSync()) {
        thumb = ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Image.file(
            File(file),
            width: 40,
            height: 40,
            fit: BoxFit.cover,
          ),
        );
      } else if (kind != 'text') {
        thumb = Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: fg.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Icon(
            _quoteMediaIcon(kind),
            size: 20,
            color: fg.withValues(alpha: 0.7),
          ),
        );
      }
    }
    return GestureDetector(
      onTap: m.replyId == null ? null : () => _jumpToMessage(m.replyId!),
      child: Container(
        // Attached to a big-emoji reply: no gap under the box, so
        // the quote and the emoji touch as one unit (v1.4.34).
        margin: EdgeInsets.only(bottom: attached ? 2 : 6),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: quoteBg,
          borderRadius: BorderRadius.circular(10),
          border: Border(left: BorderSide(color: nameColor, width: 4)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (name != null)
                    Text(
                      name,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: nameColor,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  Text(
                    quotedText,
                    style: TextStyle(fontSize: 13, color: quoteTextColor),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            if (thumb != null) ...[const SizedBox(width: 8), thumb],
          ],
        ),
      ),
    );
  }

  /// Media label for a quoted non-text message (WhatsApp shows
  /// "📷 Photo" etc.). A caption, when there is one, follows it —
  /// except stickers, whose text is just an asset ref.
  String _quoteMediaLabel(String kind, String? caption) {
    if (kind == 'sticker') return 'Sticker';
    final label = switch (kind) {
      'image' => '📷 Photo',
      'video' => '🎥 Video',
      'voice' => '🎤 Voice message',
      'document' => '📄 Document',
      'drawing' => '✏️ Drawing',
      _ => '',
    };
    if (caption != null && caption.trim().isNotEmpty) {
      return label.isEmpty ? caption : '$label · $caption';
    }
    return label.isEmpty ? 'Message' : label;
  }

  IconData _quoteMediaIcon(String kind) => switch (kind) {
    'image' || 'drawing' => Icons.photo_rounded,
    'video' => Icons.videocam_rounded,
    'voice' => Icons.mic_rounded,
    'document' => Icons.description_rounded,
    'sticker' => Icons.emoji_emotions_rounded,
    _ => Icons.chat_bubble_rounded,
  };

  /// Composer "replying to" bar content (v1.4.30): the same quote
  /// style as the bubble — sender name in the quote colour, quoted
  /// text (or media label) below it, one line each.
  Widget _composerQuote(ChatMessage q) {
    final fields = _replyFieldsOf(q);
    final nameColor = _quoteNameColor(fields.senderIsMine);
    final name = fields.senderIsMine
        ? 'You'
        : (fields.senderName == widget.chat.username
              ? (_displayName ?? widget.chat.username)
              : fields.senderName);
    final text = fields.kind == 'text'
        ? fields.text
        : _quoteMediaLabel(fields.kind, fields.text);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border(left: BorderSide(color: nameColor, width: 4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (name != null)
            Text(
              name,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: nameColor,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              color: Theme.of(
                context,
              ).colorScheme.onSurface.withValues(alpha: 0.75),
            ),
          ),
        ],
      ),
    );
  }

  /// URLs in message text (v1.6.20): the shared [urlRegex] in
  /// lib/utils/links.dart — one regex for the chat and the
  /// Media & Files links tab. Trailing punctuation (.,;:!?
  /// and unmatched closers) belongs to the sentence, not the
  /// link (see [extractUrls]).
  ///
  /// Open a link in the phone's DEFAULT browser (v1.6.20):
  /// externalApplication, never an in-app webview. Nothing is
  /// fetched or previewed — the tap just hands the URL to the OS.
  Future<void> _openLink(String rawUrl) async {
    var url = rawUrl.trim();
    if (!url.toLowerCase().startsWith('http')) url = 'https://$url';
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        if (mounted) showInfoSnack(context, 'Could not open this link.');
      }
    } catch (_) {
      if (mounted) showInfoSnack(context, 'Could not open this link.');
    }
  }

  /// Split message text into spans, with URLs as tappable links
  /// (v1.6.20). The link colour is the app blue #0073E7 on incoming
  /// bubbles; on my own (blue) bubbles a blue link would be
  /// invisible, so links there stay white + underlined. The base
  /// style is the caller's — same size/height as the old plain Text.
  List<TextSpan> _linkifiedSpans(String text, TextStyle base, Color linkColor) {
    final spans = <TextSpan>[];
    var pos = 0;
    for (final match in urlRegex.allMatches(text)) {
      var url = match.group(0)!;
      // Strip trailing punctuation / unmatched closers from the URL.
      var stripped = 0;
      while (url.isNotEmpty && '.,;:!?'.contains(url[url.length - 1])) {
        url = url.substring(0, url.length - 1);
        stripped++;
      }
      while (url.endsWith(')') || url.endsWith(']')) {
        final open = url.endsWith(')') ? '(' : '[';
        if (!url.contains(open)) {
          url = url.substring(0, url.length - 1);
          stripped++;
        } else {
          break;
        }
      }
      if (url.isEmpty) continue;
      final start = match.start;
      if (start > pos) {
        spans.add(TextSpan(text: text.substring(pos, start), style: base));
      }
      spans.add(
        TextSpan(
          text: url,
          style: base.copyWith(
            color: linkColor,
            decoration: TextDecoration.underline,
            // v1.6.21: the underline MUST be the same colour as the
            // link text — without an explicit decorationColor the
            // renderer falls back to the ambient text colour, so the
            // underline came out a different colour from the link.
            decorationColor: linkColor,
          ),
          recognizer: _linkRecognizers.putIfAbsent(url, () {
            final r = TapGestureRecognizer();
            r.onTapDown = (_) => _linkTapDownAt = DateTime.now();
            r.onTapCancel = () => _linkTapDownAt = null;
            r.onTap = () {
              _linkTapDownAt = DateTime.now();
              unawaited(_openLink(url));
            };
            return r;
          }),
        ),
      );
      pos = start + url.length;
      // The stripped punctuation stays as plain text after the link.
      if (stripped > 0) {
        spans.add(
          TextSpan(text: text.substring(pos, pos + stripped), style: base),
        );
        pos += stripped;
      }
    }
    if (pos < text.length) {
      spans.add(TextSpan(text: text.substring(pos), style: base));
    }
    return spans;
  }

  Widget _bubble(ChatMessage m, Color bubbleMine, {bool isLastRead = false}) {
    if (m.kind == MessageKind.system) {
      // Missed calls render RED (v1.1.24) — red text + missed-call
      // icon + red-tinted chip — so they stand out from neutral
      // system rows like "request accepted". ChatMessage carries no
      // missed-call flag, so match on the label the caller/server
      // sends ('Missed voice call' / 'Missed video call').
      final isMissed = m.text.startsWith('Missed');
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: Responsive.bubbleMaxWidth(context),
            ),
            child: Chip(
              backgroundColor: isMissed
                  ? Colors.red.withValues(alpha: 0.12)
                  : null,
              side: isMissed
                  ? BorderSide(color: Colors.red.withValues(alpha: 0.4))
                  : null,
              avatar: isMissed
                  ? const Icon(
                      Icons.call_missed_rounded,
                      color: Colors.red,
                      size: 16,
                    )
                  : null,
              label: Text(
                m.text,
                style: TextStyle(
                  fontSize: 12,
                  color: isMissed ? Colors.red : null,
                  fontWeight: isMissed ? FontWeight.w600 : null,
                ),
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
    // Emoji-only text messages (v1.4.27): 1-3 emojis render BIG
    // with no bubble, WhatsApp-style. 4+ emojis stay normal text
    // in a bubble. Only plain text kind qualifies — media, voice,
    // stickers and tombstones keep their own rendering.
    final emojiCount = m.kind == MessageKind.text
        ? _emojiOnlyCount(_emojiOnlySource(m))
        : null;
    final isBigEmoji = emojiCount != null && emojiCount <= 3;
    final hasReply = m.replyTo != null || m.replyKind != null;
    // Stickers have no bubble — the sticker image sits on the
    // chat background, like other messengers. Big emoji too.
    // Own bubble (v1.6.21): the user-picked #2D36EF, rendered
    // EXACTLY in both themes (AppColors.ownBubble). The old 1.4.34
    // rule deepened the blue 12% towards black — that lerp is gone:
    // the rendered bubble background IS #2D36EF, white text on it
    // (contrast 7.3:1).
    final ownBubbleBg = bubbleMine;
    final bg = m.kind == MessageKind.sticker || isBigEmoji
        ? Colors.transparent
        : m.isMine
        ? ownBubbleBg
        : Theme.of(context).brightness == Brightness.dark
        ? AppColors.otherBubbleDark
        : m.kind == MessageKind.voice
        // v2.0.6: a received voice bubble in light mode was
        // almost invisible on the pale chat background —
        // surfaceContainer is a clear step darker.
        ? Theme.of(context).colorScheme.surfaceContainer
        : Theme.of(context).colorScheme.surfaceContainerHighest;
    final fg = m.isMine
        ? Theme.of(context).colorScheme.onPrimary
        : Theme.of(context).colorScheme.onSurface;
    // Delete-for-both tombstone (v1.4.2): grey italic line saying
    // who deleted it — no media, no forward icon, no selection.
    if (m.deletedBy != null) {
      return Column(
        crossAxisAlignment: m.isMine
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Align(
            alignment: align,
            child: Container(
              constraints: BoxConstraints(
                maxWidth: Responsive.bubbleMaxWidth(context),
              ),
              margin: const EdgeInsets.symmetric(vertical: 4),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: m.isMine
                    ? bubbleMine.withValues(alpha: 0.35)
                    : Theme.of(context).brightness == Brightness.dark
                    ? AppColors.otherBubbleDark
                    : Theme.of(context).colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.block_rounded,
                    size: 16,
                    color: fg.withOpacity(0.6),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      m.text,
                      style: TextStyle(
                        fontSize: 13,
                        fontStyle: FontStyle.italic,
                        color: fg.withOpacity(0.6),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }
    final hasLocalFile = m.filePath != null && File(m.filePath!).existsSync();
    final showTimestamp = _expandedTimestamps.contains(m.id);
    return Column(
      crossAxisAlignment: m.isMine
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Swipe right to reply (v1.4.2): the bubble slides and the
        // reply bar opens; the gesture never dismisses anything.
        // The small forward icon beside every bubble replaces the
        // old menu's Forward row.
        Dismissible(
          key: ValueKey('msg-${m.id}'),
          direction: DismissDirection.startToEnd,
          confirmDismiss: (_) async {
            setState(() => _replying = m);
            return false;
          },
          background: Container(
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.only(left: 20),
            child: Icon(
              Icons.reply_rounded,
              color: Theme.of(context).colorScheme.primary,
            ),
          ),
          child: Align(
            alignment: align,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (m.isMine) _forwardIcon(m),
                Flexible(
                  child: GestureDetector(
                    // Tap toggles the full timestamp under the bubble
                    // (hidden by default); long-press / double-tap =
                    // select (emoji row + action bar). While a message
                    // is selected, tapping another bubble selects it.
                    // EXCEPT: a pending media message I sent never
                    // left the phone, so tapping it retries the send
                    // instead of showing the timestamp.
                    onTap: () {
                      // v1.6.20: a tap on a link opens the browser —
                      // it must not also toggle the timestamp, retry
                      // the send, or select the message. The link
                      // recognizer sets _linkTapDownAt on
                      // pointer-down, before either onTap fires.
                      if (_linkTapDownAt != null &&
                          DateTime.now()
                                  .difference(_linkTapDownAt!)
                                  .inMilliseconds <
                              500) {
                        return;
                      }
                      if (_selected != null) {
                        _selectMessage(m);
                        return;
                      }
                      // A pending message I sent never left the phone:
                      // tapping it retries the send (v1.4.12 — text
                      // had no retry at all, only media did).
                      if (m.isMine &&
                          !_isGroup &&
                          m.status == MessageStatus.pending) {
                        if (m.kind == MessageKind.text) {
                          unawaited(_retryTextSend(m));
                          return;
                        }
                        if (m.mediaId == null &&
                            m.filePath != null &&
                            (m.kind == MessageKind.image ||
                                m.kind == MessageKind.video ||
                                m.kind == MessageKind.voice ||
                                m.kind == MessageKind.document ||
                                m.kind == MessageKind.drawing)) {
                          unawaited(_retryMediaSend(m));
                          return;
                        }
                      }
                      setState(() {
                        if (showTimestamp) {
                          _expandedTimestamps.remove(m.id);
                        } else {
                          _expandedTimestamps.add(m.id);
                        }
                      });
                    },
                    onLongPress: () => _selectMessage(m),
                    onDoubleTap: () => _selectMessage(m),
                    child: Container(
                      constraints: BoxConstraints(
                        maxWidth: Responsive.bubbleMaxWidth(context),
                      ),
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      // Big emoji sits bare on the chat background —
                      // no bubble padding squeezing it (v1.4.27).
                      // v2.5.9: voice bubbles lose more padding
                      // (12/8/12/4 -> 8/6/8/2) — the user circled
                      // the dead space on the left of the player;
                      // the play button no longer shifts -8px
                      // into the padding either (see VoiceBubble).
                      padding: isBigEmoji
                          ? EdgeInsets.zero
                          : m.kind == MessageKind.voice
                          ? const EdgeInsets.fromLTRB(8, 6, 8, 2)
                          : const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                      decoration: BoxDecoration(
                        color: bg,
                        borderRadius: BorderRadius.circular(16),
                        // Selected message (v1.4.2): a primary ring so the
                        // emoji row + action bar clearly belong to it.
                        // A quote jump landing (v1.4.30) gets the same
                        // ring for a moment, so the original is easy
                        // to spot.
                        border: _selected == m || _jumpHighlight == m.id
                            ? Border.all(
                                color: Theme.of(context).colorScheme.primary,
                                width: 2,
                              )
                            : null,
                      ),
                      // v1.6.6: IntrinsicWidth — the bubble must hug
                      // its content. The footer Align below (and the
                      // expanded-timestamp Align) has no widthFactor,
                      // so it expands to the Column's full available
                      // width (bubbleMaxWidth) and the Column sized
                      // itself to it — every bubble came out full
                      // width, and an own sticker sat at the left of
                      // its own wide transparent container instead
                      // of the right edge. That is why the 1.6.21
                      // footer fix (min-size Row inside the same
                      // Align) never narrowed anything: the Row was
                      // min-size but its Align wrapper still
                      // expanded. IntrinsicWidth gives the Column a
                      // TIGHT width = its widest child's intrinsic
                      // width (capped by the Container's % maxWidth
                      // above), so the Aligns now expand only to the
                      // content width and the footer sits bottom-
                      // right without deciding the width. No new size
                      // is introduced here: the max stays the % cap
                      // (Responsive.bubbleMaxWidth, 78% of screen),
                      // short messages just shrink to their content.
                      // Voice keeps its max-size footer (waveform
                      // wide by design); media keeps its fixed %
                      // sizes. Big-emoji positioning (1.4.33,
                      // crossAxisAlignment end/start) is untouched.
                      child: IntrinsicWidth(
                        child: Column(
                          // Big emoji (v1.4.33): the column follows the
                          // message side — end for mine, start for
                          // received. It used to be start for both, so
                          // my big emoji sat on the left like a received
                          // message while only its time pill was right.
                          crossAxisAlignment: isBigEmoji
                              ? (m.isMine
                                    ? CrossAxisAlignment.end
                                    : CrossAxisAlignment.start)
                              : CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // WhatsApp-style reply quote (v1.4.30):
                            // tinted box, coloured left border, bold
                            // sender name, quoted text (max 3 lines),
                            // tap jumps to the original message. The
                            // old one-line '↩ text' is gone.
                            if (hasReply)
                              _replyQuoteBox(m, fg, attached: isBigEmoji),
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
                                      child: Stack(
                                        children: [
                                          ClipRRect(
                                            borderRadius: BorderRadius.circular(
                                              8,
                                            ),
                                            child: Image.file(
                                              File(m.filePath!),
                                              height:
                                                  Responsive.bubbleMediaHeight(
                                                    context,
                                                  ),
                                              width:
                                                  Responsive.bubbleMediaWidth(
                                                    context,
                                                  ),
                                              fit: BoxFit.cover,
                                            ),
                                          ),
                                          // Size chip, bottom-left (v1.4.2).
                                          if (m.fileSizeBytes > 0)
                                            Positioned(
                                              left: 6,
                                              bottom: 6,
                                              child: _sizeChip(
                                                m.fileSizeBytes,
                                                null,
                                              ),
                                            ),
                                        ],
                                      ),
                                    )
                                  : m.mediaId != null
                                  ? _downloadButton(m, fg)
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
                                      child: _VideoBubble(
                                        path: m.filePath!,
                                        sizeBytes: m.fileSizeBytes,
                                        durationSec: m.durationSec,
                                      ),
                                    )
                                  : m.mediaId != null
                                  ? _downloadButton(m, fg)
                                  : const Icon(Icons.broken_image_rounded),
                            // Upload status row (v1.4.2, amounts + speed
                            // v1.4.5): under the media for image/video,
                            // above the player/row for voice/document.
                            if (_isUploading(m))
                              Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: _uploadStatusRow(m, fg),
                              ),
                            if (m.kind == MessageKind.voice)
                              hasLocalFile ||
                                      m.filePath == null && m.mediaId == null
                                  // v2.0.5: a voice bubble is ALWAYS the
                                  // full bubble width (bubbleMaxWidth
                                  // minus the bubble's padding each
                                  // side), however short the voice is.
                                  // v2.5.9: padding is 8 each side now,
                                  // so the width is maxWidth - 16.
                                  ? SizedBox(
                                      width:
                                          Responsive.bubbleMaxWidth(context) -
                                          16,
                                      child: VoiceBubble(
                                        durationSec: m.durationSec,
                                        isMine: m.isMine,
                                        filePath: m.filePath,
                                        viewOnce: m.viewOnce,
                                        viewOnceOpened: m.viewOnceOpened,
                                        waveform: m.waveform,
                                        sizeBytes: m.fileSizeBytes,
                                        // v2.5.9: the footer (lock +
                                        // time + ticks) rides at the
                                        // end of the bubble's own
                                        // size row — one meta row,
                                        // not a second row below it.
                                        footer: _voiceFooter(m, fg),
                                        // Received view-once voices: one full
                                        // play uses them up (file deleted).
                                        onViewOnceOpened:
                                            !m.isMine && m.viewOnce
                                            ? () => _markViewOnceOpened(m)
                                            : null,
                                        // Probed length (v1.4.41): a received
                                        // voice that arrived without a
                                        // duration gets its real length from
                                        // the file — persist it on the message.
                                        onDurationProbed: (secs) =>
                                            _onVoiceDurationProbed(m, secs),
                                      ),
                                    )
                                  // v2.5.9: a received voice that has
                                  // not landed yet shows the FULL
                                  // bubble — waveform, size, footer —
                                  // with a spinner in the play
                                  // button's spot while it downloads
                                  // (auto-download kicks off below),
                                  // and the play button appears the
                                  // moment the file lands. Only a
                                  // failed / unavailable / undecrypt-
                                  // able voice falls back to the
                                  // download / retry button.
                                  : (m.mediaId != null &&
                                        !m.mediaUnavailable &&
                                        !m.mediaDecryptFailed &&
                                        !m.downloadFailed)
                                  ? Builder(
                                      builder: (context) {
                                        WidgetsBinding.instance
                                            .addPostFrameCallback((_) {
                                              if (mounted) {
                                                _autoDownload(m);
                                              }
                                            });
                                        return SizedBox(
                                          width:
                                              Responsive.bubbleMaxWidth(
                                                context,
                                              ) -
                                              16,
                                          child: VoiceBubble(
                                            durationSec: m.durationSec,
                                            isMine: m.isMine,
                                            filePath: null,
                                            viewOnce: m.viewOnce,
                                            viewOnceOpened: m.viewOnceOpened,
                                            waveform: m.waveform,
                                            sizeBytes: m.fileSizeBytes,
                                            downloading: true,
                                            footer: _voiceFooter(m, fg),
                                          ),
                                        );
                                      },
                                    )
                                  : Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.end,
                                      children: [
                                        _downloadButton(m, fg),
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            top: 2,
                                          ),
                                          child: _voiceFooter(m, fg),
                                        ),
                                      ],
                                    ),
                            if (m.kind == MessageKind.document)
                              hasLocalFile
                                  ? GestureDetector(
                                      // Tap opens the file (v1.4.5).
                                      onTap: () => _openDocument(m),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(
                                            Icons.insert_drive_file_rounded,
                                            size: 32,
                                          ),
                                          const SizedBox(width: 8),
                                          Flexible(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  m.fileName ?? 'Document',
                                                  style: TextStyle(
                                                    color: fg,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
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
                                      ),
                                    )
                                  : m.mediaId != null
                                  ? _downloadButton(m, fg)
                                  : const Icon(Icons.insert_drive_file_rounded),
                            // Caption / text under the media (or the message itself).
                            // Emoji: verified rendering — the bubble sizes to its
                            // content (no fixed height, no clipping/overlap); the
                            // text runs at 15px so emoji glyphs sit on the same
                            // baseline as the words instead of overflowing them.
                            // Stickers (v1.1.35): a sticker ref renders as the
                            // bundled PNG image, larger than an emoji, on the
                            // transparent background (no bubble). Old emoji
                            // stickers (plain glyphs) still render as big text.
                            if (m.text.isNotEmpty &&
                                m.kind != MessageKind.voice)
                              // Sticker (v1.4.37): the name comes from
                              // the group-prefix-stripped text, so a
                              // group sticker renders too — and a
                              // sticker NEVER falls through to the Text
                              // branch below: a missing/unknown asset
                              // shows a placeholder icon, never the raw
                              // "sticker:..." ref (the bug the user
                              // filmed). The text, not the kind flag,
                              // decides: _stickerRefParts checks the
                              // ref in the text itself. Animated
                              // stickers (v1.6.22) fall back to the
                              // same-named static face when their
                              // asset is missing.
                              if (_stickerRefParts(_emojiOnlySource(m))
                                  case final refParts?)
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: _buildStickerImage(
                                    refParts.pack,
                                    refParts.name,
                                    fg,
                                  ),
                                )
                              else if (m.kind == MessageKind.sticker)
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Container(
                                    width: 140,
                                    height: 140,
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      color: fg.withOpacity(0.12),
                                      borderRadius: BorderRadius.circular(16),
                                    ),
                                    child: Icon(
                                      Icons.emoji_emotions_rounded,
                                      size: 56,
                                      color: fg.withOpacity(0.5),
                                    ),
                                  ),
                                )
                              else
                                Padding(
                                  padding: EdgeInsets.only(
                                    top: (m.kind == MessageKind.text) ? 0 : 6,
                                  ),
                                  child: Text.rich(
                                    TextSpan(
                                      children: _linkifiedSpans(
                                        // Group nicknames (v1.4.12): the
                                        // stored text keeps "@username: …",
                                        // the bubble shows the nickname
                                        // where one is set. Big emoji
                                        // (v1.4.27): the bare emoji text
                                        // only — no "@sender: " prefix.
                                        isBigEmoji
                                            ? _emojiOnlySource(m)
                                            : _groupDisplayText(m),
                                        TextStyle(
                                          // E2EE (v2.0.9): a message
                                          // that could not be
                                          // decrypted shows its
                                          // placeholder grey italic.
                                          color: m.decryptFailed
                                              ? fg.withValues(alpha: 0.6)
                                              : fg,
                                          fontStyle: m.decryptFailed
                                              ? FontStyle.italic
                                              : null,
                                          fontSize: isBigEmoji
                                              ? _bigEmojiFontSize(emojiCount)
                                              : 15,
                                          height: isBigEmoji ? 1.15 : null,
                                        ),
                                        // v1.6.20: app blue on incoming
                                        // bubbles; white on my own blue
                                        // bubbles (a blue link on blue
                                        // would be invisible).
                                        m.isMine
                                            ? Colors.white
                                            : Theme.of(
                                                context,
                                              ).colorScheme.primary,
                                      ),
                                    ),
                                  ),
                                ),
                            // Share links (v1.4.13): a share link sent
                            // in chat used to be dead plain text — the
                            // viewer had to copy it, open Share, paste
                            // it. Now it is a real "Join share" button
                            // under the bubble that opens Join at once.
                            // The link itself is now an https browser
                            // link (works in any browser, no app); the
                            // app still parses old buraq://share links.
                            if (ShareService.parseShareLink(m.text) != null)
                              Padding(
                                padding: const EdgeInsets.only(top: 6),
                                // v2.0.6: neutral on my blue bubble
                                // (a blue pill on blue was invisible),
                                // primary on a received bubble.
                                child: BuraqPillButton(
                                  icon: Icons.play_arrow_rounded,
                                  label: 'Join share',
                                  variant: m.isMine
                                      ? BuraqPillVariant.neutral
                                      : BuraqPillVariant.primary,
                                  onPressed: () {
                                    final parsed = ShareService.parseShareLink(
                                      m.text,
                                    )!;
                                    Navigator.push(
                                      context,
                                      ShareScreen.route(
                                        chatName: _titleName,
                                        kind: ShareKind.screen,
                                        peerUsername: widget.chat.username,
                                        roomId: parsed.$1,
                                        password: parsed.$2,
                                        hostUsername: widget.chat.username,
                                        initialJoin: true,
                                      ),
                                    );
                                  },
                                ),
                              ),
                            // Voice bubbles carry their footer INSIDE
                            // the bubble (v2.5.9): lock + time + ticks
                            // ride at the end of the size row in
                            // VoiceBubble itself — one meta row, not
                            // a second row below it. Other bubbles
                            // keep the old footer (tick only, time
                            // hidden until tapped).
                            if (isBigEmoji)
                              // WhatsApp-style (v1.4.27): time + tick in a
                              // small pill under the big emoji — the time
                              // is always visible here, not hidden until
                              // tapped like in a normal text bubble.
                              // NO Align wrapper (v1.4.33): an Align with
                              // no widthFactor expands to the bubble's
                              // full max width, which stretched the whole
                              // bubble to bubbleMaxWidth and stranded the
                              // bare emoji on the left. The column's
                              // crossAxisAlignment above puts the pill on
                              // the same side as the emoji instead.
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: m.isMine
                                        ? ownBubbleBg
                                        : Theme.of(context).brightness ==
                                              Brightness.dark
                                        ? AppColors.otherBubbleDark
                                        : Theme.of(
                                            context,
                                          ).colorScheme.surfaceContainerHighest,
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      // E2EE (v2.1.0): the lock was
                                      // missing from this footer in
                                      // 2.0.9 (only the voice footer
                                      // had it) — an encrypted big
                                      // emoji showed no lock at all.
                                      if (m.encrypted) ...[
                                        Icon(
                                          Icons.lock_rounded,
                                          size: 11,
                                          color: fg.withValues(alpha: 0.7),
                                        ),
                                        const SizedBox(width: 3),
                                      ],
                                      if (m.edited)
                                        Text(
                                          'Edited',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: fg.withOpacity(0.7),
                                          ),
                                        ),
                                      if (m.edited) const SizedBox(width: 4),
                                      Text(
                                        TimeFormat.clockLabel(m.time),
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: fg.withOpacity(0.85),
                                        ),
                                      ),
                                      if (m.isMine) ...[
                                        const SizedBox(width: 4),
                                        _tickIcon(m),
                                      ],
                                    ],
                                  ),
                                ),
                              )
                            else if (m.kind != MessageKind.voice)
                              // Ticks are REAL only (see MessageStatus): pending =
                              // clock, sent = single tick (server ack), delivered =
                              // double tick, read = two SOLID/filled ticks (v1.4.43).
                              // v2.6.0: voice is EXCLUDED here — VoiceBubble
                              // already shows lock + time + ticks at the end
                              // of its own size row (v2.5.9), so this footer
                              // rendered the SAME time + ticks a second time
                              // below it (the doubled 17:42 the user circled).
                              // The full-timestamp expand below still applies
                              // to voice (it is a separate widget).
                              // v1.6.18: time + tick are ALWAYS visible at the
                              // bottom-RIGHT (same as the voice footer above) —
                              // the old min-size row stranded the tick at the
                              // bottom-LEFT under the text, which the user
                              // rejected. The full timestamp still expands
                              // below on tap.
                              // v1.6.21: min-size + Align(right) — the
                              // old max-size Row forced the whole bubble
                              // to bubbleMaxWidth even for a one-word
                              // message (the 1.6.18 right-align fix
                              // stretched every short bubble full-row).
                              // The footer must sit bottom-right WITHOUT
                              // deciding the bubble's width.
                              Align(
                                alignment: Alignment.centerRight,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    // E2EE (v2.1.0): the lock was
                                    // missing from this footer in
                                    // 2.0.9 (only the voice footer
                                    // had it) — encrypted text and
                                    // uncaptioned media showed no
                                    // lock at all.
                                    if (m.encrypted) ...[
                                      Icon(
                                        Icons.lock_rounded,
                                        size: 11,
                                        color: fg.withValues(alpha: 0.7),
                                      ),
                                      const SizedBox(width: 3),
                                    ],
                                    if (m.edited)
                                      Text(
                                        'Edited',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: fg.withOpacity(0.7),
                                        ),
                                      ),
                                    if (m.edited) const SizedBox(width: 4),
                                    Text(
                                      TimeFormat.clockLabel(m.time),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: fg.withValues(alpha: 0.7),
                                      ),
                                    ),
                                    if (m.isMine) ...[
                                      const SizedBox(width: 4),
                                      _tickIcon(m),
                                    ],
                                  ],
                                ),
                              ),
                            // Full timestamp, shown only after a tap, with a
                            // subtle expand animation. Tap again to hide.
                            // v1.6.18: right-aligned like the footer above.
                            AnimatedSize(
                              duration: const Duration(milliseconds: 200),
                              alignment: Alignment.topCenter,
                              child: showTimestamp
                                  ? Padding(
                                      padding: const EdgeInsets.only(top: 4),
                                      // v1.6.21: min-size + Align(right),
                                      // same as the footer — a max-size
                                      // Row here stretched the bubble too.
                                      child: Align(
                                        alignment: Alignment.centerRight,
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              _fullTimestamp(m.time),
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: fg.withValues(
                                                  alpha: 0.7,
                                                ),
                                              ),
                                            ),
                                          ],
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
                                // Distinct emojis + total count (v1.4.5).
                                child: Text(
                                  m.reactionLabel,
                                  style: const TextStyle(
                                    fontSize: 20,
                                    height: 1.2,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (!m.isMine) _forwardIcon(m),
              ],
            ),
          ),
        ),
        // Seen (v1.4.43, Messenger-style): the reader's small DP
        // under the LAST message they read ONLY — never under every
        // read message (the bug in the user's screenshot: a green
        // "A" under every one of my messages, floating detached).
        // Tucked snug under that bubble's bottom-right corner
        // (right: 6 so it sits just inside the bubble's edge, no
        // bottom gap so it never floats alone near the composer).
        // It moves to the newest read message as they read more.
        if (isLastRead)
          Padding(
            padding: const EdgeInsets.only(top: 2, right: 6),
            child: _readAvatars(m),
          ),
      ],
    );
  }

  /// Small forward icon beside every bubble (v1.4.2) — the menu's
  /// Forward row is gone, so this is how a message is forwarded.
  Widget _forwardIcon(ChatMessage m) {
    return IconButton(
      // v1.4.30: the user's own curved forward arrow, recreated as a
      // theme-aware SVG (assets/forward_arrow.svg, fill/stroke =
      // currentColor) — same size/colour as the old Material icon, so
      // it stays visible in light AND dark mode (never hard-coded
      // black, which vanished in dark mode). v1.4.42: height 20
      // rendered ~31px wide (viewBox 367x236) — too big beside a
      // bubble, so 16 (~25px wide); the 32px tap target is kept.
      icon: SvgPicture.asset(
        'assets/forward_arrow.svg',
        height: 16,
        colorFilter: ColorFilter.mode(
          Theme.of(context).colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
          BlendMode.srcIn,
        ),
      ),
      tooltip: 'Forward',
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
      splashRadius: 16,
      onPressed: () => _forwardMessage(m),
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

  /// The tick for one of my messages (v1.6.6 redesign, v1.6.9
  /// SVG rebuild, v1.6.15 circle-badge redesign). The three
  /// states are unmistakable at a glance — different COUNT and
  /// different STYLE, and every check sits inside its own
  /// circle, the design the user showed:
  ///   sent      = 1 check inside 1 circle, thin outline, grey,
  ///   delivered = 2 checks, each inside its own circle, two
  ///               overlapping outline circles, grey,
  ///   read      = 2 checks, each inside its own circle, two
  ///               overlapping circles FILLED solid white with
  ///               the checks in app blue #0073E7 inside.
  /// The 1.6.9 plain checks were NOT what the user wanted — he
  /// circled them and asked for the circled-badge design
  /// instead. White is the seen disc colour: the app blue
  /// #0073E7 painted ON the blue own-bubble is ~1.5:1 and
  /// invisible (v1.4.43 measured it), and the 1.6.6 pale
  /// sky-blue #BFE0FF still read as "just another grey-blue"
  /// next to delivered — solid white discs with blue checks
  /// cannot be mistaken for grey outlines. Grey is a fixed
  /// white 55% — never the bubble foreground — so sent and
  /// delivered look the same in light and dark mode. The read
  /// SVG carries its own colours and is rendered WITHOUT a
  /// colorFilter (a srcIn filter would flatten the white discs
  /// and the blue checks into one colour). Driven ONLY by
  /// [MessageStatus] — server ack / delivered / read frames.
  /// Never a timer, never a guess.
  Widget _tickIcon(ChatMessage m) {
    // White 55% reads as grey on the blue bubble.
    const greyTick = AppColors.tickSentGrey;
    switch (m.status) {
      case MessageStatus.pending:
        return const Icon(Icons.schedule_rounded, size: 14, color: greyTick);
      case MessageStatus.sent:
        return const _TickSvg(
          asset: 'assets/ticks/tick_single.svg',
          color: greyTick,
        );
      case MessageStatus.delivered:
        // v1.6.7: NO colorFilter here — tick_double.svg carries
        // its own colours (grey strokes + an opaque #2D36EF
        // right disc that covers the left check's tip). A srcIn
        // filter would flatten disc + checks into one grey blob.
        // Rendered only on the own bubble, so the disc fill
        // always matches its background.
        return const _TickSvg(asset: 'assets/ticks/tick_double.svg');
      case MessageStatus.read:
        // No colour: the filled SVG carries its own colours
        // (white discs, blue checks) — a srcIn filter would
        // flatten both into one colour.
        return const _TickSvg(asset: 'assets/ticks/tick_double_filled.svg');
    }
  }

  /// Id of the newest own message the peer has read (v1.6.6).
  /// Computed ONCE per build — the old `_isLastReadMessage(m)`
  /// scanned the whole list for EVERY bubble (O(n) per bubble), so
  /// a long chat rebuilt the seen marker in quadratic time. The
  /// seen DP belongs ONLY under this message (Messenger-style): a
  /// newer own message that is still unread does NOT move the
  /// marker — the DP stays under the newest READ one until the peer
  /// reads further. Null when nothing has been read yet.
  String? _lastReadMessageId() {
    for (var i = _messages.length - 1; i >= 0; i--) {
      final m = _messages[i];
      if (!m.isMine || m.kind == MessageKind.system) continue;
      if (_isGroup) {
        if (m.readBy.isNotEmpty) return m.id;
      } else if (m.status == MessageStatus.read) {
        return m.id;
      }
    }
    return null;
  }

  /// Small profile pic(s) of the reader(s) under the last read
  /// message. 1-1: the peer's real photo when there is one
  /// (UserAvatar prefers the saved file, then the URL, then the
  /// assigned built-in illustration — same as the header DP);
  /// groups: the same illustration per reader, since readers'
  /// photos are not available there.
  Widget _readAvatars(ChatMessage m) {
    if (!_isGroup) {
      return UserAvatar(
        name: _titleName,
        color: widget.chat.avatarColor,
        radius: 8,
        online: false,
        imageUrl: _peerAvatarUrl,
        imageFile: _peerAvatarPath != null ? File(_peerAvatarPath!) : null,
        avatarKey: widget.chat.username,
      );
    }
    if (m.readBy.isEmpty) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final name in m.readBy.take(5))
          Padding(
            padding: const EdgeInsets.only(left: 2),
            child: UserAvatar(
              name: name,
              color: widget.chat.avatarColor,
              radius: 8,
              online: false,
              avatarKey: name,
            ),
          ),
      ],
    );
  }
}

/// One circle-badge tick icon, drawn from an SVG asset
/// (v1.6.9, redesigned v1.6.15 — every check sits inside its
/// own circle, the design the user showed). The SVG paths use
/// `currentColor`; the colour comes from here via [colorFilter],
/// so sent/delivered stay grey. Pass no [color] for SVGs that
/// carry their own colours (the read state's white discs +
/// blue checks) — then no filter is applied. Fixed 16 px
/// height for all three states, so the tick never jumps size
/// when a message is read.
class _TickSvg extends StatelessWidget {
  const _TickSvg({required this.asset, this.color});
  final String asset;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final color = this.color;
    return SvgPicture.asset(
      asset,
      height: 16,
      colorFilter: color == null
          ? null
          : ColorFilter.mode(color, BlendMode.srcIn),
    );
  }
}

/// Inline video preview (real file, video_player). It shows the
/// first frame only — tapping plays nothing inline any more
/// (v1.4.2): the outer bubble tap opens the full-screen viewer,
/// and the old inner tap-to-play used to swallow that tap. A corner
/// chip shows size + duration. Upload progress is NOT shown here
/// (v1.6.0): the status row under the bubble is the only place.
class _VideoBubble extends StatefulWidget {
  const _VideoBubble({
    required this.path,
    this.sizeBytes = 0,
    this.durationSec = 0,
  });
  final String path;
  final int sizeBytes;
  final int durationSec;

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

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _formatDuration(int seconds) {
    final min = seconds ~/ 60;
    final sec = seconds % 60;
    return '$min:${sec.toString().padLeft(2, '0')}';
  }

  /// v1.7.8 — STANDARD video size (user repro 2026-12-04: a sent
  /// video arrived as a tiny bubble — the 12.4 MB portrait video
  /// in his screenshot was ~65dp wide). The old code let
  /// AspectRatio size itself inside IntrinsicWidth with no width
  /// at all, so it collapsed. Now the bubble has an explicit
  /// size: width 62% of the screen (min 200dp, capped by the
  /// bubble max), height = width / aspect clamped 150–320dp; a
  /// portrait video taller than 320dp keeps its aspect by
  /// narrowing to height*aspect (180dp × 320dp — tall and
  /// readable, not tiny). Landscape keeps the full width.
  (double, double) _standardSize(double aspect) {
    final screenW = Responsive.widthOf(context);
    final maxW = Responsive.bubbleMaxWidth(context) - 24;
    var w = math.min(maxW, math.max(200.0, screenW * 0.62));
    var h = w / aspect;
    if (h > 320) {
      h = 320;
      w = h * aspect;
    } else if (h < 150) {
      h = 150;
    }
    return (w, h);
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready || _controller == null) {
      // Loading placeholder at the standard size, so the bubble
      // never jumps from tiny to full-size when the first frame
      // lands (v1.7.8 — the old placeholder was the small
      // 120–180dp image box).
      final (w, h) = _standardSize(9 / 16);
      return Container(
        height: h,
        width: w,
        alignment: Alignment.center,
        child: const CircularProgressIndicator(),
      );
    }
    final c = _controller!;
    final aspect = c.value.aspectRatio > 0 ? c.value.aspectRatio : 16 / 9;
    final (w, h) = _standardSize(aspect);
    final chipLabel = [
      if (widget.sizeBytes > 0) _formatSize(widget.sizeBytes),
      if (widget.durationSec > 0)
        _formatDuration(widget.durationSec)
      else if (c.value.duration.inSeconds > 0)
        _formatDuration(c.value.duration.inSeconds),
    ].join(' • ');
    return SizedBox(
      width: w,
      height: h,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // AspectRatio inside the fixed SizedBox: w/h already
          // equals the aspect in the normal case, so it fills
          // the box exactly; in the clamped-min-height case it
          // letterboxes (whole frame visible, never cropped or
          // stretched — same rule as the share viewer).
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: AspectRatio(aspectRatio: aspect, child: VideoPlayer(c)),
          ),
          Container(
            decoration: const BoxDecoration(
              color: Colors.black45,
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.play_arrow_rounded,
              size: 40,
              color: Colors.white,
            ),
          ),
          if (chipLabel.isNotEmpty)
            Positioned(
              left: 6,
              bottom: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  chipLabel,
                  style: const TextStyle(color: Colors.white, fontSize: 11),
                ),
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
  const _TypingBubble({this.label});

  /// Group chats (v1.4.12): who is typing — "X is typing…".
  /// 1-1 chats pass null and show just the dots, as before.
  final String? label;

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
        ? AppColors.otherBubbleDark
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
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.label != null) ...[
              Text(
                '${widget.label} is typing…',
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
            ],
            AnimatedBuilder(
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
          ],
        ),
      ),
    );
  }
}

/// One tile of the attachment grid (v1.1.35): a big rounded icon
/// with a label underneath.
class _AttachmentTile {
  const _AttachmentTile({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
}

/// One forward target (v1.6.1): display name + username + chat id
/// + avatar photo (URL/file) resolved before the sheet opens, so
/// rows never flash from initial-letter to photo.
class _ForwardTarget {
  const _ForwardTarget({
    required this.name,
    required this.username,
    required this.id,
    this.imageUrl,
    this.imageFile,
  });
  final String name;
  final String username;
  final String id;
  final String? imageUrl;
  final File? imageFile;
}

/// Forward picker sheet (v1.6.1): rounded top, drag handle,
/// "Forward to" + close, a preview card of WHAT is being
/// forwarded, a Signal-style search pill, then big home-style
/// avatar rows (Note to self first, then contacts) with a send
/// arrow. Rows stagger in with SlideFadeIn and shrink slightly
/// on press (PressScale + InkWell ripple). Tapping a row pops
/// its chat id at once — the send itself lives in
/// [_ChatScreenState._forwardMessage] and is unchanged.
class _ForwardSheet extends StatefulWidget {
  const _ForwardSheet({required this.message, required this.targets});
  final ChatMessage message;
  final List<_ForwardTarget> targets;

  @override
  State<_ForwardSheet> createState() => _ForwardSheetState();
}

class _ForwardSheetState extends State<_ForwardSheet> {
  final _searchCtrl = TextEditingController();
  var _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  bool _matches(_ForwardTarget t) {
    if (_query.isEmpty) return true;
    final q = _query.toLowerCase();
    return t.name.toLowerCase().contains(q) ||
        t.username.toLowerCase().contains(q);
  }

  /// Thumbnail for the preview card: the real local image for
  /// image / video / drawing, else a kind icon in a tinted tile.
  Widget _previewThumb(ColorScheme scheme, double size) {
    final m = widget.message;
    final hasThumb =
        (m.kind == MessageKind.image ||
            m.kind == MessageKind.video ||
            m.kind == MessageKind.drawing) &&
        m.filePath != null &&
        File(m.filePath!).existsSync();
    if (hasThumb) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.file(
          File(m.filePath!),
          width: size,
          height: size,
          fit: BoxFit.cover,
        ),
      );
    }
    final icon = switch (m.kind) {
      MessageKind.image => Icons.photo_rounded,
      MessageKind.video => Icons.videocam_rounded,
      MessageKind.voice => Icons.mic_rounded,
      MessageKind.document => Icons.description_rounded,
      MessageKind.sticker => Icons.emoji_emotions_rounded,
      MessageKind.drawing => Icons.brush_rounded,
      _ => Icons.chat_bubble_rounded,
    };
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: scheme.primaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Icon(icon, size: size * 0.55, color: scheme.onPrimaryContainer),
    );
  }

  Widget _targetRow(
    _ForwardTarget t,
    double avatarRadius,
    double nameSize,
    double subSize,
    double sendSize,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return PressScale(
      child: Material(
        color: Colors.transparent,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => Navigator.pop(context, t.id),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: Responsive.wPct(context, 0.04),
              vertical: Responsive.hPct(context, 0.012),
            ),
            child: Row(
              children: [
                UserAvatar(
                  name: t.name,
                  color: Colors.teal,
                  radius: avatarRadius,
                  imageUrl: t.imageUrl,
                  imageFile: t.imageFile,
                ),
                SizedBox(width: Responsive.wPct(context, 0.035)),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t.name,
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: scheme.onSurface,
                          fontSize: nameSize,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        t.username.isEmpty
                            ? 'Your private notes'
                            : '@${t.username}',
                        style: TextStyle(
                          color: scheme.onSurfaceVariant,
                          fontSize: subSize,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                Icon(Icons.send_rounded, size: sendSize, color: scheme.primary),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    // v1.6.1: % sizes, same scale as the v1.6.0 home tiles — on a
    // 360px phone: avatar radius ~29 (Ø ~58), name 18, subtitle
    // 15, title 20, hint 16, thumb ~50.
    final avatarRadius = math.min(Responsive.wPct(context, 0.08), 34.0);
    final nameSize = math.min(Responsive.wPct(context, 0.05), 20.0);
    final subSize = math.min(Responsive.wPct(context, 0.042), 17.0);
    final titleSize = math.min(Responsive.wPct(context, 0.055), 22.0);
    final hintSize = math.min(Responsive.wPct(context, 0.045), 17.0);
    final thumbSize = math.min(Responsive.wPct(context, 0.14), 56.0);
    final filtered = widget.targets.where(_matches).toList();
    final previewText = previewLabelFor(
      widget.message.text,
      widget.message.mediaKind ?? widget.message.kind.name,
    );
    return DraggableScrollableSheet(
      initialChildSize: 0.75,
      minChildSize: 0.5,
      maxChildSize: 0.95,
      expand: false,
      builder: (ctx, scrollController) => SafeArea(
        top: false,
        child: Column(
          children: [
            SizedBox(height: Responsive.hPct(context, 0.012)),
            Container(
              width: math.min(Responsive.wPct(context, 0.11), 40.0),
              height: math.max(Responsive.hPct(context, 0.006), 4.0),
              decoration: BoxDecoration(
                color: scheme.outlineVariant,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                Responsive.wPct(context, 0.05),
                Responsive.hPct(context, 0.015),
                Responsive.wPct(context, 0.02),
                Responsive.hPct(context, 0.008),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Forward to',
                      style: TextStyle(
                        fontSize: titleSize,
                        fontWeight: FontWeight.bold,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(
                      Icons.close_rounded,
                      size: math.min(Responsive.wPct(context, 0.06), 24.0),
                      color: scheme.onSurfaceVariant,
                    ),
                    tooltip: 'Close',
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            // Preview card: what is being forwarded.
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: Responsive.wPct(context, 0.05),
              ),
              child: Container(
                width: double.infinity,
                padding: EdgeInsets.all(Responsive.wPct(context, 0.03)),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  children: [
                    _previewThumb(scheme, thumbSize),
                    SizedBox(width: Responsive.wPct(context, 0.03)),
                    Expanded(
                      child: Text(
                        previewText,
                        style: TextStyle(
                          fontSize: subSize,
                          color: scheme.onSurface,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.015)),
            // Search pill (same Signal-style grey pill as Home).
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: Responsive.wPct(context, 0.05),
              ),
              child: TextField(
                controller: _searchCtrl,
                onChanged: (v) => setState(
                  () => _query = v.trim().toLowerCase().replaceFirst(
                    RegExp(r'^@'),
                    '',
                  ),
                ),
                decoration: InputDecoration(
                  prefixIcon: Icon(
                    Icons.search_rounded,
                    size: math.min(Responsive.wPct(context, 0.055), 24.0),
                    color: scheme.onSurfaceVariant,
                  ),
                  hintText: 'Search chats',
                  hintStyle: TextStyle(
                    color: isDark ? AppColors.hintDark : AppColors.hintLight,
                    fontSize: hintSize,
                  ),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          icon: Icon(
                            Icons.close_rounded,
                            size: math.min(
                              Responsive.wPct(context, 0.055),
                              20.0,
                            ),
                            color: scheme.onSurfaceVariant,
                          ),
                          tooltip: 'Clear search',
                          onPressed: () {
                            _searchCtrl.clear();
                            setState(() => _query = '');
                          },
                        ),
                  filled: true,
                  fillColor: isDark
                      ? AppColors.surfaceDark
                      : AppColors.surfaceLightLow,
                  // v1.6.2: visible 1px outline — the borderless
                  // #F6F6F6 fill on a white sheet was invisible.
                  border: OutlineInputBorder(
                    borderRadius: const BorderRadius.all(Radius.circular(24)),
                    borderSide: BorderSide(color: scheme.outlineVariant),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: const BorderRadius.all(Radius.circular(24)),
                    borderSide: BorderSide(color: scheme.outlineVariant),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: const BorderRadius.all(Radius.circular(24)),
                    borderSide: BorderSide(color: scheme.primary, width: 1.5),
                  ),
                  isDense: true,
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: Responsive.wPct(context, 0.04),
                    vertical: Responsive.hPct(context, 0.018),
                  ),
                ),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.01)),
            Expanded(
              child: filtered.isEmpty
                  ? Padding(
                      padding: EdgeInsets.fromLTRB(
                        Responsive.wPct(context, 0.05),
                        Responsive.hPct(context, 0.03),
                        Responsive.wPct(context, 0.05),
                        0,
                      ),
                      child: Text(
                        _query.isEmpty
                            ? 'No chats yet.'
                            : "No chats found for '@$_query'.",
                        style: TextStyle(
                          fontSize: subSize,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: scrollController,
                      padding: EdgeInsets.only(
                        bottom: Responsive.hPct(context, 0.02),
                      ),
                      itemCount: filtered.length,
                      itemBuilder: (c, i) => SlideFadeIn(
                        delay: Duration(
                          milliseconds: 40 + (i > 8 ? 8 : i) * 40,
                        ),
                        child: _targetRow(
                          filtered[i],
                          avatarRadius,
                          nameSize,
                          subSize,
                          math.min(Responsive.wPct(context, 0.055), 22.0),
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Delete chooser sheet (v1.4.24, restyled v1.6.1): exactly two
/// rows — "Delete for everyone" and "Delete for me". The bottom
/// sheet itself slides up (and back down on dismiss) via
/// showModalBottomSheet; the two rows stagger in with SlideFadeIn,
/// each a modern card with a tinted rounded icon tile, % sizes.
/// Delete for everyone is a FULL dark red card (white text + white
/// icon, v1.6.13 — was bright red scheme.error 0xFFD32F2F) when enabled; when disabled it is greyed out, not
/// tappable, with its explanation — behaviour unchanged, only
/// the look.
class _DeleteOptionsSheet extends StatelessWidget {
  const _DeleteOptionsSheet({required this.canDeleteBoth});

  final bool canDeleteBoth;

  Widget _option(
    BuildContext context, {
    required IconData icon,
    required Color iconColor,
    required Color tileColor,
    required String title,
    required String subtitle,
    required bool enabled,
    required bool dangerTitle,
    required VoidCallback? onTap,
    // v1.6.2: full red card — the old red icon on a red tile was
    // invisible (red on red, user could not see the delete icon).
    // When true and enabled, the WHOLE card is dark red (v1.6.13,
    // 0xFFB71C1C — was scheme.error bright red 0xFFD32F2F) with white
    // text and a white icon; when disabled it stays greyed out.
    bool fullDanger = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    // v1.6.1: % sizes — on a 360px phone: tile ~48, icon 24,
    // title 17, subtitle 14, row padding 16 vertical.
    final tileSize = math.min(Responsive.wPct(context, 0.13), 52.0);
    final iconSize = math.min(Responsive.wPct(context, 0.067), 26.0);
    final titleSize = math.min(Responsive.wPct(context, 0.045), 17.0);
    final subSize = math.min(Responsive.wPct(context, 0.036), 14.0);
    final isFullDanger = fullDanger && enabled;
    final card = Material(
      // v1.6.13: dark red 0xFFB71C1C (was scheme.error 0xFFD32F2F).
      color: isFullDanger ? AppColors.deleteRed : scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.wPct(context, 0.04),
            vertical: Responsive.hPct(context, 0.018),
          ),
          child: Row(
            children: [
              Container(
                width: tileSize,
                height: tileSize,
                decoration: BoxDecoration(
                  color: isFullDanger
                      ? Colors.white.withOpacity(0.22)
                      : tileColor,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(
                  icon,
                  color: isFullDanger ? Colors.white : iconColor,
                  size: iconSize,
                ),
              ),
              SizedBox(width: Responsive.wPct(context, 0.035)),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: titleSize,
                        color: isFullDanger
                            ? Colors.white
                            : (dangerTitle && enabled
                                  ? scheme.error
                                  : scheme.onSurface),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: subSize,
                        color: isFullDanger
                            ? Colors.white.withOpacity(0.85)
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: PressScale(enabled: enabled, child: card),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      padding: EdgeInsets.fromLTRB(
        Responsive.wPct(context, 0.05),
        Responsive.hPct(context, 0.012),
        Responsive.wPct(context, 0.05),
        Responsive.hPct(context, 0.025),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: math.min(Responsive.wPct(context, 0.11), 40.0),
              height: math.max(Responsive.hPct(context, 0.006), 4.0),
              decoration: BoxDecoration(
                color: scheme.outlineVariant,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.018)),
            Text(
              'Delete message',
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.05), 20.0),
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.016)),
            SlideFadeIn(
              delay: const Duration(milliseconds: 40),
              child: _option(
                context,
                icon: Icons.delete_forever_rounded,
                iconColor: canDeleteBoth
                    ? scheme.error
                    : scheme.onSurfaceVariant,
                tileColor: canDeleteBoth
                    ? scheme.errorContainer
                    : scheme.surfaceContainerHighest,
                title: 'Delete for everyone',
                subtitle: canDeleteBoth
                    ? 'This message will be removed for everyone.'
                    : 'Only your own 1-1 messages can be deleted for everyone.',
                enabled: canDeleteBoth,
                dangerTitle: true,
                // v1.6.2: whole card red, white text + white icon
                // (v1.6.13: dark red 0xFFB71C1C).
                fullDanger: true,
                onTap: canDeleteBoth
                    ? () => Navigator.pop(context, 'everyone')
                    : null,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.012)),
            SlideFadeIn(
              delay: const Duration(milliseconds: 120),
              child: _option(
                context,
                icon: Icons.delete_outline_rounded,
                iconColor: scheme.onSurfaceVariant,
                tileColor: scheme.surfaceContainerHighest,
                title: 'Delete for me',
                subtitle: 'This message will be removed for you only.',
                enabled: true,
                dangerTitle: false,
                onTap: () => Navigator.pop(context, 'me'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
