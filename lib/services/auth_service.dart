import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/api_config.dart';
import 'api_client.dart';
import 'black_hole_service.dart';
import 'chat_service.dart';
import 'friend_requests.dart';
import 'local_db.dart';

/// Result of the ONE unified user form (POST /auth/user-form).
/// The server decides: username exists + password matches -> login;
/// username does not exist -> a new account is created. The server
/// NEVER creates an account over an existing username, and a wrong
/// password is an error, never a new account.
class UserFormResult {
  UserFormResult({
    required this.created,
    required this.userId,
    required this.username,
    required this.token,
    required this.expiresAt,
    this.recoveryPending = false,
  });
  final bool created;
  final String userId;
  final String username;
  final String token;
  final int expiresAt;

  final bool recoveryPending;
}

/// shared_preferences so a restart keeps you logged in until the
/// token expires (30 days, server-side).
///
/// SECURITY — NO AUTO-ACCOUNT: this class NEVER creates an account
/// on its own. `register()` and `login()` are only ever called from
/// the AuthScreen when the user taps the button. A first launch with
/// no saved token stays on Welcome/Register/Login (see main.dart).
///
/// PLACEHOLDER PUBLIC KEY: Phase 1 has no real E2EE crypto yet (the
/// Rust crypto core comes in Phase 3). Register needs a non-empty
/// `public_key`, so we send a random base64 placeholder. It is NOT a
/// real identity key and must NOT be trusted as one — Phase 3 replaces
/// it with a real X25519 identity key bundle.
class AuthService {
  AuthService._();
  static final AuthService instance = AuthService._();

  final ApiClient api = ApiClient();

  String? token;
  String? userId;
  String? username;
  int? expiresAt; // unix seconds, from the server

