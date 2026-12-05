import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../config/api_config.dart';

enum ApiErrorKind {
  network,
  wakingUp,
  rateLimited,
  unauthorized,
  notFound,
  serverError,
}

/// One error type for every API failure, so screens can show a plain
/// message instead of a stack trace.
class ApiException implements Exception {
  ApiException(this.message, {this.kind = ApiErrorKind.serverError});
  final String message;
  final ApiErrorKind kind;

  /// True when the server says the account behind this token /
  /// username no longer exists (v1.1.20): the DB was wiped (Render
  /// redeploy) but the token still verifies, so authed calls answer
  /// 401 "unknown user — log in again" and the public profile
  /// answers 404 "no such username". The app must never pretend
  /// such a call worked — it must say the account is gone and send
  /// the user to register instead.
  bool get isAccountGone {
    if (kind == ApiErrorKind.unauthorized) {
      return message.contains('unknown user');
    }
    if (kind == ApiErrorKind.notFound) {
      return message.contains('no such username');
    }
    return false;
  }

  /// True when the server rejected an avatar for its FORMAT
  /// (v1.6.5): server 0.6.14 400s "avatar must be image/jpeg or
  /// image/png" for a WebP upload, while 0.6.15 accepts WebP.
  /// The exact old-server string is matched (not just "avatar")
  /// so a different 400 — e.g. "avatar too large" — never
  /// triggers the JPEG retry. The caller uses this to fall back
  /// to JPEG automatically.
  bool get isAvatarFormatRejected {
    return kind == ApiErrorKind.serverError &&
        message.contains('avatar must be image/jpeg or image/png');
  }

  /// True when the server rejected an ENCRYPTED photo upload for
  /// its format (v2.3.0): a pre-1.1.6 server 400s the opaque
  /// `application/octet-stream` bytes ("avatar/photo must be
  /// image/jpeg, image/png or image/webp"). The caller uses this
  /// to fall back to a PLAINTEXT upload, so the photo still goes
  /// up (just not encrypted) instead of failing outright.
  bool get isEncryptedPhotoRejected {
    return kind == ApiErrorKind.serverError &&
        (message.contains('avatar must be image/jpeg, image/png') ||
            message.contains('photo must be image/jpeg, image/png'));
  }

  @override
  String toString() => message;
}

class RegisterResult {
  RegisterResult({
    required this.userId,
    required this.username,
    required this.token,
    required this.expiresAt,
  });
  final String userId;
  final String username;
  final String token;
  final int expiresAt;
}

/// One X3DH prekey bundle fetched from the server (v2.4.0). The
/// one-time prekey was already CONSUMED by the fetch — the server
/// will never hand it to anyone else. [oneTimePrekey] is null
/// when the peer ran out (X3DH then uses DH1..DH3 only).
class PrekeyBundle {
  final int signedPrekeyId;
  final String signedPrekey;
  final int? oneTimePrekeyId;
  final String? oneTimePrekey;
  final int onetimeRemaining;
  const PrekeyBundle({
    required this.signedPrekeyId,
    required this.signedPrekey,
    this.oneTimePrekeyId,
    this.oneTimePrekey,
    required this.onetimeRemaining,
  });

  factory PrekeyBundle.fromJson(Map<String, dynamic> j) {
    final spk = j['signed_prekey'] as Map<String, dynamic>?;
    final opk = j['one_time_prekey'] as Map<String, dynamic>?;
    final spkKey = spk?['public_key'] as String?;
    if (spkKey == null || spkKey.isEmpty) {
      throw const FormatException('prekey bundle: no signed prekey');
    }
    final opkKey = opk?['public_key'] as String?;
    return PrekeyBundle(
      signedPrekeyId: (spk?['id'] as num?)?.toInt() ?? 0,
      signedPrekey: spkKey,
      oneTimePrekeyId: (opk?['id'] as num?)?.toInt(),
      oneTimePrekey: (opkKey == null || opkKey.isEmpty) ? null : opkKey,
      onetimeRemaining: (j['onetime_remaining'] as num?)?.toInt() ?? 0,
    );
  }
}

