import 'package:flutter/material.dart';

enum MessageKind {
  text,
  image,
  video,
  voice,
  drawing,
  document,
  system,
  sticker,
}

/// Delivery status of MY OWN messages. Driven ONLY by real server /
/// recipient events — never by a UI timer:
/// * pending   — queued on this phone, not yet sent (offline outbox)
/// * sent      — the server acked it (`sent` / `queued` frame)
/// * delivered — the recipient's device received it (`delivered` frame)
/// * read      — the recipient opened the chat (`read` frame)
/// Incoming messages never carry a status (they are already here).
enum MessageStatus { pending, sent, delivered, read }

/// Sticker refs (v1.4.37, packs generalised v1.6.22): a sticker
/// message's text IS the ref, `sticker:<pack>:<name>` — the image
/// is a bundled asset, so the ref renders offline with no download.
/// Known packs: `default` (static PNGs) and `animated` (animated
/// WebP, v1.6.22). Group messages store `@sender: <text>`, so the
/// sender prefix is stripped before the check. Returns the pack and
/// name, or null for anything that is not a sticker ref — including
/// refs for packs this build does not know, so an unknown ref never
/// renders as a sticker (the render path's kind-based placeholder
/// covers it instead of raw text). Used by the render path AND by
/// [ChatMessage.fromJson], so a sticker saved with the wrong kind
/// (group envelope without media_kind, old sender, dropped field)
/// still renders as a sticker instead of raw text — the text, not
/// the kind flag, is the source of truth.
({String pack, String name})? stickerPackAndNameFromRef(String text) {
  var t = text.trim();
  final prefixMatch = RegExp(r'^@[^:]+: ').firstMatch(t);
  if (prefixMatch != null) t = t.substring(prefixMatch.end);
  const prefix = 'sticker:';
  if (!t.startsWith(prefix)) return null;
  final rest = t.substring(prefix.length);
  final sep = rest.indexOf(':');
  if (sep <= 0) return null;
  final pack = rest.substring(0, sep);
  final name = rest.substring(sep + 1).trim();
  if (name.isEmpty) return null;
  if (pack != 'default' && pack != 'animated') return null;
  return (pack: pack, name: name);
}

String? stickerNameFromRef(String text) {
  return stickerPackAndNameFromRef(text)?.name;
}

/// Home inbox preview label for a message (v1.4.42): the text wins
/// when non-empty (text message, or captioned media); a text-less
/// media message shows its own kind label — "🎤 Voice message",
/// "📷 Photo" — instead of the generic "New message" the inbox
/// used to show for every media arrival. A sticker ref shows
/// "Sticker", never the raw `sticker:<pack>:<name>` text.
/// [kind] is a [MessageKind] name or a mediaKind string
/// ('image' | 'video' | 'voice' | 'document' | 'drawing' |
/// 'sticker'). Same labels as the reply-quote media labels in
/// ChatScreen, so the inbox, the quote and the notification agree.
String previewLabelFor(String text, String? kind) {
  if (stickerNameFromRef(text) != null) return 'Sticker';
  if (text.trim().isNotEmpty) return text;
  return switch (kind) {
    'image' => '📷 Photo',
    'video' => '🎥 Video',
    'voice' => '🎤 Voice message',
    'document' => '📄 Document',
    'drawing' => '✏️ Drawing',
    'sticker' => 'Sticker',
    _ => 'New message',
  };
}

class ChatMessage {
  ChatMessage({
    required this.id,
    required this.chatId,
    required this.text,
    required this.isMine,
    required this.time,
    this.kind = MessageKind.text,
    this.edited = false,
    this.isRead = false,
    this.isSending = false,
    this.deletedBy,
    this.uploadProgress = -1,
    this.isScheduled = false,
    this.scheduledFor,
    this.replyTo,
    // WhatsApp-style reply quote (v1.4.30): replyTo alone was only
    // the quoted TEXT — no sender, no kind, no id, and it never
    // travelled to the other phone. These travel in the envelope
    // (1-1) / group message body and are persisted with the message.
    this.replySenderName,
    this.replySenderIsMine = false,
    this.replyKind,
    this.replyId,
    this.durationSec = 0,
    this.playbackSpeed = 1.0,
    Map<String, String>? reactions,
    this.filePath,
    this.fileName,
    this.fileSizeBytes = 0,
    this.mediaId,
    this.mediaKind,
    this.mediaUnavailable = false,
    this.status = MessageStatus.sent,
    this.clientMsgId,
    List<String>? readBy,
    this.viewOnce = false,
    this.viewOnceOpened = false,
    this.encrypted = false,
    this.decryptFailed = false,
    this.mediaKey,
    this.mediaDecryptFailed = false,
    List<double>? waveform,
  }) : reactions = reactions ?? {},
       readBy = readBy ?? [],
       waveform = waveform ?? const [];

