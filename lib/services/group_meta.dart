// Location: lib/services/group_meta.dart
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Per-group local metadata (v1.4.12) — roles, nicknames, pinned
/// message, mute. Stored in SharedPreferences, per group id.
///
/// HONEST LIMIT: the server (v0.6.4) has NO group-management
/// endpoints — only create / list / send-message. So roles, renames,
/// adds/removes and pins are enforced on THIS phone only, and a
/// member added here does not receive the group's messages until
/// the server gains an add-member endpoint. The UI says so where it
/// matters instead of pretending the server did it. What IS shared
/// across the members' phones without a server change: group-read
/// receipts and typing (peer-to-peer signals, see ChatScreen) and
/// the group call (peer-to-peer mesh, see GroupCallService).
///
/// Admin rule (local): the group's creator is the admin. The server
/// lists the creator FIRST in the members array (create_group
/// inserts the creator at index 0), so `admins` seeds to
/// [members.first] when the meta has no admin recorded yet.
/// v1.4.14: admins can promote/demote other admins (setAdmin) and
/// remove any member — always keeping at least one admin.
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
  List<String> admins = [];

  /// Usernames added locally (not on the server yet).
  List<String> localMembers = [];

  /// Usernames removed locally (hidden from this phone's list).
  List<String> removedMembers = [];

  /// Per-member nickname shown in the group chat instead of the
  /// username, keyed by username.
  Map<String, String> nicknames = {};

  /// LEGACY single pin (v1.4.12): pins moved to [ChatPins]
  /// (v1.6.23) — a per-chat LIST that also covers 1-1 chats.
  /// This field survives only so the migration in
  /// [ChatPins.load] can read the old value once and move it
  /// into the list; nothing else should set it.
  PinnedMessage? pinned;

  /// True = no notifications for this group (Home gates on it).
  bool muted = false;

  /// Local group-name override (admin only). The server has no
  /// rename endpoint, so the new name shows on this phone only.
  String? nameOverride;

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
      meta.localMembers = (m['local_members'] as List? ?? [])
          .map((e) => e.toString())
          .toList();
      meta.removedMembers = (m['removed_members'] as List? ?? [])
          .map((e) => e.toString())
          .toList();
      final nicks = m['nicknames'] as Map? ?? {};
      meta.nicknames = {
        for (final e in nicks.entries) e.key.toString(): e.value.toString(),
      };
      final p = m['pinned'] as Map<String, dynamic>?;
      meta.pinned = p == null ? null : PinnedMessage.fromJson(p);
      meta.muted = m['muted'] as bool? ?? false;
      meta.nameOverride = m['name_override'] as String?;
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
          'local_members': localMembers,
          'removed_members': removedMembers,
          'nicknames': nicknames,
          'pinned': pinned?.toJson(),
          'muted': muted,
          'name_override': nameOverride,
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

  /// v1.4.14 — promote / demote. An admin can promote any member
  /// and demote any admin, EXCEPT the last admin: a group must
  /// always keep at least one admin, so demoting the only admin
  /// returns false and the UI shows a plain message instead.
  /// The caller must already have checked the actor is an admin —
  /// these methods only guard the last-admin rule, they do not
  /// authenticate anyone (local-only data, see the header note).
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

  /// Removing a member who is an admin is allowed as long as at
  /// least one admin remains (same last-admin rule as demote).
  bool canRemove(String username) => canDemote(username) || !isAdmin(username);

  /// Record the admin list (e.g. the creator right after creating
  /// the group) and persist it.
  Future<void> setAdmins(List<String> value) async {
    admins = value;
    await _save();
  }

  /// Visible members on this phone: server members + locally added,
  /// minus locally removed.
  List<String> visibleMembers(List<String> serverMembers) {
    final out = <String>[];
    for (final m in [...serverMembers, ...localMembers]) {
      if (!removedMembers.contains(m) && !out.contains(m)) out.add(m);
    }
    return out;
  }

  Future<void> setMuted(bool value) async {
    muted = value;
    await _save();
  }

  Future<void> setPinned(PinnedMessage? p) async {
    pinned = p;
    await _save();
  }

  Future<void> setNickname(String username, String nickname) async {
    if (nickname.trim().isEmpty) {
      nicknames.remove(username);
    } else {
      nicknames[username] = nickname.trim();
    }
    await _save();
  }

  Future<void> setNameOverride(String? name) async {
    nameOverride = (name == null || name.trim().isEmpty) ? null : name.trim();
    await _save();
  }

  Future<void> addLocalMember(String username) async {
    removedMembers.remove(username);
    if (!localMembers.contains(username)) localMembers.add(username);
    await _save();
  }

  Future<void> removeLocalMember(String username) async {
    localMembers.remove(username);
    if (!removedMembers.contains(username)) removedMembers.add(username);
    nicknames.remove(username);
    await _save();
  }
}
