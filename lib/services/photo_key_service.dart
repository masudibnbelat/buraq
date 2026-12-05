// Location: lib/services/photo_key_service.dart
import 'dart:async';

import 'package:flutter/foundation.dart' show ValueNotifier, debugPrint;

import 'auth_service.dart';
import 'chat_service.dart';
import 'e2ee_service.dart';

/// Photo key distribution (v2.3.0) — how a phone gets the key that
/// opens someone else's (encrypted) profile photo or a group's
/// (encrypted) photo.
///
/// The signal channel is PLAINTEXT (the server routes the frames
/// and can read them), so a photo key NEVER rides it raw — it is
/// always wrapped with the ratchet first (E2eeService.wrapPhotoKey
/// -> an `e2ee2.` wire string), and unwrapped on arrival.
///
/// * PROFILE photo: the key is long-lived per owner. A viewer who
///   has no key asks the owner 1-1 ('photo-key-request'); the
///   owner's app auto-replies with the wrapped key. The photo is
///   public to Tabut users (as before), so the reply goes to
///   anyone who asks — the protection is against the SERVER, not
///   against other users.
/// * GROUP photo: a fresh key per photo change. The changer pushes
///   it 1-1 to every current member right after the upload. A
///   member who joins later gets it from the adder, or requests
///   it from members (first 3 non-self members, first reply wins).
///
/// Every key receipt bumps [keysVersion] — the avatar widgets
/// listen to it and rebuild, so a photo appears as soon as its
/// key arrives instead of waiting for the next screen rebuild.
class PhotoKeyService {
  PhotoKeyService._();
  static final PhotoKeyService instance = PhotoKeyService._();

  /// Bumped whenever any photo key is stored — avatar widgets
  /// rebuild on this so a photo shows as soon as its key lands.
  final ValueNotifier<int> keysVersion = ValueNotifier<int>(0);

  bool _listening = false;
  StreamSubscription<Map<String, dynamic>>? _sub;

  /// Last key request per target (`profile:<user>` /
  /// `group:<id>`) — a viewer asks at most once an hour per
  /// target; the key is long-lived, so asking again cannot help
  /// until the owner rotates it (profile) or changes the photo
  /// (group — but then the changer pushes it anyway).
  final Map<String, DateTime> _lastRequested = {};

  /// Last key reply per requester + target — an owner replies at
  /// most once per 10 minutes per requester per target, unless
  /// the key changed since the last reply (a new group photo).
  final Map<String, (DateTime, String)> _lastReplied = {};

  void init() {
    if (_listening) return;
    _listening = true;
    _sub = ChatService.instance.signals.listen(
      _onSignal,
      onError: (_) {},
    );
  }

  void dispose() {
    _sub?.cancel();
    _sub = null;
    _listening = false;
  }

  String get _me => (AuthService.instance.username ?? '').toLowerCase();

  // ---------------------------------------------------------------
  // Requests (viewer side)
  // ---------------------------------------------------------------

  /// Ask the owner of [username]'s profile photo for their key.
  /// Rate-limited to once an hour per user (the key never
  /// changes, so re-asking is pointless — the owner may just be
  /// offline, and the request is re-sent on reconnect instead).
  void requestProfileKey(String username) {
    final peer = username.toLowerCase();
    if (peer.isEmpty || peer == _me) return;
    init();
    final target = 'profile:$peer';
    final last = _lastRequested[target];
    if (last != null &&
        DateTime.now().difference(last) < const Duration(hours: 1)) {
      return;
    }
    _lastRequested[target] = DateTime.now();
    ChatService.instance.sendSignal(
      toUsername: peer,
      payload: {
        'kind': 'photo-key-request',
        'scope': 'profile',
        'id': peer,
      },
    );
  }

  /// Ask members of [groupId] for the current group photo key.
  /// The first 3 non-self members are asked at once — the first
  /// reply wins, duplicates are harmless (same key). Rate-limited
  /// like the profile request.
  void requestGroupPhotoKey(String groupId, List<String> members) {
    if (groupId.isEmpty) return;
    init();
    final target = 'group:$groupId';
    final last = _lastRequested[target];
    if (last != null &&
        DateTime.now().difference(last) < const Duration(hours: 1)) {
      return;
    }
    _lastRequested[target] = DateTime.now();
    var asked = 0;
    for (final m in members) {
      final peer = m.toLowerCase();
      if (peer.isEmpty || peer == _me) continue;
      ChatService.instance.sendSignal(
        toUsername: peer,
        payload: {
          'kind': 'photo-key-request',
          'scope': 'group',
          'id': groupId,
        },
      );
      if (++asked >= 3) break;
    }
  }

  /// Forget a request throttle (a photo changed, so the old key
  /// is useless — the next request must go out at once). Called
  /// by the group photo change flow after a fresh key is pushed;
  /// viewers who missed the push re-request without waiting.
  void clearRequestThrottle(String scope, String id) {
    _lastRequested.remove('$scope:$id');
  }