  final String id;
  final String chatId;
  String text;
  final bool isMine;
  final DateTime time;
  final MessageKind kind;
  bool edited;

  /// Delete-for-both tombstone (v1.4.2): the username of who deleted
  /// this message for everyone, or null. The bubble then shows a
  /// grey italic "X deleted this message" row instead of the content,
  /// and the inbox preview shows the same line, so it is visible who
  /// deleted it. Persisted.
  String? deletedBy;

  /// Upload progress of a media message being sent (v1.4.2):
  /// -1 = not uploading, -2 = compressing, 0..1 = fraction uploaded.
  /// Transient UI state only — never persisted (see toJson).
  double uploadProgress;

  /// Upload amount + speed (v1.4.5): bytes sent / total + the
  /// measured average speed (bytes/second). Transient — never
  /// persisted, like uploadProgress above.
  int uploadSentBytes = 0;
  int uploadTotalBytes = 0;
  double uploadSpeedBps = 0;

  /// Download amount + speed (v1.4.5): bytes received / total +
  /// average speed, plus [downloadInProgress] from tap until the
  /// file lands or fails. Transient — never persisted.
  int downloadReceivedBytes = 0;
  int downloadTotalBytes = 0;
  double downloadSpeedBps = 0;
  bool downloadInProgress = false;

  /// Media download outcome (v1.4.37, auto-download): [downloadFailed]
  /// is transient — the last attempt failed (offline, timeout) and
  /// the bubble offers a retry tap. [mediaUnavailable] (declared
  /// with the media fields below) is PERSISTED — the server
  /// answered 404, so the file is gone for good (wiped by a Render
  /// redeploy before it was ever downloaded, or past the 7-day
  /// media TTL); the bubble says so honestly instead of offering
  /// a dead "Tap to download" forever.
  bool downloadFailed = false;

  bool isRead;
  bool isSending;

  /// Real delivery status (see MessageStatus). `isRead` / `isSending`
  /// are kept for old saved messages and for code that reads them;
  /// `status` is the source of truth for ticks from v1.0.0.
  MessageStatus status;

  /// The client-generated id for this message (UUID v4 from
  /// ChatService). For my own messages this equals `id`; for
  /// incoming ones it is the server envelope id. Dedup key.
  final String? clientMsgId;

  /// Group chats: usernames that have read this message (their
  /// avatars are shown under the bubble). 1-1 chats use `status`.
  final List<String> readBy;
  bool isScheduled;
  DateTime? scheduledFor;
  final String? replyTo;

  /// Quoted sender's display name/username (null = unknown, e.g.
  /// replies from before v1.4.30 that only stored the text).
  final String? replySenderName;

  /// True when the quoted message was written by me — the quote
  /// header shows "You" instead of a name.
  final bool replySenderIsMine;

  /// Kind of the quoted message ('text' | 'image' | 'video' |
  /// 'voice' | 'document' | 'drawing' | 'sticker'). Non-text
  /// quotes show a media label (+ thumbnail when the file is on
  /// this phone) instead of raw text.
  final String? replyKind;

  /// Id of the quoted message — tapping the quote jumps to it.
  final String? replyId;

  /// Voice (and video) length in whole seconds. Mutable (v1.4.41):
  /// the bubble probes the audio file when a received voice arrived
  /// without a duration (old senders never sent one) and fills it
  /// in in place, like filePath/mediaId above.
  int durationSec;
  double playbackSpeed;

  /// Reactions (v1.4.5): one emoji per person, keyed by username —
  /// so both sides can react and the counts work. The map itself is
  /// mutable (entries are added/removed in place); only the
  /// reference is final.
  final Map<String, String> reactions;

  /// Reaction chip text (v1.4.5): each distinct emoji once, plus
  /// the total count when more than one person reacted — "❤️ 2"
  /// when both picked ❤️, "❤️ 😂 2" when they differ.
  String get reactionLabel {
    if (reactions.isEmpty) return '';
    final distinct = reactions.values.toSet().toList();
    final label = distinct.join(' ');
    return reactions.length > 1 ? '$label ${reactions.length}' : label;
  }

  /// Local file for image / video / voice / document / drawing
  /// messages (path inside the app documents directory). Null for
  /// plain text. Persisted with the message — this is what makes
  /// media survive leaving the chat and restarting the app.
  /// Mutable (v1.4.2): sending finalises them in place — compression
  /// swaps in the smaller file and the upload fills in mediaId —
  /// instead of replacing the whole message object.
  String? filePath;
  String? fileName;
  int fileSizeBytes;

