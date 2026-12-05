import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'local_db.dart';
import 'chat_store.dart';

/// Friend-request state, stored locally only (shared_preferences).
/// No server endpoint exists for requests — the existing WebSocket
/// relay carries them (see ChatService: kind 'request' / 'accept').
///
/// Rules:
/// * Messaging someone for the first time sends a REQUEST, not a chat.
/// * The other side sees it under "Requests" and must Accept (or
///   reply, which also accepts) before normal chat unlocks.
/// * Decline deletes the request silently — no chat is created.
/// * "Note to self" never needs a request.
class IncomingRequest {
  IncomingRequest({
    required this.username,
    required this.text,
    required this.time,
  });
  final String username;
  final String text;
  final DateTime time;

  Map<String, dynamic> toJson() => {
    'username': username,
    'text': text,
    'time': time.toIso8601String(),
  };

  factory IncomingRequest.fromJson(Map<String, dynamic> j) => IncomingRequest(
    username: j['username'] as String? ?? '',
    text: j['text'] as String? ?? '',
    time: DateTime.tryParse(j['time'] as String? ?? '') ?? DateTime.now(),
  );
}

class FriendRequestStore {
  FriendRequestStore._();
  static final FriendRequestStore instance = FriendRequestStore._();

  /// Inbox preview for a request the peer declined (v1.8.5): the
  /// chat STAYS in the sender's list with this preview, accepted
  /// or not — the decline only clears the waiting flag, it never
  /// removes the chat.
  static const declinedPreview = 'Request declined';

  static const _acceptedKey = 'fr_accepted_v1';
  static const _outgoingKey = 'fr_outgoing_v1';
  static const _incomingKey = 'fr_incoming_v1';
  static const _ownerKey = 'fr_owner_v1';

  /// Second copy of the accepted list, written on every save
  /// (v2.0.5): if the primary key is ever lost (owner-switch bug,
  /// a bad clear, a prefs glitch on update), load() falls back to
  /// this copy, and then to the SQLite contacts mirror below.
  static const _acceptedBackupKey = 'fr_accepted_backup_v1';

  /// Usernames are case-insensitive on the server (login lowercases
  /// them), so every comparison / stored name here is lowercased.
  /// A re-login typed as "Asif" must never look like a different
  /// account from "asif" — that case difference is what used to
  /// wipe the whole friend list via ensureOwner (v2.0.5).
  static String _norm(String u) => u.trim().toLowerCase();

  final Set<String> accepted = <String>{};
  final Set<String> outgoingPending = <String>{};
  final Map<String, IncomingRequest> incoming = <String, IncomingRequest>{};

  /// My username — the owner of these contacts in the SQLite
  /// contacts table. AuthService sets it on login; load() falls
  /// back to the stored owner when it was not set yet.
  String _owner = '';
  String get owner => _owner;