  /// Make sure the group photo key for [groupId] is held — if
  /// not, ask members for it (rate-limited). Fire-and-forget:
  /// the screens that render a group call this when the group
  /// loads; when the key arrives, [keysVersion] bumps and the
  /// avatar widgets rebuild with the photo.
  Future<void> ensureGroupPhotoKey(
    String groupId,
    List<String> members,
  ) async {
    if (groupId.isEmpty) return;
    init();
    final existing = await E2eeService.instance.groupPhotoKeyFor(groupId);
    if (existing != null) return;
    requestGroupPhotoKey(groupId, members);
  }

  // ---------------------------------------------------------------
  // Pushes (owner / changer side)
  // ---------------------------------------------------------------

  /// Push a fresh group photo key 1-1 to every current member
  /// (except me). Called right after a successful encrypted
  /// group photo upload — members then have the key before they
  /// even see the new photo. Each member gets their own wrapped
  /// copy (the ratchet is per-peer).
  Future<void> pushGroupPhotoKey(
    String groupId,
    List<String> members,
    String keyB64,
  ) async {
    if (groupId.isEmpty || keyB64.isEmpty) return;
    init();
    for (final m in members) {
      final peer = m.toLowerCase();
      if (peer.isEmpty || peer == _me) continue;
      final wire = await E2eeService.instance.wrapPhotoKey(peer, keyB64);
      if (wire == null) continue;
      ChatService.instance.sendSignal(
        toUsername: peer,
        payload: {
          'kind': 'photo-key',
          'scope': 'group',
          'id': groupId,
          'key': wire,
        },
      );
    }
  }

  /// Push the current group photo key 1-1 to one new member
  /// (called when someone is added to the group and I have the
  /// key — the new member would otherwise see a locked photo
  /// until they request it).
  Future<void> pushGroupPhotoKeyTo(
    String groupId,
    String member,
    String keyB64,
  ) async {
    final peer = member.toLowerCase();
    if (groupId.isEmpty || peer.isEmpty || peer == _me || keyB64.isEmpty) {
      return;
    }
    init();
    final wire = await E2eeService.instance.wrapPhotoKey(peer, keyB64);
    if (wire == null) return;
    ChatService.instance.sendSignal(
      toUsername: peer,
      payload: {
        'kind': 'photo-key',
        'scope': 'group',
        'id': groupId,
        'key': wire,
      },
    );
  }

  // ---------------------------------------------------------------
  // Incoming signals
  // ---------------------------------------------------------------

  Future<void> _onSignal(Map<String, dynamic> event) async {
    final payload = event['payload'];
    if (payload is! Map<String, dynamic>) return;
    final kind = payload['kind'] as String? ?? '';
    if (kind != 'photo-key-request' && kind != 'photo-key') return;
    final from = (event['from'] as String? ?? '').toLowerCase();
    if (from.isEmpty || from == _me) return;
    final scope = payload['scope'] as String? ?? '';
    final id = payload['id'] as String? ?? '';
    if ((scope != 'profile' && scope != 'group') || id.isEmpty) return;
    if (kind == 'photo-key-request') {
      await _replyToRequest(from, scope, id);
    } else {
      await _storeKey(from, scope, id, payload['key'] as String? ?? '');
    }
  }

  Future<void> _replyToRequest(String from, String scope, String id) async {
    // What key would I send? My own profile key, or the group's
    // current photo key. Nothing to send -> stay silent (the
    // requester keeps the placeholder until a member replies).
    String? key;
    if (scope == 'profile') {
      if (id != _me) return; // Only the owner answers for a profile.
      key = await E2eeService.instance.ownProfileKey();
    } else {
      key = await E2eeService.instance.groupPhotoKeyFor(id);
      if (key == null) return;
    }
    // Rate-limit: one reply per requester per target per 10 min,
    // unless the key changed since the last reply (a new group
    // photo must reach the requester at once).
    final throttleKey = '$scope:$id:$from';
    final last = _lastReplied[throttleKey];
    if (last != null &&
        last.$2 == key &&
        DateTime.now().difference(last.$1) < const Duration(minutes: 10)) {
      return;
    }
    final wire = await E2eeService.instance.wrapPhotoKey(from, key);
    if (wire == null) return;
    _lastReplied[throttleKey] = (DateTime.now(), key);
    ChatService.instance.sendSignal(
      toUsername: from,
      payload: {
        'kind': 'photo-key',
        'scope': scope,
        'id': id,
        'key': wire,
      },
    );
  }

  Future<void> _storeKey(
    String from,
    String scope,
    String id,
    String wire,
  ) async {
    if (wire.isEmpty) return;
    try {
      final key = await E2eeService.instance.unwrapPhotoKey(from, wire);
      if (scope == 'profile') {
        // The key belongs to the user named in `id` — which is the
        // sender for a profile reply (the owner answers for
        // themself). Never store a key under someone else's name.
        if (id != from) return;
        await E2eeService.instance.storeProfileKey(id, key);
      } else {
        await E2eeService.instance.storeGroupPhotoKey(id, key);
      }
      keysVersion.value++;
      debugPrint('Tabut photo key: stored $scope key for $id');
    } catch (e) {
      debugPrint('Tabut photo key: unwrap failed from $from: $e');
    }
  }
}
