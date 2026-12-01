import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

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

  static const _acceptedKey = 'fr_accepted_v1';
  static const _outgoingKey = 'fr_outgoing_v1';
  static const _incomingKey = 'fr_incoming_v1';

  final Set<String> accepted = <String>{};
  final Set<String> outgoingPending = <String>{};
  final Map<String, IncomingRequest> incoming = <String, IncomingRequest>{};

  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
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
    }
  }

  Future<void> markAccepted(String username) async {
    outgoingPending.remove(username);
    incoming.remove(username);
    accepted.add(username);
    await _save();
  }

  /// Accept an incoming request: unlocks the chat.
  Future<void> accept(String username) async => markAccepted(username);

  /// Decline: request disappears, no chat, no message sent.
  Future<void> decline(String username) async {
    incoming.remove(username);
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
  }

  /// Delete a chat: forget the contact entirely (accepted /
  /// outgoing / incoming). A later message from them arrives as a
  /// fresh friend request, not a chat.
  Future<void> removeContact(String username) async {
    accepted.remove(username);
    outgoingPending.remove(username);
    incoming.remove(username);
    await _save();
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
