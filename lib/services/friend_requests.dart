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
    if (stored == username) {
      _owner = username;
      return;
    }
    if (stored != null && stored.isNotEmpty) {
      accepted.clear();
      outgoingPending.clear();
      incoming.clear();
      await prefs.remove(_acceptedKey);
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
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    _owner = prefs.getString(_ownerKey) ?? _owner;
    accepted.addAll(prefs.getStringList(_acceptedKey) ?? <String>[]);
    outgoingPending.addAll(prefs.getStringList(_outgoingKey) ?? <String>[]);
    final raw = prefs.getString(_incomingKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw) as List;
        for (final e in list) {
          final r = IncomingRequest.fromJson(e as Map<String, dynamic>);
          if (r.username.isNotEmpty) incoming[r.username] = r;
        }
      } catch (_) {}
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
    await prefs.setStringList(_outgoingKey, outgoingPending.toList());
    await prefs.setString(
      _incomingKey,
      jsonEncode(incoming.values.map((r) => r.toJson()).toList()),
    );
  }

  bool isAccepted(String username) => accepted.contains(username);
  bool isOutgoingPending(String username) => outgoingPending.contains(username);
  // Map has no .contains() — it is .containsKey().
  bool hasIncoming(String username) => incoming.containsKey(username);

  /// True when normal chat is allowed with this user.
  bool canChat(String username) => isAccepted(username);

  Future<void> markOutgoing(String username) async {
    if (!isAccepted(username)) {
      outgoingPending.add(username);
      await _save();
      _mirror(username, 'request', 'Request sent — waiting for a reply');
    }
  }

  Future<void> markAccepted(String username) async {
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
    if (!outgoingPending.remove(username)) return;
    await _save();
  }

  Future<void> addIncoming(String username, String text, DateTime time) async {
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
    await prefs.remove(_outgoingKey);
    await prefs.remove(_incomingKey);
  }

  List<IncomingRequest> get incomingList {
    final list = incoming.values.toList();
    list.sort((a, b) => b.time.compareTo(a.time));
    return list;
  }
}
