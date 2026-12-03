// Location: lib/services/chat_pins.dart
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'group_meta.dart';

/// Pinned messages, per chat (v1.6.23) — a LIST, 1-1 chats and
/// groups alike.
///
/// The old system (v1.4.12) kept ONE pinned message in
/// [GroupMeta] for groups only. This store replaces it:
/// * keyed by chat id (`live-<username>` for 1-1, `group-<id>`
///   for groups) in SharedPreferences — the same per-chat
///   storage shape GroupMeta already uses, so pins survive app
///   restarts and app updates like every other local setting;
/// * newest first, with a pinned-at time per entry;
/// * the first load for a group migrates the legacy single pin
///   into the list (and clears it) so no existing pin is lost.
///
/// Pins are local to this phone only — the server has no pin
/// endpoint, same as the old single pin. A pin stores only the
/// message id + a preview (text/by/time); the message itself
/// stays in SQLite, so a pin to a message that was later
/// deleted shows as unavailable instead of crashing.
class ChatPins {
  ChatPins._(this.chatId);

  final String chatId;

  /// Newest first.
  List<PinnedMessage> pins = [];

  static String _key(String chatId) => 'chat_pins_v1_$chatId';

  /// Load this chat's pins, migrating the legacy single group
  /// pin (if any) into the list on first load.
  static Future<ChatPins> load(String chatId, {String? groupId}) async {
    final store = ChatPins._(chatId);
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key(chatId));
      if (raw != null && raw.isNotEmpty) {
        final list = jsonDecode(raw) as List?;
        store.pins = (list ?? [])
            .whereType<Map>()
            .map((m) {
              try {
                return PinnedMessage.fromJson(Map<String, dynamic>.from(m));
              } catch (_) {
                return null;
              }
            })
            .whereType<PinnedMessage>()
            .where((p) => p.messageId.isNotEmpty)
            .toList();
      }
    } catch (_) {}
    // v1.4.12 -> v1.6.23 migration: the old single group pin
    // moves into the list (newest) and the legacy slot clears,
    // so the migration never runs twice.
    if (groupId != null) {
      try {
        final meta = await GroupMeta.load(groupId);
        final legacy = meta.pinned;
        if (legacy != null &&
            legacy.messageId.isNotEmpty &&
            !store.isPinned(legacy.messageId)) {
          store.pins.insert(0, legacy);
          await store._save();
        }
        if (legacy != null) {
          await meta.setPinned(null);
        }
      } catch (_) {}
    }
    // Newest first, in case an old write was unordered.
    store.pins.sort((a, b) => b.pinnedAt.compareTo(a.pinnedAt));
    return store;
  }

  bool get isEmpty => pins.isEmpty;

  bool isPinned(String messageId) => pins.any((p) => p.messageId == messageId);

  /// The most recent pin — what the top-of-chat banner shows.
  PinnedMessage? get latest => pins.isEmpty ? null : pins.first;

  Future<void> pin(PinnedMessage p) async {
    pins.removeWhere((x) => x.messageId == p.messageId);
    pins.insert(0, p);
    await _save();
  }

  Future<void> unpin(String messageId) async {
    pins.removeWhere((p) => p.messageId == messageId);
    await _save();
  }

  /// Drop pins whose messages no longer exist (deleted for
  /// everyone, disappearing-message expiry). Returns true when
  /// anything was pruned.
  Future<bool> removeMissing(Set<String> existingIds) async {
    final before = pins.length;
    pins.removeWhere((p) => !existingIds.contains(p.messageId));
    if (pins.length != before) {
      await _save();
      return true;
    }
    return false;
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _key(chatId),
        jsonEncode(pins.map((p) => p.toJson()).toList()),
      );
    } catch (_) {}
  }
}
