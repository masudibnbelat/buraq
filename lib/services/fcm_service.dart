// Location: lib/services/fcm_service.dart
import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

import 'auth_service.dart';
import 'notification_service.dart';

/// Firebase Cloud Messaging — closed-app push (v1.1.29).
///
/// What this does:
///   * foreground push (onMessage) -> local notification via
///     [NotificationService] (same channels/payloads as the socket
///     path, so a tap opens the same chat).
///   * tap on a push while the app is backgrounded (onMessageOpenedApp)
///     -> the same payload string [main.dart] already routes.
///   * token -> [NotificationService.registerFcmToken] after login
///     and on every token refresh, so the server can push to this
///     device when the socket is dead.
///
/// What this does NOT do: save message content anywhere. The server
/// stores an offline envelope and re-delivers it on the next socket
/// connect; the message itself arrives through that envelope when
/// the app opens. FCM here only knocks (notification) — see the
/// same comment on the background handler in main.dart.
///
/// HONEST LIMIT — LIVE CALL TO A FULLY-CLOSED APP: a live call
/// still cannot ring on a closed app — the WebRTC offer needs a
/// live socket, so the caller sees the peer offline and the closed
/// phone gets a missed-call notification instead. FCM in this
/// version delivers message notifications + missed-call
/// notifications to a closed app, not a ringing call.
class FcmService {
  FcmService._();
  static final FcmService instance = FcmService._();

  bool _listenersSet = false;

  /// Wire FCM listeners + permission + (when logged in) the first
  /// token registration. Safe to call when Firebase is not set up
  /// or the user is logged out — it just does nothing. Never throws.
  /// [onNotificationTap] is main.dart's handleNotificationTap.
  Future<void> init({
    required Future<void> Function(String payload) onNotificationTap,
  }) async {
    if (kIsWeb) return;
    try {
      // One system dialog (Android 13+). NotificationService's
      // requestPermissions is a separate call and a no-op second
      // dialog — the user only ever sees one.
      await FirebaseMessaging.instance.requestPermission();
      if (!_listenersSet) {
        _listenersSet = true;
        FirebaseMessaging.onMessage.listen((message) {
          unawaited(_onForegroundMessage(message));
        });
        FirebaseMessaging.onMessageOpenedApp.listen((message) {
          final payload = _payloadFor(message);
          if (payload != null) unawaited(onNotificationTap(payload));
        });
        FirebaseMessaging.instance.onTokenRefresh.listen((_) {
          unawaited(registerToken());
        });
      }
      await registerToken();
    } catch (_) {
      // Firebase absent / Play services missing: local
      // notifications + socket delivery keep working as before.
    }
  }

  /// Foreground push: the socket path never fires for the same
  /// message (the server only sends FCM when the recipient is
  /// offline), so there is no double notification.
  Future<void> _onForegroundMessage(RemoteMessage message) async {
    try {
      final data = message.data;
      final type = data['type'] as String? ?? '';
      if (type == 'message') {
        final chatId = data['chat_id'] as String? ?? '';
        if (chatId.isEmpty) return;
        await NotificationService.instance.showMessage(
          senderName:
              data['from_name'] as String? ??
              data['from'] as String? ??
              'Buraq',
          preview: data['preview'] as String? ?? 'New message',
          chatId: chatId,
        );
      } else if (type == 'missed_call') {
        final chatId = data['chat_id'] as String? ?? '';
        if (chatId.isEmpty) return;
        await NotificationService.instance.showMessage(
          senderName:
              data['from_name'] as String? ??
              data['from'] as String? ??
              'Buraq',
          preview:
              'Missed ${data['is_video'] == 'true' ? 'video' : 'voice'} call',
          chatId: chatId,
        );
      }
    } catch (_) {}
  }

  /// `'message:<chat_id>'` — the payload string main.dart routes.
  /// Null when there is no chat to open (plain tap just opens app).
  String? _payloadFor(RemoteMessage message) {
    final chatId = message.data['chat_id'] as String? ?? '';
    if (chatId.isEmpty) return null;
    return 'message:$chatId';
  }

  /// Send this device's FCM token to the server (POST
  /// /users/me/fcm-token). Only when logged in; first registration
  /// needs one app open after login. Never throws.
  Future<void> registerToken() async {
    try {
      final auth = AuthService.instance;
      if (!auth.isLoggedIn || auth.token == null) return;
      final fcmToken = await FirebaseMessaging.instance.getToken();
      if (fcmToken == null || fcmToken.isEmpty) return;
      await NotificationService.instance.registerFcmToken(
        auth.token!,
        fcmToken,
      );
    } catch (_) {}
  }

  /// Drop this device's FCM token so the server's stored token goes
  /// stale: its next send 404s and gets deleted server-side. Used
  /// on logout. Never throws, never breaks logout.
  Future<void> deleteToken() async {
    try {
      await FirebaseMessaging.instance.deleteToken();
    } catch (_) {}
  }
}