  /// Server media id (POST /media/upload) for live chats, so the
  /// other side can download the file once. Null for local-only
  /// messages (Note to self). mediaKind is the true kind
  /// ('image' | 'video' | 'voice' | 'document' | 'drawing').
  String? mediaId;
  String? mediaKind;

  /// Persisted with the message (see [mediaUnavailable] above).
  bool mediaUnavailable;

  /// View-once voice (the "1" circle in the recorder, WhatsApp
  /// style): the receiver can play it exactly once. [viewOnceOpened]
  /// is true after that one play — the file is deleted and the
  /// bubble shows "Opened" instead of a player.
  final bool viewOnce;
  bool viewOnceOpened;

  /// E2EE (v2.0.9): this message travelled encrypted (X25519 +
  /// AES-256-GCM) — the bubble shows a lock. Persisted with the
  /// message (messages are stored as JSON, no DB migration).
  bool encrypted;

  /// E2EE (v2.0.9): the envelope was encrypted but could not be
  /// decrypted (peer reinstalled, tampered). Transient — the bubble
  /// shows the "couldn't decrypt" placeholder instead; never
  /// persisted (the ciphertext itself is never stored).
  bool decryptFailed;

  /// E2EE media key (v2.1.0): the per-file media key material
  /// (base64url JSON {"k","n"}) for this message's file, DECRYPTED
  /// — it is what MediaDownloader uses to decrypt the downloaded
  /// bytes. Persisted with the message (the phone's own storage is
  /// trusted); null for plaintext media and for text messages.
  /// For my own sent media this is the key I generated at send time
  /// (so a forward can re-encrypt it for the next recipient).
  String? mediaKey;

  /// E2EE (v2.1.0): the file is ciphertext but its key could not
  /// be decrypted (my map entry missing / wrong key). Transient —
  /// the bubble shows "couldn't decrypt" and never downloads the
  /// file (downloading would burn the server's download-once copy
  /// for nothing).
  bool mediaDecryptFailed;

  /// Voice waveform: the mic levels (0..1) sampled while recording,
  /// sent with the message so the bubble draws the real WhatsApp
  /// waveform instead of a plain line. Empty for non-voice messages
  /// and for voices from before this field existed.
  final List<double> waveform;

  Map<String, dynamic> toJson() => {
    'id': id,
    'chatId': chatId,
    'text': text,
    'isMine': isMine,
    'time': time.toIso8601String(),
    'kind': kind.name,
    'edited': edited,
    'deletedBy': deletedBy,
    'isRead': isRead,
    'status': status.name,
    'clientMsgId': clientMsgId ?? id,
    'readBy': readBy,
    'isScheduled': isScheduled,
    'scheduledFor': scheduledFor?.toIso8601String(),
    'replyTo': replyTo,
    'replySenderName': replySenderName,
    'replySenderIsMine': replySenderIsMine,
    'replyKind': replyKind,
    'replyId': replyId,
    'durationSec': durationSec,
    'reactions': reactions,
    'filePath': filePath,
    'fileName': fileName,
    'fileSizeBytes': fileSizeBytes,
    'mediaId': mediaId,
    'mediaKind': mediaKind,
    'mediaUnavailable': mediaUnavailable,
    'viewOnce': viewOnce,
    'viewOnceOpened': viewOnceOpened,
    'encrypted': encrypted,
    'mediaKey': mediaKey,
    'waveform': waveform,
  };

