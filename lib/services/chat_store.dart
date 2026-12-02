import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'local_db.dart';

/// Local message history — now backed by SQLite ([LocalDb]).
///
/// API is unchanged for existing callers: [load] / [save] / [clear]
/// keep the same signatures. The first load for a chat migrates any
/// old SharedPreferences JSON (`chat_msgs_v2_<chatId>`) into SQLite
/// once, then deletes the prefs key so the migration never runs
/// twice. History is local to this phone only — the server never
/// stores message text (relay only).
class ChatStore {
  ChatStore._();
  static final ChatStore instance = ChatStore._();

  String _key(String chatId) => 'chat_msgs_v2_$chatId';
  static const _migratedFlag = 'chat_msgs_migrated_to_sqlite_v1';

  /// Latest page of history (newest [LocalDb.pageSize] messages,
  /// oldest first). Use [loadPage] for older pages.
  Future<List<ChatMessage>> load(String chatId) async {
    await _migrateIfNeeded(chatId);
    return LocalDb.instance.loadMessages(chatId);
  }

  /// Older page: messages sent before [before] (exclusive).
  Future<List<ChatMessage>> loadPage(String chatId, DateTime before) async {
    await _migrateIfNeeded(chatId);
    return LocalDb.instance.loadMessages(
      chatId,
      beforeMs: before.millisecondsSinceEpoch,
    );
  }

  Future<int> count(String chatId) async {
    await _migrateIfNeeded(chatId);
    return LocalDb.instance.countMessages(chatId);
  }

  Future<void> save(String chatId, List<ChatMessage> messages) async {
    await LocalDb.instance.saveMessages(chatId, messages);
  }

  Future<void> upsert(String chatId, ChatMessage message) async {
    await LocalDb.instance.upsertMessage(chatId, message);
  }

  Future<void> updateStatus(String id, MessageStatus status) async {
    await LocalDb.instance.updateStatus(id, status);
  }

  Future<void> deleteMessage(String id) async {
    await LocalDb.instance.deleteMessage(id);
  }

  Future<void> deleteMessages(List<String> ids) async {
    await LocalDb.instance.deleteMessages(ids);
  }

  /// Delete disappearing messages that have expired and return the
  /// messages that remain (v1.4.29 — the single shared prune used
  /// by ChatScreen AND Home, so both screens agree on what still
  /// exists). System rows (call history, "accepted your request")
  /// never expire. The old ChatScreen prune only removed rows from
  /// its in-memory list and then called save(), which only
  /// INSERTs/REPLACEs — the expired rows stayed in SQLite and the
  /// contacts-table preview kept showing their text on Home, while
  /// the chat itself showed nothing: exactly the "notification
  /// gece?" mismatch (message 9h old, disappearing timer 1h).
  Future<List<ChatMessage>> pruneExpired(String chatId, int secs) async {
    final all = await load(chatId);
    if (secs <= 0) return all;
    final cutoff = DateTime.now().subtract(Duration(seconds: secs));
    final expired = all
        .where((m) => m.kind != MessageKind.system && m.time.isBefore(cutoff))
        .toList();
    if (expired.isNotEmpty) {
      await LocalDb.instance.deleteMessages(expired.map((m) => m.id).toList());
    }
    return all.where((m) => !expired.contains(m)).toList();
  }

  Future<void> clear(String chatId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key(chatId));
    await LocalDb.instance.clearChat(chatId);
  }

  /// One-time migration from the old SharedPreferences JSON store.
  /// Runs only when the flag is absent; a chat with no prefs key
  /// migrates trivially (nothing to move). The prefs key is removed
  /// after a successful move so a later load never re-imports stale
  /// JSON over the SQLite history.
  Future<void> _migrateIfNeeded(String chatId) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('$_migratedFlag::$chatId') ?? false) return;
    final raw = prefs.getString(_key(chatId));
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw) as List;
        final messages = list
            .map((e) => ChatMessage.fromJson(e as Map<String, dynamic>))
            .toList();
        if (messages.isNotEmpty) {
          await LocalDb.instance.saveMessages(chatId, messages);
        }
      } catch (_) {
        // Corrupt old JSON: leave SQLite empty rather than losing
        // the app — the old key is still dropped below so we do not
        // retry (and re-fail) on every load.
      }
      await prefs.remove(_key(chatId));
    }
    await prefs.setBool('$_migratedFlag::$chatId', true);
  }
}