  /// A different account logging in on this phone must never see
  /// the previous account's inbox: when the owner changes, the
  /// old lists are cleared (the SQLite rows stay under the old
  /// owner and come back if that account logs in again). The
  /// same account logging in again keeps everything.
  Future<void> ensureOwner(String username) async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_ownerKey);
    // Same account, only the capitalisation differs (v2.0.5):
    // keep everything. A different account is a genuinely
    // different lowercased name — only then wipe.
    if (stored != null &&
        stored.isNotEmpty &&
        _norm(stored) == _norm(username)) {
      _owner = stored;
      return;
    }
    if (stored != null && stored.isNotEmpty) {
      accepted.clear();
      outgoingPending.clear();
      incoming.clear();
      await prefs.remove(_acceptedKey);
      await prefs.remove(_acceptedBackupKey);
      await prefs.remove(_outgoingKey);
      await prefs.remove(_incomingKey);
    }
    _owner = username;
    await prefs.setString(_ownerKey, username);
  }

  void setOwner(String username) {
    _owner = username;
  }

  /// Mirror one contact into the SQLite contacts table (the real
  /// inbox store — see LocalDb). Fire-and-forget: a mirror failure
  /// must never break the in-memory request flow.
  void _mirror(String username, String kind, String lastMessage) {
    if (_owner.isEmpty || username.isEmpty) return;
    final owner = _owner;
    LocalDb.instance
        .upsertContact(
          ContactRow(
            owner: owner,
            chatId: 'live-$username',
            username: username,
            name: username,
            kind: kind,
            lastMessage: lastMessage,
            lastTimeMs: DateTime.now().millisecondsSinceEpoch,
          ),
        )
        .catchError((_) {});
  }

  void _unmirror(String username) {
    if (_owner.isEmpty || username.isEmpty) return;
    LocalDb.instance.deleteContact(_owner, 'live-$username').catchError((_) {});
  }

  bool _loaded = false;

  /// In-flight load (v1.6.0, Bug 7): _loaded was set true BEFORE
  /// the first await, so a second concurrent load() returned at
  /// once with empty sets and callers read empty state. Concurrent
  /// callers now await the same future.
  Future<void>? _loadFuture;

  Future<void> load() {
    if (_loaded) return Future.value();
    return _loadFuture ??= _loadInner();
  }

  Future<void> _loadInner() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _owner = prefs.getString(_ownerKey) ?? _owner;
      // Primary list, else the backup copy (v2.0.5) — a lost
      // primary key must not look like "no friends".
      var savedAccepted = prefs.getStringList(_acceptedKey) ?? <String>[];
      if (savedAccepted.isEmpty) {
        savedAccepted = prefs.getStringList(_acceptedBackupKey) ?? <String>[];
      }
      accepted.addAll(savedAccepted.map(_norm).where((u) => u.isNotEmpty));
      outgoingPending.addAll(
        (prefs.getStringList(_outgoingKey) ?? <String>[])
            .map(_norm)
            .where((u) => u.isNotEmpty),
      );
      final raw = prefs.getString(_incomingKey);
      if (raw != null && raw.isNotEmpty) {
        try {
          final list = jsonDecode(raw) as List;
          for (final e in list) {
            final r = IncomingRequest.fromJson(e as Map<String, dynamic>);
            if (r.username.isNotEmpty) {
              incoming[_norm(r.username)] = IncomingRequest(
                username: _norm(r.username),
                text: r.text,
                time: r.time,
              );
            }
          }
        } catch (_) {}
      }
      // Rebuild from SQLite (v2.0.5): every accepted friend is
      // mirrored there as a kind='chat' contact by markAccepted
      // (and a removed / declined contact is un-mirrored, so a
      // 'chat' row still means "friend"). If prefs lost the list
      // on an update, the inbox mirror restores it — friends stay
      // friends until the user unfriends them, across any number
      // of app updates. Merging (not replacing) is safe: the
      // prefs list and the mirror can only disagree when one of
      // them was lost.
      if (_owner.isNotEmpty) {
        try {
          final contacts = await LocalDb.instance.getContacts(_owner);
          var restored = 0;
          for (final c in contacts) {
            if (c.kind == 'chat' &&
                c.chatId.startsWith('live-') &&
                c.username.isNotEmpty) {
              final u = _norm(c.username);
              if (accepted.add(u)) restored++;
            }
          }
          if (restored > 0) await _save();
        } catch (_) {}
      }
      // Only now is the store actually loaded (v2.0.5): the old
      // code set _loaded=true BEFORE the first await, so a
      // concurrent load() could return with empty sets. A failed
      // load leaves _loaded false, so the next load() retries
      // instead of serving the empty sets forever.
      _loaded = true;
    } finally {
      _loadFuture = null;
    }
    // One-time migration (v1.1.26): the old prefs lists are the
    // only record of contacts on phones that never had the
    // SQLite contacts table — copy them there so the inbox can
    // be rebuilt from SQLite afterwards.
    if (_owner.isNotEmpty) {
      try {
        final existing = await LocalDb.instance.getContacts(_owner);
        if (existing.isEmpty) {
          for (final u in accepted) {
            _mirror(u, 'chat', 'Tap to open chat');
          }
          for (final u in outgoingPending) {
            if (!accepted.contains(u)) {
              _mirror(u, 'request', 'Request sent — waiting for a reply');
            }
          }
          for (final r in incoming.values) {
            _mirror(r.username, 'request', r.text);
          }
        }
      } catch (_) {}
    }
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_acceptedKey, accepted.toList());
    await prefs.setStringList(_acceptedBackupKey, accepted.toList());
    await prefs.setStringList(_outgoingKey, outgoingPending.toList());
    await prefs.setString(
      _incomingKey,
      jsonEncode(incoming.values.map((r) => r.toJson()).toList()),
    );
  }

  bool isAccepted(String username) => accepted.contains(_norm(username));
  bool isOutgoingPending(String username) =>
      outgoingPending.contains(_norm(username));
  // Map has no .contains() — it is .containsKey().
  bool hasIncoming(String username) => incoming.containsKey(_norm(username));

  /// True when normal chat is allowed with this user.
  bool canChat(String username) => isAccepted(_norm(username));

  Future<void> markOutgoing(String username) async {
    username = _norm(username);
    if (username.isEmpty) return;
    if (!isAccepted(username)) {
      outgoingPending.add(username);
      await _save();
      _mirror(username, 'request', 'Request sent — waiting for a reply');
    }
  }

  Future<void> markAccepted(String username) async {
    username = _norm(username);
    if (username.isEmpty) return;
    outgoingPending.remove(username);
    incoming.remove(username);
    accepted.add(username);
    await _save();
    _mirror(username, 'chat', 'Tap to open chat');
  }

  /// Accept an incoming request: unlocks the chat.
  Future<void> accept(String username) async => markAccepted(username);

  /// Decline: request disappears, no chat, no message sent.
  /// v1.6.0 (Bug 5): the pre-decline message history is also
  /// cleared — otherwise opening the decliner's profile still
  /// showed the full pre-decline history.
  Future<void> decline(String username) async {
    username = _norm(username);
    incoming.remove(username);
    await _save();
    _unmirror(username);
    try {
      await ChatStore.instance.clear('live-$username');
    } catch (_) {}
  }

  /// Clear only the outgoing-pending flag (v1.6.0, Bug 1): the
  /// peer declined my request, so I am no longer waiting — but
  /// the contact itself is NOT forgotten (accepted untouched).
  Future<void> clearOutgoing(String username) async {
    if (!outgoingPending.remove(_norm(username))) return;
    await _save();
  }

  Future<void> addIncoming(String username, String text, DateTime time) async {
    username = _norm(username);
    if (isAccepted(username) || username.isEmpty) return;
    incoming[username] = IncomingRequest(
      username: username,
      text: text,
      time: time,
    );
    await _save();
    _mirror(username, 'request', text.isEmpty ? 'Wants to chat' : text);
  }

  /// Delete a chat: forget the contact entirely (accepted /
  /// outgoing / incoming). A later message from them arrives as a
  /// fresh friend request, not a chat.
  Future<void> removeContact(String username) async {
    username = _norm(username);
    accepted.remove(username);
    outgoingPending.remove(username);
    incoming.remove(username);
    await _save();
    _unmirror(username);
  }

  /// Wipe all request state (used on logout so the next account
  /// starts clean — requests belong to one account only).
  Future<void> clear() async {
    accepted.clear();
    outgoingPending.clear();
    incoming.clear();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_acceptedKey);
    await prefs.remove(_acceptedBackupKey);
    await prefs.remove(_outgoingKey);
    await prefs.remove(_incomingKey);
  }

  List<IncomingRequest> get incomingList {
    final list = incoming.values.toList();
    list.sort((a, b) => b.time.compareTo(a.time));
    return list;
  }
}