  factory ChatMessage.fromJson(Map<String, dynamic> j) {
    MessageKind kind = MessageKind.text;
    try {
      kind = MessageKind.values.byName(j['kind'] as String? ?? 'text');
    } catch (_) {
      kind = MessageKind.text;
    }
    // Sticker healing (v1.4.37): a sticker ref in the text IS a
    // sticker, whatever kind was saved — rows saved before the
    // group envelope carried media_kind (or with a dropped field)
    // come back as stickers instead of raw "sticker:..." text.
    final savedText = j['text'] as String? ?? '';
    final stickerName = stickerNameFromRef(savedText);
    if (stickerName != null) kind = MessageKind.sticker;
    return ChatMessage(
      id: j['id'] as String? ?? '',
      chatId: j['chatId'] as String? ?? '',
      text: j['text'] as String? ?? '',
      isMine: j['isMine'] as bool? ?? false,
      time: DateTime.tryParse(j['time'] as String? ?? '') ?? DateTime.now(),
      kind: kind,
      edited: j['edited'] as bool? ?? false,
      deletedBy: j['deletedBy'] as String?,
      isRead: j['isRead'] as bool? ?? false,
      // Old saves have no `status`: derive it from the old flags so
      // ticks do not regress to "pending" for already-sent messages.
      status: _statusFromJson(j),
      clientMsgId: j['clientMsgId'] as String? ?? j['id'] as String?,
      readBy:
          (j['readBy'] as List?)?.map((e) => e.toString()).toList() ??
          <String>[],
      isScheduled: j['isScheduled'] as bool? ?? false,
      scheduledFor: j['scheduledFor'] == null
          ? null
          : DateTime.tryParse(j['scheduledFor'] as String),
      replyTo: j['replyTo'] as String?,
      replySenderName: j['replySenderName'] as String?,
      replySenderIsMine: j['replySenderIsMine'] as bool? ?? false,
      replyKind: j['replyKind'] as String?,
      replyId: j['replyId'] as String?,
      durationSec: (j['durationSec'] as num?)?.toInt() ?? 0,
      reactions: _reactionsFromJson(j['reactions']),
      filePath: j['filePath'] as String?,
      fileName: j['fileName'] as String?,
      fileSizeBytes: (j['fileSizeBytes'] as num?)?.toInt() ?? 0,
      mediaId: j['mediaId'] as String?,
      mediaKind: stickerName != null ? 'sticker' : j['mediaKind'] as String?,
      mediaUnavailable: j['mediaUnavailable'] as bool? ?? false,
      viewOnce: j['viewOnce'] as bool? ?? false,
      viewOnceOpened: j['viewOnceOpened'] as bool? ?? false,
      encrypted: j['encrypted'] as bool? ?? false,
      mediaKey: j['mediaKey'] as String?,
      waveform:
          (j['waveform'] as List?)
              ?.map((e) => (e as num).toDouble())
              .toList() ??
          const [],
    );
  }
}

/// Backwards-compatible reactions parse (v1.4.5): the new format
/// is a username -> emoji map. Old saves stored a plain list with
/// just MY reaction — it comes back under the legacy 'me' key, and
/// my next reaction replaces it with my real username.
Map<String, String> _reactionsFromJson(dynamic raw) {
  if (raw is Map) {
    return raw.map((k, v) => MapEntry(k.toString(), v.toString()));
  }
  if (raw is List && raw.isNotEmpty) {
    return {'me': raw.first.toString()};
  }
  return <String, String>{};
}

/// Backwards-compatible status parse: explicit `status` wins; old
/// saves fall back to `isRead` / `isSending`.
MessageStatus _statusFromJson(Map<String, dynamic> j) {
  final raw = j['status'] as String?;
  if (raw != null) {
    try {
      return MessageStatus.values.byName(raw);
    } catch (_) {}
  }
  if (j['isRead'] as bool? ?? false) return MessageStatus.read;
  if (j['isSending'] as bool? ?? false) return MessageStatus.pending;
  return MessageStatus.sent;
}

class ChatItem {
  ChatItem({
    required this.id,
    required this.name,
    required this.username,
    required this.lastMessage,
    required this.time,
    this.unread = 0,
    this.pinned = false,
    this.disappearing = 'Off',
    required this.avatarColor,
    this.isGroup = false,
    this.groupId,
    this.members = const [],
    this.online = false,
    this.isRequest = false,
    this.avatarUrl,
    this.avatarPath,
  });

  final String id;
  final String name;
  final String username;
  String lastMessage;
  final DateTime time;
  int unread;
  final bool pinned;
  String disappearing;
  final Color avatarColor;
  final bool isGroup;

  /// Server group id (only when isGroup is true).
  final String? groupId;

  /// Member usernames (only when isGroup is true).
  final List<String> members;
  final bool online;
  final bool isRequest;

  /// Server avatar image URL for this contact (null = no photo
  /// known / group / note-to-self — UserAvatar then shows the
  /// initial letter). v1.1.26: Home fills this from the cached
  /// profile, so the inbox list finally shows real photos.
  final String? avatarUrl;

  /// Saved photo file on this phone (AvatarCache, v1.1.27) — the
  /// offline avatar. UserAvatar prefers this over [avatarUrl].
  final String? avatarPath;
}

/// Username rules: 4-32 chars (user asked for min 4, was 5),
/// lowercase English, digits, dot, underscore; must not start
/// with a digit. Server enforces the same (auth.rs).
String? validateUsername(String value) {
  final v = value.trim();
  if (v.length < 4 || v.length > 32) {
    return 'Username must be 4-32 characters.';
  }
  if (!RegExp(r'^[a-z][a-z0-9._]*$').hasMatch(v)) {
    return 'Lowercase letters, digits, dot and underscore only. Must not start with a digit.';
  }
  return null;
}

String? validatePassword(String value) {
  // Min 4 (user asked for 4, was 8). Server enforces the same (auth.rs).
  if (value.length < 4) return 'Password must be at least 4 characters.';
  return null;
}