  bool get isLoggedIn {
    if (token == null || token!.isEmpty) return false;
    if (expiresAt == null) return true;
    return DateTime.now().millisecondsSinceEpoch ~/ 1000 < expiresAt!;
  }

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    token = prefs.getString('auth_token');
    userId = prefs.getString('auth_user_id');
    username = prefs.getString('auth_username');
    expiresAt = prefs.getInt('auth_expires_at');
    if (username != null && username!.isNotEmpty) {
      FriendRequestStore.instance.setOwner(username!);
    }
    // DATA-LOSS FIX (v1.1.15): an expired / dead token (e.g. the server
    // restarted without TOKEN_SECRET, or the server DB was wiped on a
    // Render redeploy) must NEVER wipe the phone's local data. The old
    // code called logout() here, and logout() clears FriendRequestStore
    // (contacts) + notes + display names — so one dead token emptied
    // the whole inbox list even though the messages were still in
    // SQLite. Now only the dead session is cleared; contacts, notes,
    // display names and message history all stay, and the saved
    // username is kept so the login screen can prefill it.
    if (!isLoggedIn && token != null) await clearSessionOnly();
  }

  /// Clear ONLY the dead session: token + user id + expiry. Keeps
  /// `auth_username` stored and also saves it as `auth_last_username`
  /// for the login-screen prefill. NEVER touches FriendRequestStore,
  /// notes, display names, or ChatStore / LocalDb messages. Use this
  /// for an expired / invalid token. Explicit log-out still uses
  /// [logout], which wipes local account data on purpose.
  Future<void> clearSessionOnly() async {
    ChatService.instance.disconnectSocketOnly();
    final savedUsername = username;
    token = null;
    userId = null;
    expiresAt = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('auth_token');
    await prefs.remove('auth_user_id');
    await prefs.remove('auth_expires_at');
    if (savedUsername != null && savedUsername.isNotEmpty) {
      await prefs.setString('auth_last_username', savedUsername);
    }
  }

  /// Last username used on this phone (for the login-screen prefill
  /// after a dead token / explicit log-out). Falls back to the saved
  /// `auth_username` when present.
  static Future<String?> lastUsername() async {
    final prefs = await SharedPreferences.getInstance();
    final last = prefs.getString('auth_last_username');
    if (last != null && last.isNotEmpty) return last;
    final saved = prefs.getString('auth_username');
    if (saved != null && saved.isNotEmpty) return saved;
    return null;
  }

  Future<void> register({
    required String username,
    required String password,
    String? dob,
  }) async {
    final result = await api.register(
      username: username,
      password: password,
      publicKey: _placeholderPublicKey(),
      dob: dob,
    );
    await _save(result.token, result.userId, result.username, result.expiresAt);
  }

  /// Returns true when a recovery is pending on this account.
  Future<bool> login({
    required String username,
    required String password,
  }) async {
    final result = await api.login(username: username, password: password);
    await _save(result.token, result.userId, result.username, result.expiresAt);
    return result.recoveryPending;
  }

  /// THE unified user form: one call, username + password only.
  /// Existing username + right password -> logged in (created=false).
  /// Existing username + wrong password -> ApiException, no account
  /// is touched. New username -> account created (created=true) and
  /// the caller must ask for the recovery words next (mandatory).
  Future<UserFormResult> userForm({
    required String username,
    required String password,
  }) async {
    // BUG FIX (v1.0.1): this call runs BEFORE login, so there is no
    // token yet. _postJson defaults to auth:true and threw
    // 'Log in first.' for every new user — that red error on the
    // screenshot. It must go out unauthenticated.
    final data = await _postJson('/auth/user-form', {
      'username': username,
      'password': password,
      'public_key': _placeholderPublicKey(),
    }, auth: false);
    final result = UserFormResult(
      created: data['created'] as bool? ?? false,
      userId: data['user_id'] as String,
      username: data['username'] as String,
      token: data['token'] as String,
      expiresAt: (data['expires_at'] as num).toInt(),
      recoveryPending: data['recovery_pending'] as bool? ?? false,
    );
    await _save(result.token, result.userId, result.username, result.expiresAt);
    return result;
  }

  /// Set the recovery words (1-3) for the logged-in account.
  /// Only their Argon2id hash is stored server-side, never the
  /// words. The account password is required as confirmation.
  /// Call this right after registration (created == true) and
  /// from Settings to set/change them later.
  Future<void> setRecoveryWords(String words, String password) async {
    await _postJson('/recovery/secret/set', {
      'recovery_words': words,
      'password': password,
    });
  }

  /// Words-based recovery (no login needed): username + words ->
  /// new password, effective after a 24h delay. Returns the
  /// server payload (message, effective_at).
  Future<Map<String, dynamic>> recoverWithWords({
    required String username,
    required String words,
    required String newPassword,
  }) async {
    return _postJson('/recovery/secret/confirm', {
      'username': username,
      'recovery_words': words,
      'new_password': newPassword,
    }, auth: false);
  }

  /// Minimal authed POST helper. ApiClient is owned by the
  /// coordinator (see the Phase 3 report for the exact methods to
  /// move there); this keeps the new endpoints working now without
  /// touching api_client.dart.
  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, dynamic> body, {
    bool auth = true,
  }) async {
    final headers = <String, String>{'Content-Type': 'application/json'};
    if (auth) {
      if (token == null || token!.isEmpty) {
        throw ApiException('Log in first.', kind: ApiErrorKind.unauthorized);
      }
      headers['Authorization'] = 'Bearer $token';
    }
    http.Response res;
    try {
      res = await http
          .post(
            Uri.parse('${ApiConfig.baseUrl}$path'),
            headers: headers,
            body: jsonEncode(body),
          )
          .timeout(ApiConfig.longTimeout);
    } on TimeoutException {
      throw ApiException(
        'Server is waking up. Please try again in a moment.',
        kind: ApiErrorKind.wakingUp,
      );
    } catch (_) {
      throw ApiException(
        'Could not reach the server. Try again.',
        kind: ApiErrorKind.network,
      );
    }
    Map<String, dynamic> data = <String, dynamic>{};
    try {
      data = jsonDecode(res.body) as Map<String, dynamic>;
    } catch (_) {}
    if (res.statusCode >= 200 && res.statusCode < 300) return data;
    final message =
        data['error'] as String? ?? 'Server error (${res.statusCode}).';
    throw ApiException(message, kind: ApiErrorKind.serverError);
  }

  /// Log out: ONLY the session goes (token + user id + expiry),
  /// the live socket is closed, and the login screen prefill is
  /// kept. v1.1.26 — the inbox, contacts, message history, notes
  /// and display names STAY in SQLite / prefs: logging out used
  /// to wipe FriendRequestStore + notes, so the whole inbox
  /// vanished and the other user could not be found again after
  /// logging back in. Same account logging in again now finds
  /// its inbox exactly as it left it. A DIFFERENT account is
  /// handled at login (FriendRequestStore.ensureOwner clears the
  /// old account's lists then, and contacts are keyed by owner).
  Future<void> logout() async {
    // v1.1.29 — drop this device's FCM token first so the server's
    // stored token goes stale (its next send 404s and gets deleted
    // server-side). Never breaks logout: wrapped in try/catch, and
    // Firebase may be absent on this device.
    try {
      await FirebaseMessaging.instance.deleteToken();
    } catch (_) {}
    ChatService.instance.disconnectSocketOnly();
    final savedUsername = username;
    token = null;
    userId = null;
    username = null;
    expiresAt = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('auth_token');
    await prefs.remove('auth_user_id');
    await prefs.remove('auth_username');
    await prefs.remove('auth_expires_at');
    if (savedUsername != null && savedUsername.isNotEmpty) {
      await prefs.setString('auth_last_username', savedUsername);
    }
  }

  /// Delete-account local wipe: everything this account left on
  /// this phone goes — chats / messages / outbox / inbox /
  /// profiles (LocalDb.clearAll), friend requests, the Black Hole
  /// vault (PIN + hidden list), per-chat mutes / pins, group meta
  /// + cached group photos, saved avatars + downloaded media,
  /// display name, linked devices and the login prefill — then
  /// the session itself (logout). Every step is best-effort: a
  /// failed step never aborts the rest or throws, because the
  /// server already deleted the account and the phone must end
  /// signed out either way. Call ONLY after the server confirmed
  /// the delete — never on a failed call.
  Future<void> deleteAccountLocally() async {
    Future<void> attempt(Future<void> Function() fn) async {
      try {
        await fn();
      } catch (_) {}
    }

    await attempt(() => LocalDb.instance.clearAll());
    await attempt(() => FriendRequestStore.instance.clear());
    await attempt(() => BlackHoleService.instance.clear());
    await attempt(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('hidden_chats_v1');
      await prefs.remove('display_name_v1');
      await prefs.remove('auth_last_username');
      await prefs.remove('linked_devices_v1');
      for (final key in prefs.getKeys().toList()) {
        if (key.startsWith('chat_muted_v1_') ||
            key.startsWith('chat_pins_v1_') ||
            key.startsWith('group_meta_v1_') ||
            key.startsWith('group_photo_') ||
            key.startsWith('chat_msgs_v2_')) {
          await prefs.remove(key);
        }
      }
    });
    await attempt(() async {
      final docs = await getApplicationDocumentsDirectory();
      final avatars = Directory('${docs.path}/avatars');
      if (await avatars.exists()) await avatars.delete(recursive: true);
      final media = Directory('${docs.path}/media');
      if (await media.exists()) await media.delete(recursive: true);
    });
    await logout();
  }

  Future<void> _save(
    String newToken,
    String newUserId,
    String newUsername,
    int newExpiresAt,
  ) async {
    token = newToken;
    userId = newUserId;
    username = newUsername;
    expiresAt = newExpiresAt;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('auth_token', newToken);
    await prefs.setString('auth_user_id', newUserId);
    await prefs.setString('auth_username', newUsername);
    await prefs.setString('auth_last_username', newUsername);
    await prefs.setInt('auth_expires_at', newExpiresAt);
    // Owner switch (v1.1.26): a different account on this phone
    // starts with its own inbox; the same account keeps its own.
    await FriendRequestStore.instance.ensureOwner(newUsername);
  }

  /// After a username change: the token stays valid (it carries the
  /// user id), but the stored identity must follow the new name.
  Future<void> updateUsername(String newUsername) async {
    username = newUsername;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('auth_username', newUsername);
  }

  String _placeholderPublicKey() {
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    return base64Encode(bytes);
  }
}
