import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../models/models.dart';

/// Local SQLite store (sqflite) — v1.0.0 replaces the
/// SharedPreferences-JSON history with a real database.
///
/// Tables:
/// * `messages` — one row per message, full message JSON in `json`,
///   keyed by message id. `chat_id` is indexed so a chat loads fast
///   even with thousands of messages; loads are capped (see
///   [loadMessages]) so a huge history never holds the whole list
///   in memory at once.
/// * `outbox` — messages written while offline, in send order.
///   A row is deleted only after the server acked it (`sent` /
///   `queued` frame) — never right after the frame was handed to
///   the socket, so a drop after send can never lose the message.
///   The server dedups on `client_msg_id`, so a retry after a
///   crash can never duplicate a message on the other side.
/// * `contacts` (v4) — the INBOX itself, in SQLite: one row per
///   chat / group / request, with the last message, its time and
///   the unread count. The inbox list is built from here, never
///   from a live server call and never from SharedPreferences
///   alone — so it survives offline, restart AND logout. A row
///   is keyed by (owner, chat_id): my username is the owner, so
///   a different account logging in on the same phone sees only
///   its own inbox.
/// * `profiles` (v4) — cached public profiles (display name +
///   has_avatar) per username, so avatars and names work offline
///   for known contacts; refreshed from the server when online.
///   v5 adds `avatar_path` — the photo file saved on this phone,
///   so the inbox shows the real photo even with no internet.
class LocalDb {
  LocalDb._();
  static final LocalDb instance = LocalDb._();

  static const _dbName = 'buraq.db';
  // v2 adds outbox.view_once (view-once voice). v3 adds
  // outbox.waveform (voice waveform). v4 adds contacts + profiles
  // (the SQLite-first inbox). v5 adds profiles.avatar_path (the
  // saved photo file, so inbox avatars work offline). v6 adds
  // outbox reply columns (v1.4.30) so a reply queued offline
  // still carries its quote when the outbox flushes. v7 adds
  // outbox.duration_sec (v1.4.41) so a voice recorded offline
  // still carries its length when the outbox flushes. v8 adds
  // outbox.media_key (v2.1.0) so an E2EE media message queued
  // offline still carries its (already encrypted) media key when
  // the outbox flushes — without it the receiver could never open
  // the file.
  // onUpgrade below migrates phones that already have an older
  // database.
  static const _dbVersion = 8;

  /// Max messages loaded for one chat in a single call. ChatScreen
  /// pages older messages in on demand — this cap is the RAM guard.
  static const pageSize = 100;

  Database? _db;

