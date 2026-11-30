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
///   A row is deleted only after its frame was actually handed to
///   the socket (or the REST fallback). The server dedups on
///   `client_msg_id`, so a retry after a crash can never duplicate
///   a message on the other side.
class LocalDb {
  LocalDb._();
  static final LocalDb instance = LocalDb._();

  static const _dbName = 'buraq.db';
  // v2 adds outbox.view_once (view-once voice). v3 adds
  // outbox.waveform (voice waveform). onUpgrade below migrates
  // phones that already have an older database.
  static const _dbVersion = 3;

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
          'created_at INTEGER NOT NULL)',
        );
        await db.execute(
          'CREATE INDEX idx_outbox_created ON outbox(created_at)',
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
  final DateTime createdAt;
}