class LoginResult {
  LoginResult({
    required this.userId,
    required this.username,
    required this.token,
    required this.expiresAt,
    required this.recoveryPending,
  });
  final String userId;
  final String username;
  final String token;
  final int expiresAt;
  final bool recoveryPending;
}

/// Thin HTTP client for the Axum Phase 1 server. No crypto here —
/// envelopes are handled by ChatService; this file is plain REST.
class ApiClient {
  ApiClient({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  Map<String, String> get _jsonHeaders => {'Content-Type': 'application/json'};

  Map<String, String> _authHeaders(String token) => {
    'Content-Type': 'application/json',
    'Authorization': 'Bearer $token',
  };

  Future<bool> health() async {
    try {
      final res = await _client
          .get(Uri.parse('${ApiConfig.baseUrl}/health'))
          .timeout(ApiConfig.longTimeout);
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<RegisterResult> register({
    required String username,
    required String password,
    required String publicKey,
    String? dob,
  }) async {
    final body = <String, dynamic>{
      'username': username,
      'password': password,
      'public_key': publicKey,
    };
    if (dob != null && dob.trim().isNotEmpty) body['dob'] = dob.trim();
    final data = await _post('/register', body, timeout: ApiConfig.longTimeout);
    return RegisterResult(
      userId: data['user_id'] as String,
      username: data['username'] as String,
      token: data['token'] as String,
      expiresAt: (data['expires_at'] as num).toInt(),
    );
  }

  Future<LoginResult> login({
    required String username,
    required String password,
  }) async {
    final data = await _post('/login', {
      'username': username,
      'password': password,
    }, timeout: ApiConfig.longTimeout);
    return LoginResult(
      userId: data['user_id'] as String,
      username: data['username'] as String,
      token: data['token'] as String,
      expiresAt: (data['expires_at'] as num).toInt(),
      recoveryPending: data['recovery_pending'] as bool? ?? false,
    );
  }

  Future<bool> userExists(String username) async {
    final data = await _get('/users/${Uri.encodeComponent(username)}/exists');
    return data['exists'] as bool? ?? false;
  }

  Future<Map<String, dynamic>> publicKey(String username) async {
    return _get('/users/${Uri.encodeComponent(username)}/public-key');
  }

  // -- profile: display name + avatar, visible to everyone -----------

  /// Public profile: {"username", "display_name" (or null),
  /// "has_avatar": bool}. 404 when the username does not exist.
  Future<Map<String, dynamic>> getProfile(String username) async {
    return _get('/users/${Uri.encodeComponent(username)}/profile');
  }

  /// Presence (v1.4.31): {"username", "online": bool,
  /// "last_seen_at": unix seconds or null}. 404 when the username
  /// does not exist. `online` uses the server's delivery freshness
  /// rule (socket + a frame within 60s); `last_seen_at` is when
  /// their socket last disconnected (null = never seen online).
  Future<Map<String, dynamic>> getPresence(String username) async {
    return _get('/users/${Uri.encodeComponent(username)}/presence');
  }

  /// Direct avatar image URL for a username (404 when they have none).
  ///
  /// Cache-busting (v1.1.18, tightened v1.4.12): `?v=<version>_<slot>`.
  /// Flutter's image cache is keyed by URL, so a bare URL kept showing the
  /// OLD photo (or a stuck failed load) for the rest of the session after
  /// a photo changed. The version bumps whenever I upload a new photo, so
  /// my new photo shows everywhere at once; the 15-minute bucket forces a
  /// fresh load, so a photo someone ELSE re-uploaded also appears within
  /// ~15 minutes without waiting for an app restart. (The saved local
  /// file is the main offline path — AvatarCache writes a NEW filename
  /// on every re-download, so its FileImage cache key changes too.)
  static int _avatarVersion = 0;

  String avatarUrl(String username) {
    final slot = DateTime.now().millisecondsSinceEpoch ~/ 900000;
    return '${ApiConfig.baseUrl}/users/${Uri.encodeComponent(username)}/avatar?v=${_avatarVersion}_$slot';
  }

  /// Set my display name (1-32 chars, server-enforced). Returns the
  /// saved name. Everyone sees it.
  Future<String> setDisplayName(String token, String name) async {
    final data = await _post(
      '/users/me/display-name',
      {'display_name': name},
      token: token,
      timeout: ApiConfig.longTimeout,
    );
    return data['display_name'] as String? ?? name;
  }

  /// Change my username (4-32 chars, lowercase/digits/dot/underscore,
  /// must not start with a digit — server-enforced). Returns the saved
  /// name. The token carries the user id, so it stays valid.
  Future<String> setUsername(String token, String name) async {
    final data = await _post(
      '/users/me/username',
      {'username': name},
      token: token,
      timeout: ApiConfig.longTimeout,
    );
    return data['username'] as String? ?? name;
  }

  /// Avatar upload: bytes + their content type, max 512 KB
  /// (server limit). The client resizes to 512 px and encodes
  /// WebP first (see MediaConvert.convertAvatarForUpload);
  /// server 0.6.15 accepts image/webp, and an old 0.6.14 server
  /// 400s it — the caller catches that (ApiException.
  /// isAvatarFormatRejected) and retries as JPEG.
  Future<void> uploadAvatar(
    String token,
    List<int> bytes,
    String contentType,
  ) async {
    try {
      final res = await _client
          .post(
            Uri.parse('${ApiConfig.baseUrl}/users/me/avatar'),
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': contentType,
            },
            body: bytes,
          )
          .timeout(ApiConfig.longTimeout);
      _decode(res);
      // Upload worked — bump the avatar version so avatarUrl()
      // changes everywhere and the new photo loads at once instead
      // of showing the cached old one (v1.1.18).
      _avatarVersion++;
    } on TimeoutException {
      throw ApiException(
        'Server is waking up. Please try again in a moment.',
        kind: ApiErrorKind.wakingUp,
      );
    } on SocketException {
      throw ApiException(
        'No connection to the server. Check your internet and try again.',
        kind: ApiErrorKind.network,
      );
    } on http.ClientException {
      throw ApiException(
        'No connection to the server. Check your internet and try again.',
        kind: ApiErrorKind.network,
      );
    }
  }

  /// Delete my profile photo (v1.1.24): DELETE /users/me/avatar.
  /// Returns {"has_avatar": false}. Bumps the avatar version so
  /// avatarUrl() changes and the deleted photo is never shown
  /// again from the image cache.
  Future<void> deleteAvatar(String token) async {
    await _delete('/users/me/avatar', token: token);
    _avatarVersion++;
  }

  // -- groups -----------------------------------------------------------

  /// Create a group. Members are usernames; 0 members is allowed
  /// (a group of just me). Returns {"group_id", "name", "members"}.
  Future<Map<String, dynamic>> createGroup(
    String token,
    String name,
    List<String> members,
  ) async {
    return _post(
      '/groups',
      {'name': name, 'members': members},
      token: token,
      timeout: ApiConfig.longTimeout,
    );
  }

  /// Groups I belong to: {"groups": [{"group_id", "name",
  /// "members": [usernames], "created_at", "has_photo",
  /// "photo_version", "nicknames": {username: nickname}}]}.
  /// The photo version is the server's — it bumps on every photo
  /// change, so groupPhotoUrl() below shows the new photo at once.
  Future<Map<String, dynamic>> myGroups(String token) async {
    return _get('/groups/mine', token: token);
  }

  /// Direct group photo URL. The `?v=` is the SERVER's photo
  /// version (bumps on every change / removal), so the new photo
  /// — or the fallback icon after a removal — loads in the chat
  /// list, the inbox header and the group profile at once.
  String groupPhotoUrl(String groupId, int version) {
    return '${ApiConfig.baseUrl}/groups/$groupId/photo?v=$version';
  }

  /// One group by id: {"group_id", "name", "members",
  /// "created_at", "has_photo", "photo_version",
  /// "nicknames": {username: nickname}}.
  Future<Map<String, dynamic>> getGroup(String token, String groupId) async {
    return _get('/groups/$groupId', token: token);
  }

  /// Rename a group (any member — no admin gate, server 1.0.4).
  /// Returns the fresh group.
  Future<Map<String, dynamic>> renameGroup(
    String token,
    String groupId,
    String name,
  ) async {
    return _post(
      '/groups/$groupId/rename',
      {'name': name},
      token: token,
      timeout: ApiConfig.longTimeout,
    );
  }

  /// Add one member (any member — including re-adding a member
  /// who was removed). Returns the fresh group.
  Future<Map<String, dynamic>> addGroupMember(
    String token,
    String groupId,
    String username,
  ) async {
    return _post(
      '/groups/$groupId/members',
      {'username': username},
      token: token,
      timeout: ApiConfig.longTimeout,
    );
  }

  /// Remove one member (any member). Cannot remove yourself —
  /// leave the group instead. Returns the fresh group.
  Future<Map<String, dynamic>> removeGroupMember(
    String token,
    String groupId,
    String username,
  ) async {
    return _post(
      '/groups/$groupId/members/remove',
      {'username': username},
      token: token,
      timeout: ApiConfig.longTimeout,
    );
  }

  /// Leave a group. Returns {"group_id", "left": true}.
  Future<Map<String, dynamic>> leaveGroup(String token, String groupId) async {
    return _post(
      '/groups/$groupId/leave',
      {},
      token: token,
      timeout: ApiConfig.longTimeout,
    );
  }

  /// Set (or clear, with an empty nickname) one member's
  /// nickname in a group (any member). Returns the fresh group.
  Future<Map<String, dynamic>> setGroupNickname(
    String token,
    String groupId,
    String username,
    String nickname,
  ) async {
    return _post(
      '/groups/$groupId/nickname',
      {'username': username, 'nickname': nickname},
      token: token,
      timeout: ApiConfig.longTimeout,
    );
  }

  /// Upload a group photo: bytes + their content type, max 512 KB
  /// (server limit). The client resizes to 512 px and encodes
  /// WebP first (see MediaConvert.convertAvatarForUpload); the
  /// server accepts image/webp. Returns {"has_photo": true,
  /// "photo_version": n}.
  Future<Map<String, dynamic>> uploadGroupPhoto(
    String token,
    String groupId,
    List<int> bytes,
    String contentType,
  ) async {
    try {
      final res = await _client
          .post(
            Uri.parse('${ApiConfig.baseUrl}/groups/$groupId/photo'),
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': contentType,
            },
            body: bytes,
          )
          .timeout(ApiConfig.longTimeout);
      return _decode(res);
    } on TimeoutException {
      throw ApiException(
        'Server is waking up. Please try again in a moment.',
        kind: ApiErrorKind.wakingUp,
      );
    } on SocketException {
      throw ApiException(
        'No connection to the server. Check your internet and try again.',
        kind: ApiErrorKind.network,
      );
    } on http.ClientException {
      throw ApiException(
        'No connection to the server. Check your internet and try again.',
        kind: ApiErrorKind.network,
      );
    }
  }

  /// Delete a group's photo. Returns {"has_photo": false,
  /// "photo_version": n}.
  Future<Map<String, dynamic>> deleteGroupPhoto(
    String token,
    String groupId,
  ) async {
    return _delete('/groups/$groupId/photo', token: token);
  }

  /// Create (or return the existing) invite code for a group.
  /// Returns {"group_id", "invite_code"}. The shareable link is
  /// `<baseUrl>/invite-group/<code>`.
  Future<Map<String, dynamic>> createGroupInvite(
    String token,
    String groupId,
  ) async {
    return _post(
      '/groups/$groupId/invite',
      {},
      token: token,
      timeout: ApiConfig.longTimeout,
    );
  }

  /// Invite preview (authed): {"group_id", "name", "member_count",
  /// "has_photo", "photo_version", "is_member"}.
  Future<Map<String, dynamic>> previewGroupInvite(
    String token,
    String code,
  ) async {
    return _get('/group-invite/$code', token: token);
  }

  /// Join a group through its invite code. Idempotent — joining
  /// a group I am already in is a plain success. Returns the
  /// fresh group.
  Future<Map<String, dynamic>> joinGroupViaInvite(
    String token,
    String code,
  ) async {
    return _post(
      '/group-invite/$code/join',
      {},
      token: token,
      timeout: ApiConfig.longTimeout,
    );
  }

  /// Send a text message to a group. The server fans it out to every
  /// other member (live over their WebSocket, or stored for delivery
  /// when they reconnect). Returns {"sent_to": n}.
  Future<Map<String, dynamic>> sendGroupMessage(
    String token,
    String groupId,
    String text, {
    String? replyTo,
    String? replySenderName,
    bool replySenderIsMine = false,
    String? replyKind,
    String? replyId,
    // Media / sticker (v1.4.37, server 0.6.12): the server puts
    // these into every member's envelope, like the text itself.
    // Without them a group sticker arrived as plain text and a
    // group photo never arrived at all.
    String? mediaKind,
    String? mediaId,
    String? fileName,
    // Voice length in whole seconds (v1.4.41, server 0.6.13) —
    // carried into every member's envelope, like media_kind.
    int durationSec = 0,
  }) async {
    // Reply quote (v1.4.30, server 0.6.10): the server puts these
    // fields into every member's envelope, like the text itself.
    final body = <String, dynamic>{'text': text};
    if (replyTo != null) body['reply_to'] = replyTo;
    if (replySenderName != null) body['reply_sender'] = replySenderName;
    if (replySenderIsMine) body['reply_mine'] = true;
    if (replyKind != null) body['reply_kind'] = replyKind;
    if (replyId != null) body['reply_id'] = replyId;
    if (mediaKind != null) body['media_kind'] = mediaKind;
    if (mediaId != null) body['media_id'] = mediaId;
    if (fileName != null) body['file_name'] = fileName;
    if (durationSec > 0) body['duration_sec'] = durationSec;
    return _post(
      '/groups/$groupId/messages',
      body,
      token: token,
      timeout: ApiConfig.longTimeout,
    );
  }

  /// Step 1 of recovery: identification only. DOB is NEVER proof.
  Future<String> recoveryStart({required String username, String? dob}) async {
    final body = <String, dynamic>{'username': username};
    if (dob != null && dob.trim().isNotEmpty) body['dob'] = dob.trim();
    final data = await _post(
      '/recovery/start',
      body,
      timeout: ApiConfig.longTimeout,
    );
    return data['message'] as String? ?? 'Account identified.';
  }

  Future<void> recoveryCancel(String token) async {
    await _post('/recovery/cancel', {}, token: token);
  }

  /// Verify-only words check (v1.8.7 checked the 12-word phrase,
  /// v1.8.8 checks the 1-3 recovery words instead): proves the
  /// words WITHOUT starting a password recovery — Black Hole's
  /// Forgot PIN uses this. The server compares against the stored
  /// Argon2id hash under the same 5/hour rate limit, but changes
  /// nothing. Success = no throw; wrong words (or the rate limit)
  /// throws an ApiException with the server's message. Do NOT
  /// reuse the password-recovery confirm here: it queues a new
  /// password effective in 24h.
  Future<void> recoveryVerifyWords({
    required String username,
    required String recoveryWords,
  }) async {
    await _post('/recovery/verify-phrase', {
      'username': username,
      'recovery_words': recoveryWords,
    }, timeout: ApiConfig.longTimeout);
  }

  /// Whether this account has recovery words set (Settings shows
  /// "Set" vs "Not set" from this — the words are never returned).
  Future<bool> recoveryWordsStatus(String token) async {
    final data = await _get('/recovery/words/status', token: token);
    return data['set'] as bool? ?? false;
  }

  // -- unified user form / secret recovery / share / receipts --------
  // (v1.0.0; AuthService/ShareService/ChatService still carry their
  // own tiny _postJson helpers — these are the canonical versions.)

  /// Unified login-or-register: existing username + right password
  /// logs in; wrong password errors; new username registers.
  Future<Map<String, dynamic>> userForm({
    required String username,
    required String password,
    required String publicKey,
  }) async => _post('/auth/user-form', {
    'username': username,
    'password': password,
    'public_key': publicKey,
  }, timeout: ApiConfig.longTimeout);

  /// Set/change the recovery words (Settings, or right after
  /// registration). The account password is required as
  /// confirmation; only the words' Argon2id hash is stored.
  Future<void> setRecoveryWords(
    String token,
    String words,
    String password,
  ) async => _post(
    '/recovery/secret/set',
    {'recovery_words': words, 'password': password},
    token: token,
    timeout: ApiConfig.longTimeout,
  );

  /// Words-based recovery (no login needed): username + words ->
  /// new password, effective after the same 24h delay.
  Future<Map<String, dynamic>> recoverWithWords({
    required String username,
    required String words,
    required String newPassword,
  }) async => _post('/recovery/secret/confirm', {
    'username': username,
    'recovery_words': words,
    'new_password': newPassword,
  }, timeout: ApiConfig.longTimeout);

  /// Delete the account (Settings → Delete account): username +
  /// recovery words ONLY — no password, no token. The words are
  /// the credential, verified server-side against the stored
  /// Argon2id hash (5/hour per user). Wrong words throw an
  /// ApiException with the server's message; words not set throws
  /// the server's 404. Call this BEFORE wiping anything locally
  /// — a failed delete must change nothing on the phone.
  Future<void> deleteAccount({
    required String username,
    required String recoveryWords,
  }) async => _post('/account/delete', {
    'username': username,
    'recovery_words': recoveryWords,
  }, timeout: ApiConfig.longTimeout);

  /// Identity (E2EE) public keys (v2.0.9, server 1.1.4): the server
  /// is only a directory — it stores public keys, never private
  /// ones, and cannot decrypt anything.
  Future<void> uploadIdentityKey(String token, String publicKeyBase64) async {
    await _post('/keys', {'public_key': publicKeyBase64}, token: token);
  }

  /// Fetch a user's public key, or null when they have none yet
  /// (old app version / never generated). 404 is not an error here.
  Future<String?> fetchIdentityKey(String token, String username) async {
    try {
      final data = await _get(
        '/keys/${Uri.encodeComponent(username.toLowerCase())}',
        token: token,
      );
      final key = data['public_key'] as String?;
      return (key == null || key.isEmpty) ? null : key;
    } on ApiException catch (e) {
      if (e.kind == ApiErrorKind.notFound) return null;
      rethrow;
    }
  }

  /// X3DH one-time prekeys (v2.4.0, server 1.1.7): the server is
  /// only a directory — it stores public keys, never private
  /// ones. A signed prekey in the body REPLACES the user's whole
  /// prekey set (new identity session); a batch without one only
  /// adds keys. Returns the remaining one-time key count.
  Future<int> uploadPrekeys(
    String token, {
    Map<String, dynamic>? signedPrekey,
    required List<Map<String, dynamic>> oneTimePrekeys,
  }) async {
    final data = await _post(
      '/prekeys',
      {
        ?'signed_prekey': signedPrekey,
        'one_time_prekeys': oneTimePrekeys,
      },
      token: token,
    );
    return (data['onetime_count'] as num?)?.toInt() ?? 0;
  }

  /// My own signed prekey + how many one-time prekeys I have
  /// left (for the top-up check). Null on any failure.
  Future<({int? signedPrekeyId, int onetimeCount})?> myPrekeys(
    String token,
  ) async {
    try {
      final data = await _get('/prekeys/me', token: token);
      final spk = data['signed_prekey'] as Map<String, dynamic>?;
      return (
        signedPrekeyId: (spk?['id'] as num?)?.toInt(),
        onetimeCount: (data['onetime_count'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }

  /// Fetch a user's X3DH prekey bundle — and CONSUME one one-time
  /// prekey on the server. Null when the user has no prekeys (old
  /// app / old server): the caller then falls back to the static
  /// root (v2 behaviour). 404 is not an error here.
  Future<PrekeyBundle?> fetchPrekeyBundle(
    String token,
    String username,
  ) async {
    try {
      final data = await _get(
        '/prekeys/${Uri.encodeComponent(username.toLowerCase())}',
        token: token,
      );
      return PrekeyBundle.fromJson(data);
    } on ApiException catch (e) {
      if (e.kind == ApiErrorKind.notFound) return null;
      rethrow;
    }
  }

  Future<Map<String, dynamic>> createShare(
    String token,
    String viewerUsername,
    String kind,
  ) async => _post(
    '/share/create',
    {'viewer_username': viewerUsername, 'kind': kind},
    token: token,
    timeout: ApiConfig.longTimeout,
  );

  Future<Map<String, dynamic>> joinShare(
    String token,
    String roomId,
    String password,
  ) async => _post(
    '/share/join',
    {'room_id': roomId, 'password': password},
    token: token,
    timeout: ApiConfig.longTimeout,
  );

  /// LiveKit share token (v2.0.7): the screen / camera share rides
  /// LiveKit Cloud (SFU) now, not P2P. The server checks the share
  /// password exactly like /share/join (host included — the host
  /// needs a token to publish) and mints a short-lived LiveKit
  /// access token. Returns {url, token, room, host_username,
  /// kind}. The URL + token come from the server, so the app never
  /// holds the LiveKit API secret — the secret lives only in the
  /// server's env. A 503 means LiveKit is not configured on the
  /// server yet (LIVEKIT_* env vars missing).
  Future<Map<String, dynamic>> livekitShareToken(
    String token,
    String roomId,
    String password,
  ) async => _post(
    '/livekit/share-token',
    {'room_id': roomId, 'password': password},
    token: token,
    timeout: ApiConfig.longTimeout,
  );

  Future<void> revokeShare(String token, String roomId) async => _post(
    '/share/revoke',
    {'room_id': roomId},
    token: token,
    timeout: ApiConfig.longTimeout,
  );

  Future<void> setFcmToken(String token, String fcmToken) async => _post(
    '/users/me/fcm-token',
    {'fcm_token': fcmToken},
    token: token,
    timeout: ApiConfig.longTimeout,
  );

  Future<void> postReceipt(
    String token,
    String id,
    String kind,
    String to,
  ) async => _post(
    '/receipts',
    {'id': id, 'kind': kind, 'to': to},
    token: token,
    timeout: ApiConfig.longTimeout,
  );

  /// Chunked media upload (server POST /media/upload, raw bytes per
  /// chunk, max 10 MB per chunk). Returns (mediaId, url).
  /// NOTE: the server only accepts kind image|video. Voice and
  /// document bytes are uploaded in the `video` slot (100 MB limit)
  /// until the server gains audio/document kinds — the true kind
  /// travels in the chat envelope (media_kind), not in this call.
  /// Chunked upload (4 MB chunks). [onProgress] is called after
  /// every chunk with (sentBytes, totalBytes) so the chat can show
  /// a small circular upload indicator on the sending bubble
  /// (v1.4.2) instead of a full-width bar.
  Future<(String, String)> uploadMedia({
    required String token,
    required String kind,
    required List<int> bytes,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final serverKind = (kind == 'image') ? 'image' : 'video';
    const chunkSize = 4 * 1024 * 1024; // 4 MB chunks, well under 10 MB
    final totalChunks = (bytes.length + chunkSize - 1) ~/ chunkSize;
    final uploadId = 'u${DateTime.now().millisecondsSinceEpoch}${bytes.length}';
    Map<String, dynamic> last = {};
    for (var i = 0; i < totalChunks; i++) {
      final start = i * chunkSize;
      final end = (start + chunkSize).clamp(0, bytes.length);
      final chunk = bytes.sublist(start, end);
      final res = await _client
          .post(
            Uri.parse('${ApiConfig.baseUrl}/media/upload?kind=$serverKind'),
            headers: {
              'Authorization': 'Bearer $token',
              'X-Upload-Id': uploadId,
              'X-Chunk-Index': '$i',
              'X-Total-Chunks': '$totalChunks',
              'Content-Type': 'application/octet-stream',
            },
            body: chunk,
          )
          .timeout(ApiConfig.longTimeout);
      last = _decode(res);
      onProgress?.call(end, bytes.length);
    }
    return (last['media_id'] as String, last['url'] as String? ?? '');
  }

  /// Download-once media (server GET /media/:id). Returns the raw
  /// bytes; the server deletes its copy after this download.
  /// Streamed (v1.4.5) so the chat can show live progress:
  /// [onProgress] is called per chunk with (receivedBytes,
  /// totalBytes) — total is 0 when the server sends no length.
  Future<List<int>> downloadMedia(
    String token,
    String mediaId, {
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    final request = http.Request(
      'GET',
      Uri.parse(
        "${ApiConfig.baseUrl}/media/$mediaId?token=${Uri.encodeComponent(token)}",
      ),
    );
    request.headers['Authorization'] = 'Bearer $token';
    final streamed = await _client.send(request).timeout(ApiConfig.longTimeout);
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      throw ApiException(
        'Could not download media (${streamed.statusCode}).',
        kind: ApiErrorKind.serverError,
      );
    }
    final total = streamed.contentLength ?? 0;
    final bytes = <int>[];
    var received = 0;
    await for (final chunk in streamed.stream) {
      bytes.addAll(chunk);
      received += chunk.length;
      onProgress?.call(received, total);
    }
    return bytes;
  }

  // -- low-level helpers -------------------------------------------------

  Future<Map<String, dynamic>> _get(String path, {String? token}) async {
    try {
      final res = await _client
          .get(
            Uri.parse('${ApiConfig.baseUrl}$path'),
            headers: token == null ? _jsonHeaders : _authHeaders(token),
          )
          .timeout(ApiConfig.shortTimeout);
      return _decode(res);
    } on TimeoutException {
      throw ApiException(
        'Server is waking up. Please try again in a moment.',
        kind: ApiErrorKind.wakingUp,
      );
    } on SocketException {
      throw ApiException(
        'No connection to the server. Check your internet and try again.',
        kind: ApiErrorKind.network,
      );
    } on http.ClientException {
      throw ApiException(
        'No connection to the server. Check your internet and try again.',
        kind: ApiErrorKind.network,
      );
    }
  }

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    String? token,
    Duration timeout = ApiConfig.shortTimeout,
  }) async {
    try {
      final res = await _client
          .post(
            Uri.parse('${ApiConfig.baseUrl}$path'),
            headers: token == null ? _jsonHeaders : _authHeaders(token),
            body: jsonEncode(body),
          )
          .timeout(timeout);
      return _decode(res);
    } on TimeoutException {
      throw ApiException(
        'Server is waking up. Please try again in a moment.',
        kind: ApiErrorKind.wakingUp,
      );
    } on SocketException {
      throw ApiException(
        'No connection to the server. Check your internet and try again.',
        kind: ApiErrorKind.network,
      );
    } on http.ClientException {
      throw ApiException(
        'No connection to the server. Check your internet and try again.',
        kind: ApiErrorKind.network,
      );
    }
  }

  Future<Map<String, dynamic>> _delete(String path, {String? token}) async {
    try {
      final res = await _client
          .delete(
            Uri.parse('${ApiConfig.baseUrl}$path'),
            headers: token == null ? _jsonHeaders : _authHeaders(token),
          )
          .timeout(ApiConfig.shortTimeout);
      return _decode(res);
    } on TimeoutException {
      throw ApiException(
        'Server is waking up. Please try again in a moment.',
        kind: ApiErrorKind.wakingUp,
      );
    } on SocketException {
      throw ApiException(
        'No connection to the server. Check your internet and try again.',
        kind: ApiErrorKind.network,
      );
    } on http.ClientException {
      throw ApiException(
        'No connection to the server. Check your internet and try again.',
        kind: ApiErrorKind.network,
      );
    }
  }

  Map<String, dynamic> _decode(http.Response res) {
    // NOTE: `data` must NOT be final — assigning it in both try and
    // catch makes the compiler complain "might already be assigned".
    Map<String, dynamic> data = <String, dynamic>{};
    try {
      data = jsonDecode(res.body) as Map<String, dynamic>;
    } catch (_) {
      data = <String, dynamic>{};
    }
    if (res.statusCode >= 200 && res.statusCode < 300) return data;
    final message =
        data['error'] as String? ?? 'Server error (${res.statusCode}).';
    switch (res.statusCode) {
      case 401:
        throw ApiException(message, kind: ApiErrorKind.unauthorized);
      case 404:
        throw ApiException(message, kind: ApiErrorKind.notFound);
      case 429:
        throw ApiException(message, kind: ApiErrorKind.rateLimited);
      default:
        throw ApiException(message, kind: ApiErrorKind.serverError);
    }
  }
}