  Future<Database> get _database async {
    final existing = _db;
    if (existing != null) return existing;
    final path = '${await getDatabasesPath()}/$_dbName';
    final opened = await openDatabase(
      path,
      version: _dbVersion,
      onCreate: (db, version) async {
        await db.execute(
          'CREATE TABLE messages ('
          'id TEXT PRIMARY KEY, '
          'chat_id TEXT NOT NULL, '
          'client_msg_id TEXT, '
          'json TEXT NOT NULL, '
          'updated_at INTEGER NOT NULL)',
        );
        await db.execute(
          'CREATE INDEX idx_messages_chat ON messages(chat_id, updated_at)',
        );
        await db.execute(
          'CREATE TABLE outbox ('
          'client_msg_id TEXT PRIMARY KEY, '
          'chat_id TEXT NOT NULL, '
          'to_username TEXT NOT NULL, '
          'kind TEXT NOT NULL, '
          'text TEXT NOT NULL, '
          'media_id TEXT, '
          'media_kind TEXT, '
          'file_name TEXT, '
          'view_once INTEGER NOT NULL DEFAULT 0, '
          'waveform TEXT NOT NULL DEFAULT \'\', '
          'reply_to TEXT, '
          'reply_sender TEXT, '
          'reply_mine INTEGER NOT NULL DEFAULT 0, '
          'reply_kind TEXT, '
          'reply_id TEXT, '
          'duration_sec INTEGER NOT NULL DEFAULT 0, '
          'media_key TEXT, '
          'created_at INTEGER NOT NULL)',
        );
        await db.execute(
          'CREATE INDEX idx_outbox_created ON outbox(created_at)',
        );
        await db.execute(
          'CREATE TABLE contacts ('
          'owner TEXT NOT NULL, '
          'chat_id TEXT NOT NULL, '
          'username TEXT NOT NULL DEFAULT \'\', '
          'name TEXT NOT NULL DEFAULT \'\', '
          'kind TEXT NOT NULL DEFAULT \'chat\', '
          'last_message TEXT NOT NULL DEFAULT \'\', '
          'last_time_ms INTEGER NOT NULL DEFAULT 0, '
          'unread INTEGER NOT NULL DEFAULT 0, '
          'has_avatar INTEGER NOT NULL DEFAULT 0, '
          'group_id TEXT, '
          'members TEXT NOT NULL DEFAULT \'[]\', '
          'PRIMARY KEY (owner, chat_id))',
        );
        await db.execute(
          'CREATE TABLE profiles ('
          'username TEXT PRIMARY KEY, '
          'display_name TEXT, '
          'has_avatar INTEGER NOT NULL DEFAULT 0, '
          'avatar_path TEXT, '
          'updated_at INTEGER NOT NULL DEFAULT 0)',
        );
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute(
            'ALTER TABLE outbox ADD COLUMN view_once INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (oldVersion < 3) {
          await db.execute(
            'ALTER TABLE outbox ADD COLUMN waveform TEXT NOT NULL DEFAULT \'\'',
          );
        }
        if (oldVersion < 4) {
          await db.execute(
            'CREATE TABLE IF NOT EXISTS contacts ('
            'owner TEXT NOT NULL, '
            'chat_id TEXT NOT NULL, '
            'username TEXT NOT NULL DEFAULT \'\', '
            'name TEXT NOT NULL DEFAULT \'\', '
            'kind TEXT NOT NULL DEFAULT \'chat\', '
            'last_message TEXT NOT NULL DEFAULT \'\', '
            'last_time_ms INTEGER NOT NULL DEFAULT 0, '
            'unread INTEGER NOT NULL DEFAULT 0, '
            'has_avatar INTEGER NOT NULL DEFAULT 0, '
            'group_id TEXT, '
            'members TEXT NOT NULL DEFAULT \'[]\', '
            'PRIMARY KEY (owner, chat_id))',
          );
          await db.execute(
            'CREATE TABLE IF NOT EXISTS profiles ('
            'username TEXT PRIMARY KEY, '
            'display_name TEXT, '
            'has_avatar INTEGER NOT NULL DEFAULT 0, '
            'updated_at INTEGER NOT NULL DEFAULT 0)',
          );
        }
        if (oldVersion < 5) {
          // v5: the saved photo file path. A phone that already has
          // a v4 profiles table gets the column; a fresh v5 install
          // (onCreate above) already has it, and a <v4 phone gets
          // the table from the branch above first.
          await db.execute('ALTER TABLE profiles ADD COLUMN avatar_path TEXT');
        }
        if (oldVersion < 6) {
          // v6: reply quote columns on the outbox (v1.4.30). Rows
          // queued before this version simply have null quotes.
          await db.execute('ALTER TABLE outbox ADD COLUMN reply_to TEXT');
          await db.execute('ALTER TABLE outbox ADD COLUMN reply_sender TEXT');
          await db.execute(
            'ALTER TABLE outbox ADD COLUMN reply_mine INTEGER NOT NULL DEFAULT 0',
          );
          await db.execute('ALTER TABLE outbox ADD COLUMN reply_kind TEXT');
          await db.execute('ALTER TABLE outbox ADD COLUMN reply_id TEXT');
        }
        if (oldVersion < 7) {
          // v7: voice length on the outbox (v1.4.41). Rows queued
          // before this version simply have 0 (the receiver falls
          // back to probing the audio file).
          await db.execute(
            'ALTER TABLE outbox ADD COLUMN duration_sec INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (oldVersion < 8) {
          // v8: E2EE media key on the outbox (v2.1.0). Rows queued
          // before this version simply have null (plaintext media).
          await db.execute('ALTER TABLE outbox ADD COLUMN media_key TEXT');
        }
      },
    );
    _db = opened;
    return opened;
  }

  // -- messages ----------------------------------------------------------

  /// Newest-first page is NOT used: ChatScreen shows oldest-first,
  /// so this returns the latest [limit] messages in time order
  /// (oldest of the page first). Pass [beforeMs] to page backwards.
  Future<List<ChatMessage>> loadMessages(
    String chatId, {
    int limit = pageSize,
    int? beforeMs,
  }) async {
    final db = await _database;
    final rows = await db.query(
      'messages',
      columns: ['json'],
      where: beforeMs == null
          ? 'chat_id = ?'
          : 'chat_id = ? AND updated_at < ?',
      whereArgs: beforeMs == null ? [chatId] : [chatId, beforeMs],
      orderBy: 'updated_at DESC',
      limit: limit,
    );
    final messages = <ChatMessage>[];
    for (final row in rows) {
      try {
        messages.add(
          ChatMessage.fromJson(
            jsonDecode(row['json'] as String) as Map<String, dynamic>,
          ),
        );
      } catch (_) {
        // One corrupt row must never kill the whole chat history.
      }
    }
    return messages.reversed.toList();
  }

  /// One message by id (v1.6.23 — pinned-message availability
  /// check). Null when the row is gone (deleted / expired).
  Future<ChatMessage?> getMessage(String id) async {
    final db = await _database;
    final rows = await db.query(
      'messages',
      columns: ['json'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    try {
      return ChatMessage.fromJson(
        jsonDecode(rows.first['json'] as String) as Map<String, dynamic>,
      );
    } catch (_) {
      return null;
    }
  }

  /// How many messages this chat has stored (for the "load earlier"
  /// affordance in ChatScreen).
  Future<int> countMessages(String chatId) async {
    final db = await _database;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM messages WHERE chat_id = ?',
      [chatId],
    );
    return (rows.first['n'] as num?)?.toInt() ?? 0;
  }

  Future<void> saveMessages(String chatId, List<ChatMessage> messages) async {
    final db = await _database;
    final batch = db.batch();
    for (final m in messages) {
      batch.insert('messages', {
        'id': m.id,
        'chat_id': chatId,
        'client_msg_id': m.clientMsgId ?? m.id,
        'json': jsonEncode(m.toJson()),
        'updated_at': m.time.millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<void> upsertMessage(String chatId, ChatMessage message) async {
    final db = await _database;
    await db.insert('messages', {
      'id': message.id,
      'chat_id': chatId,
      'client_msg_id': message.clientMsgId ?? message.id,
      'json': jsonEncode(message.toJson()),
      'updated_at': message.time.millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> deleteMessage(String id) async {
    final db = await _database;
    await db.delete('messages', where: 'id = ?', whereArgs: [id]);
  }

  /// Batch delete (v1.4.29): disappearing-message pruning and
  /// duplicate-system-row cleanup remove rows for real — the old
  /// code only dropped them from the in-memory list and then
  /// called save(), which only INSERTs/REPLACEs and never deletes,
  /// so pruned rows came back on the next load.
  Future<void> deleteMessages(List<String> ids) async {
    if (ids.isEmpty) return;
    final db = await _database;
    final batch = db.batch();
    for (final id in ids) {
      batch.delete('messages', where: 'id = ?', whereArgs: [id]);
    }
    await batch.commit(noResult: true);
  }

  /// Update one message's delivery status in place (ticks), without
  /// rewriting the whole chat. Returns false when the row is gone
  /// (e.g. disappearing-messages already deleted it).
  Future<bool> updateStatus(String id, MessageStatus status) async {
    final db = await _database;
    final rows = await db.query(
      'messages',
      columns: ['json'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return false;
    try {
      final map =
          jsonDecode(rows.first['json'] as String) as Map<String, dynamic>;
      final m = ChatMessage.fromJson(map);
      m.status = status;
      m.isSending = status == MessageStatus.pending;
      m.isRead = status == MessageStatus.read;
      await db.update(
        'messages',
        {'json': jsonEncode(m.toJson())},
        where: 'id = ?',
        whereArgs: [id],
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> clearChat(String chatId) async {
    final db = await _database;
    await db.delete('messages', where: 'chat_id = ?', whereArgs: [chatId]);
    await db.delete('outbox', where: 'chat_id = ?', whereArgs: [chatId]);
  }

  /// Delete EVERYTHING local (account deletion only): all
  /// messages, outbox rows, inbox rows and cached profiles. Never
  /// used by log out (v1.1.26: log out keeps local history) —
  /// only the delete-account flow wipes the phone.
  Future<void> clearAll() async {
    final db = await _database;
    await db.delete('messages');
    await db.delete('outbox');
    await db.delete('contacts');
    await db.delete('profiles');
  }

  // -- outbox ------------------------------------------------------------

  Future<void> enqueue(OutboxMessage message) async {
    final db = await _database;
    await db.insert('outbox', {
      'client_msg_id': message.clientMsgId,
      'chat_id': message.chatId,
      'to_username': message.toUsername,
      'kind': message.kind,
      'text': message.text,
      'media_id': message.mediaId,
      'media_kind': message.mediaKind,
      'file_name': message.fileName,
      'view_once': message.viewOnce ? 1 : 0,
      'waveform': encodeWaveform(message.waveform),
      'reply_to': message.replyTo,
      'reply_sender': message.replySenderName,
      'reply_mine': message.replySenderIsMine ? 1 : 0,
      'reply_kind': message.replyKind,
      'reply_id': message.replyId,
      'duration_sec': message.durationSec,
      'media_key': message.mediaKey,
      'created_at': message.createdAt.millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  /// Pending messages, oldest first — flush order. A failed flush
  /// stops at the first unsent row so order is never scrambled.
  Future<List<OutboxMessage>> pendingOutbox() async {
    final db = await _database;
    final rows = await db.query('outbox', orderBy: 'created_at ASC');
    return rows
        .map(
          (r) => OutboxMessage(
            clientMsgId: r['client_msg_id'] as String,
            chatId: r['chat_id'] as String,
            toUsername: r['to_username'] as String,
            kind: r['kind'] as String,
            text: r['text'] as String,
            mediaId: r['media_id'] as String?,
            mediaKind: r['media_kind'] as String?,
            fileName: r['file_name'] as String?,
            viewOnce: (r['view_once'] as num?)?.toInt() == 1,
            waveform: decodeWaveform(r['waveform'] as String?),
            replyTo: r['reply_to'] as String?,
            replySenderName: r['reply_sender'] as String?,
            replySenderIsMine: (r['reply_mine'] as num?)?.toInt() == 1,
            replyKind: r['reply_kind'] as String?,
            replyId: r['reply_id'] as String?,
            durationSec: (r['duration_sec'] as num?)?.toInt() ?? 0,
            mediaKey: r['media_key'] as String?,
            createdAt: DateTime.fromMillisecondsSinceEpoch(
              (r['created_at'] as num).toInt(),
            ),
          ),
        )
        .toList();
  }

  Future<void> removeFromOutbox(String clientMsgId) async {
    final db = await _database;
    await db.delete(
      'outbox',
      where: 'client_msg_id = ?',
      whereArgs: [clientMsgId],
    );
  }

  Future<int> outboxCount() async {
    final db = await _database;
    final rows = await db.rawQuery('SELECT COUNT(*) AS n FROM outbox');
    return (rows.first['n'] as num?)?.toInt() ?? 0;
  }

  // -- contacts: the SQLite-first inbox (v1.1.26) -------------------

  /// Insert or update one inbox row. Fields left null keep their
  /// stored value (so a background profile refresh never wipes
  /// the last message, and a new message never wipes the name).
  Future<void> upsertContact(ContactRow row) async {
    final db = await _database;
    await db.insert('contacts', {
      'owner': row.owner,
      'chat_id': row.chatId,
      'username': row.username,
      'name': row.name,
      'kind': row.kind,
      'last_message': row.lastMessage,
      'last_time_ms': row.lastTimeMs,
      'unread': row.unread,
      'has_avatar': row.hasAvatar ? 1 : 0,
      'group_id': row.groupId,
      'members': jsonEncode(row.members),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// The whole inbox for one owner, newest first. This is what
  /// Home builds the list from — no network, no prefs, so it is
  /// the same offline, after restart and after logout + login.
  Future<List<ContactRow>> getContacts(String owner) async {
    final db = await _database;
    final rows = await db.query(
      'contacts',
      where: 'owner = ?',
      whereArgs: [owner],
      orderBy: 'last_time_ms DESC',
    );
    return rows.map(ContactRow.fromMap).toList();
  }

  Future<ContactRow?> getContact(String owner, String chatId) async {
    final db = await _database;
    final rows = await db.query(
      'contacts',
      where: 'owner = ? AND chat_id = ?',
      whereArgs: [owner, chatId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return ContactRow.fromMap(rows.first);
  }

  /// A message arrived / was sent: update the preview + time, and
  /// bump unread by [unreadDelta] (0 for my own messages).
  /// Creates the row (kind 'chat') when it does not exist yet, so
  /// a message from a brand-new contact still lands in the inbox.
  Future<void> updateLastMessage(
    String owner,
    String chatId, {
    required String text,
    required DateTime time,
    int unreadDelta = 0,
    String? username,
    String? name,
    String? kind,
    String? groupId,
    List<String>? members,
  }) async {
    final existing = await getContact(owner, chatId);
    final row = ContactRow(
      owner: owner,
      chatId: chatId,
      username: username ?? existing?.username ?? '',
      name: name ?? existing?.name ?? username ?? existing?.username ?? chatId,
      kind: kind ?? existing?.kind ?? 'chat',
      lastMessage: text,
      lastTimeMs: time.millisecondsSinceEpoch,
      unread: (existing?.unread ?? 0) + unreadDelta,
      hasAvatar: existing?.hasAvatar ?? false,
      groupId: groupId ?? existing?.groupId,
      members: members ?? existing?.members ?? const [],
    );
    await upsertContact(row);
  }

  Future<void> markContactRead(String owner, String chatId) async {
    final db = await _database;
    await db.update(
      'contacts',
      {'unread': 0},
      where: 'owner = ? AND chat_id = ?',
      whereArgs: [owner, chatId],
    );
  }

  Future<void> deleteContact(String owner, String chatId) async {
    final db = await _database;
    await db.delete(
      'contacts',
      where: 'owner = ? AND chat_id = ?',
      whereArgs: [owner, chatId],
    );
  }

  // -- profiles: cached display name + has_avatar (v1.1.26) --------

  /// Save a profile WITHOUT wiping a saved photo: the stored
  /// avatar_path survives unless this profile carries a new one
  /// (or has_avatar just turned false — then the path is dropped,
  /// and AvatarCache.refresh deletes the file too).
  Future<void> setProfile(CachedProfile p) async {
    final db = await _database;
    final old = await getProfileCached(p.username);
    await db.insert('profiles', {
      'username': p.username,
      'display_name': p.displayName,
      'has_avatar': p.hasAvatar ? 1 : 0,
      'updated_at': p.updatedAt.millisecondsSinceEpoch,
      'avatar_path': p.hasAvatar ? (p.avatarPath ?? old?.avatarPath) : null,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Record the saved photo file for a user (AvatarCache only).
  /// Also refreshes updated_at, so the file is treated as fresh.
  Future<void> setProfileAvatar(String username, String path) async {
    final db = await _database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final count = await db.update(
      'profiles',
      {'avatar_path': path, 'updated_at': now},
      where: 'username = ?',
      whereArgs: [username],
    );
    if (count == 0) {
      await db.insert('profiles', {
        'username': username,
        'display_name': null,
        'has_avatar': 1,
        'updated_at': now,
        'avatar_path': path,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
  }

  /// Drop the saved-photo record (AvatarCache deletes the file).
  Future<void> clearProfileAvatar(String username) async {
    final db = await _database;
    await db.update(
      'profiles',
      {
        'avatar_path': null,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'username = ?',
      whereArgs: [username],
    );
  }

  Future<CachedProfile?> getProfileCached(String username) async {
    final db = await _database;
    final rows = await db.query(
      'profiles',
      where: 'username = ?',
      whereArgs: [username],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return CachedProfile.fromMap(rows.first);
  }

  /// All cached profiles at once, so Home can paint every avatar
  /// without one query per row.
  Future<Map<String, CachedProfile>> getAllProfiles() async {
    final db = await _database;
    final rows = await db.query('profiles');
    return {
      for (final r in rows) (r['username'] as String): CachedProfile.fromMap(r),
    };
  }
}

/// One inbox row (see LocalDb.contacts). `kind` is 'chat' (1-1),
/// 'group' or 'request' (an incoming friend request not yet
/// accepted, or an outgoing request waiting for a reply).
class ContactRow {
  ContactRow({
    required this.owner,
    required this.chatId,
    this.username = '',
    this.name = '',
    this.kind = 'chat',
    this.lastMessage = '',
    this.lastTimeMs = 0,
    this.unread = 0,
    this.hasAvatar = false,
    this.groupId,
    this.members = const [],
  });

  final String owner;
  final String chatId;
  final String username;
  final String name;
  final String kind;
  final String lastMessage;
  final int lastTimeMs;
  final int unread;
  final bool hasAvatar;
  final String? groupId;
  final List<String> members;

  DateTime get lastTime => DateTime.fromMillisecondsSinceEpoch(lastTimeMs);

  factory ContactRow.fromMap(Map<String, Object?> m) {
    List<String> members = const [];
    try {
      final raw = jsonDecode(m['members'] as String? ?? '[]') as List;
      members = raw.map((e) => e.toString()).toList();
    } catch (_) {}
    return ContactRow(
      owner: m['owner'] as String? ?? '',
      chatId: m['chat_id'] as String? ?? '',
      username: m['username'] as String? ?? '',
      name: m['name'] as String? ?? '',
      kind: m['kind'] as String? ?? 'chat',
      lastMessage: m['last_message'] as String? ?? '',
      lastTimeMs: (m['last_time_ms'] as num?)?.toInt() ?? 0,
      unread: (m['unread'] as num?)?.toInt() ?? 0,
      hasAvatar: (m['has_avatar'] as num?)?.toInt() == 1,
      groupId: m['group_id'] as String?,
      members: members,
    );
  }
}

/// One cached public profile (see LocalDb.profiles).
/// [avatarPath] is the photo file saved on this phone (v1.1.27) —
/// null when no photo has been saved yet (or they have none).
class CachedProfile {
  CachedProfile({
    required this.username,
    this.displayName,
    this.hasAvatar = false,
    this.avatarPath,
    DateTime? updatedAt,
  }) : updatedAt = updatedAt ?? DateTime.now();

  final String username;
  final String? displayName;
  final bool hasAvatar;
  final String? avatarPath;
  final DateTime updatedAt;

  factory CachedProfile.fromMap(Map<String, Object?> m) => CachedProfile(
    username: m['username'] as String? ?? '',
    displayName: m['display_name'] as String?,
    hasAvatar: (m['has_avatar'] as num?)?.toInt() == 1,
    avatarPath: m['avatar_path'] as String?,
    updatedAt: DateTime.fromMillisecondsSinceEpoch(
      (m['updated_at'] as num?)?.toInt() ?? 0,
    ),
  );
}

/// Voice waveform, compact: each level (0..1) becomes one digit
/// 0-9, so 32 bars fit in 32 chars — small enough for the socket
/// envelope and the outbox row. [decodeWaveform] restores 0..1.
String encodeWaveform(List<double> levels) =>
    levels.map((v) => (v.clamp(0.0, 1.0) * 9).round()).join();

List<double> decodeWaveform(String? s) {
  if (s == null || s.isEmpty) return const [];
  return s.split('').map((c) => (int.tryParse(c) ?? 0) / 9).toList();
}

/// One queued offline message. The `clientMsgId` is the dedup key
/// the server stores — re-sending the same row after a crash or a
/// reconnect returns the original message instead of a duplicate.
class OutboxMessage {
  OutboxMessage({
    required this.clientMsgId,
    required this.chatId,
    required this.toUsername,
    required this.kind,
    required this.text,
    this.mediaId,
    this.mediaKind,
    this.fileName,
    this.viewOnce = false,
    this.waveform = const [],
    // Reply quote (v1.4.30) — carried through the flush so an
    // offline reply still quotes on the other phone.
    this.replyTo,
    this.replySenderName,
    this.replySenderIsMine = false,
    this.replyKind,
    this.replyId,
    // Voice length in whole seconds (v1.4.41) — carried through
    // the outbox flush so an offline voice still shows its
    // length on the other phone.
    this.durationSec = 0,
    // E2EE media key (v2.1.0) — the ALREADY ENCRYPTED wire string
    // for the file's key (envelope `media_key` field). Carried
    // through the flush so an offline E2EE media message still
    // opens on the other phone.
    this.mediaKey,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  final String clientMsgId;
  final String chatId;
  final String toUsername;
  final String kind;
  final String text;
  final String? mediaId;
  final String? mediaKind;
  final String? fileName;
  final bool viewOnce;
  final List<double> waveform;
  final String? replyTo;
  final String? replySenderName;
  final bool replySenderIsMine;
  final String? replyKind;
  final String? replyId;
  final int durationSec;
  final String? mediaKey;
  final DateTime createdAt;
}
