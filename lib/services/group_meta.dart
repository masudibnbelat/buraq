// Location: lib/services/group_meta.dart
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Per-group local metadata (v1.4.12) — roles, nicknames, pinned
/// message, mute. Stored in SharedPreferences, per group id.
///
/// SERVER IS THE SOURCE OF TRUTH (v1.8.9 / server 1.0.4): renames,
/// adds/removes, nicknames and the group photo now live on the
/// server — every member can change them, and every member's phone
/// sees the same values (the app syncs nicknames from /groups/mine
/// into [nicknames] below). The old local-only fields (name
/// override, locally added/removed members) are gone: a rename
/// that only this phone knew about never showed in the chat list,
/// the inbox header or the other phone, and a locally added member
/// never received the group's messages. What stays local: the
/// admin label (informational only — it gates nothing any more),
/// the mute flag, and the legacy single pin (see [pinned]).
///
/// Admin rule (local label): the group's creator is the admin.
/// The server lists the creator FIRST in the members array
/// (create_group inserts the creator at index 0), so `admins`
/// seeds to [members.first] when the meta has no admin recorded
/// yet. v1.4.14: admins can promote/demote other admins
/// (setAdmin) — always keeping at least one admin. Removing a
/// member has no admin guard any more (any member may remove any
/// member; the server enforces membership only).
/// One pinned message (v1.4.12, multi-pin v1.6.23): the [time] is
/// the message's own time; [pinnedAt] is when the user pinned it
/// (newest first in the list). Old JSON has no pinned_at_ms — it
/// falls back to [time].
class PinnedMessage {
  PinnedMessage({
    required this.messageId,
    required this.text,
    required this.by,
    required this.time,
    DateTime? pinnedAt,
  }) : pinnedAt = pinnedAt ?? time;
  final String messageId;
  final String text;
  final String by;
  final DateTime time;
  final DateTime pinnedAt;

  Map<String, dynamic> toJson() => {
    'message_id': messageId,
    'text': text,
    'by': by,
    'time_ms': time.millisecondsSinceEpoch,
    'pinned_at_ms': pinnedAt.millisecondsSinceEpoch,
  };

  factory PinnedMessage.fromJson(Map<String, dynamic> m) {
    final time = DateTime.fromMillisecondsSinceEpoch(
      (m['time_ms'] as num?)?.toInt() ?? 0,
    );
    return PinnedMessage(
      messageId: m['message_id'] as String? ?? '',
      text: m['text'] as String? ?? '',
      by: m['by'] as String? ?? '',
      time: time,
      pinnedAt: DateTime.fromMillisecondsSinceEpoch(
        (m['pinned_at_ms'] as num?)?.toInt() ?? time.millisecondsSinceEpoch,
      ),
    );
  }
}

class GroupMeta {
  GroupMeta._(this.groupId);

  final String groupId;

  /// Admin usernames. Empty until seeded (see [ensureAdmins]).
  /// A label only since v1.8.9 — it gates nothing any more.
  List<String> admins = [];

  /// Per-member nickname shown in the group chat instead of the
  /// username, keyed by username. Synced from the server
  /// (/groups/mine, [syncNicknames]) — every member sees the same
  /// nicknames; the local copy is only the offline cache.
  Map<String, String> nicknames = {};

  /// LEGACY single pin (v1.4.12): pins moved to [ChatPins]
  /// (v1.6.23) — a per-chat LIST that also covers 1-1 chats.
  /// This field survives only so the migration in
  /// [ChatPins.load] can read the old value once and move it
  /// into the list; nothing else should set it.
  PinnedMessage? pinned;

  /// True = no notifications for this group (Home gates on it).
  bool muted = false;

  static String _key(String groupId) => 'group_meta_v1_$groupId';

  static Future<GroupMeta> load(String groupId) async {
    final meta = GroupMeta._(groupId);
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key(groupId));
      if (raw == null || raw.isEmpty) return meta;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      meta.admins = (m['admins'] as List? ?? [])
          .map((e) => e.toString())
          .toList();
      final nicks = m['nicknames'] as Map? ?? {};
      meta.nicknames = {
        for (final e in nicks.entries) e.key.toString(): e.value.toString(),
      };
      final p = m['pinned'] as Map<String, dynamic>?;
      meta.pinned = p == null ? null : PinnedMessage.fromJson(p);
      meta.muted = m['muted'] as bool? ?? false;
    } catch (_) {}
    return meta;
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _key(groupId),
        jsonEncode({
          'admins': admins,
          'nicknames': nicknames,
          'pinned': pinned?.toJson(),
          'muted': muted,
        }),
      );
    } catch (_) {}
  }

  /// Seed the admin from the server member list (creator first).
  /// Call once the members are known; a no-op when admins exist.
  Future<void> ensureAdmins(List<String> serverMembers) async {
    if (admins.isNotEmpty || serverMembers.isEmpty) return;
    admins = [serverMembers.first];
    await _save();
  }

  bool isAdmin(String username) => admins.contains(username);

  /// v1.4.14 — promote / demote. Anyone may promote any member
  /// and demote any admin, EXCEPT the last admin: a group keeps
  /// at least one admin label, so demoting the only admin returns
  /// false and the UI shows a plain message instead. The admin
  /// label gates nothing since v1.8.9.
  bool canDemote(String username) =>
      !(admins.length <= 1 && admins.contains(username));

  Future<bool> setAdmin(String username, bool makeAdmin) async {
    if (makeAdmin) {
      if (!admins.contains(username)) admins.add(username);
    } else {
      if (!canDemote(username)) return false;
      admins.remove(username);
    }
    await _save();
    return true;
  }

  /// Record the admin list (e.g. the creator right after creating
  /// the group) and persist it.
  Future<void> setAdmins(List<String> value) async {
    admins = value;
    await _save();
  }

  Future<void> setMuted(bool value) async {
    muted = value;
    await _save();
  }

  Future<void> setPinned(PinnedMessage? p) async {
    pinned = p;
    await _save();
  }

  /// One member's nickname, kept in sync with the server (the
  /// caller just wrote it there). Empty clears it.
  Future<void> setNickname(String username, String nickname) async {
    if (nickname.trim().isEmpty) {
      nicknames.remove(username);
    } else {
      nicknames[username] = nickname.trim();
    }
    await _save();
  }

  /// Replace the whole nickname map with the server's
  /// (/groups/mine or /groups/:id). Writes only when something
  /// actually changed, so a background refresh does not rewrite
  /// prefs on every pass.
  Future<void> syncNicknames(Map<String, String> server) async {
    var same = nicknames.length == server.length;
    if (same) {
      for (final e in server.entries) {
        if (nicknames[e.key] != e.value) {
          same = false;
          break;
        }
      }
    }
    if (same) return;
    nicknames = Map<String, String>.from(server);
    await _save();
  }
}
