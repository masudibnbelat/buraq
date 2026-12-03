// Location: lib/services/fcm_service.dart
import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

import 'auth_service.dart';
import 'call_service.dart';
import 'chat_service.dart';
import 'notification_service.dart';
import 'pending_incoming_call.dart';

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
/// HONEST LIMIT — LIVE CALL TO A FULLY-CLOSED APP (v1.1.30,
/// server 0.6.0): push-to-ring. When an offer finds the peer
/// offline, the server stores the pending call and sends an FCM
/// push (type 'call'); the app shows the incoming-call
/// notification, and the stored offer is forwarded when the socket
/// connects after the app opens. The caller gets 'signal_ringing'
/// instead of 'signal_offline' and keeps its 30 s timer.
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
      // DIAG (v1.1.32): release-visible — proves a push reached
      // this phone while the app was open.
      print('Buraq: FCM foreground type=$type');
      if (type == 'message') {
        final chatId = data['chat_id'] as String? ?? '';
        if (chatId.isEmpty) return;
        // v1.6.6 (Task 6): the chat is already open on screen —
        // the message is seen at once, so no notification may be
        // posted for it (the socket path plays the tone instead).
        // Without this a push that raced the socket left a stale
        // banner sitting over the open chat.
        if (ChatService.currentOpenChatId == chatId) return;
        // v1.6.20: preview derived app-side when the push has none
        // (a voice message arrived with none); sender never falls
        // back to the app name — a push with no sender gets no
        // local post (the socket path notifies with the real name
        // when the message itself arrives).
        final senderName = NotificationService.pushSenderName(data);
        if (senderName == null) return;
        await NotificationService.instance.showMessage(
          senderName: senderName,
          preview: NotificationService.pushPreview(data),
          chatId: chatId,
        );
      } else if (type == 'call') {
        // PUSH-TO-RING (v1.1.30): the offer has not arrived yet —
        // only ring via the incoming-call notification (payload
        // 'incoming_call:<username>'); the stored offer drives
        // CallScreen when the socket connects. The FCM push is
        // only sent when the peer was offline, so this never
        // doubles the socket-path ring.
        // v1.6.0: the push is ALSO saved as a pending incoming
        // call (caller + server call id + when it arrived) — a
        // tap on this notification, or a cold start while it
        // rings, adopts it into a real ringing call instead of
        // landing on Home with nothing to join. Without this
        // save the offer was only in memory after the socket
        // forwarded it, and a killed app had nothing to join.
        final username =
            data['from_user'] as String? ?? data['from'] as String? ?? '';
        if (username.isEmpty) return;
        unawaited(
          PendingIncomingCall.save(
            callerUsername: username,
            callerName: data['from_name'] as String? ?? username,
            isVideo: data['is_video'] == 'true',
            callId: data['call_id'] as String? ?? '',
          ),
        );
        await NotificationService.instance.showIncomingCall(
          callerName: data['from_name'] as String? ?? username,
          callerUsername: username,
          isVideo: data['is_video'] == 'true',
        );
      } else if (type == 'missed_call') {
        final chatId = data['chat_id'] as String? ?? '';
        if (chatId.isEmpty) return;
        // v1.6.6 (Task 6): same open-chat guard as 'message' —
        // no stale banner over the chat the user is looking at.
        if (ChatService.currentOpenChatId == chatId) return;
        // Premature push (v1.1.35): the server can send this at
        // offer time, while the call is still ringing from this
        // caller — never show a missed notification over the
        // ringing screen. The end paths write the real missed row
        // when the call actually ends unanswered.
        final from =
            data['from_user'] as String? ?? data['from'] as String? ?? '';
        if (from.isNotEmpty &&
            CallService.instance.isRingingIncomingFrom(from)) {
          return;
        }
        // v1.6.20: same app-name rule as 'message' — a missed-call
        // banner is titled with the caller, never 'buraq'. A push
        // with no caller at all gets no local post.
        final missedSender = NotificationService.pushSenderName(data);
        if (missedSender == null) return;
        await NotificationService.instance.showMessage(
          senderName: missedSender,
          preview:
              'Missed ${data['is_video'] == 'true' ? 'video' : 'voice'} call',
          chatId: chatId,
        );
      }
    } catch (_) {}
  }

  /// `'message:<chat_id>'` — the payload string main.dart routes.
  /// A call push routes as `'incoming_call:<username>'` instead
  /// (its chat_id is `live-<caller>`, which is NOT a username).
  /// Null when there is no chat to open (plain tap just opens app).
  /// Public + static (v1.1.35) so main.dart's getInitialMessage
  /// drain uses the exact same mapping as onMessageOpenedApp.
  static String? payloadFor(RemoteMessage message) {
    final data = message.data;
    if (data['type'] == 'call') {
      final username =
          data['from_user'] as String? ?? data['from'] as String? ?? '';
      if (username.isEmpty) return null;
      return 'incoming_call:$username';
    }
    final chatId = data['chat_id'] as String? ?? '';
    if (chatId.isEmpty) return null;
    return 'message:$chatId';
  }

  String? _payloadFor(RemoteMessage message) => payloadFor(message);

  /// Send this device's FCM token to the server (POST
  /// /users/me/fcm-token). Only when logged in; first registration
  /// needs one app open after login. Never throws.
  /// VISIBLE OUTCOME (v1.1.35): the old code swallowed every
  /// failure — a token that never reached the server meant
  /// closed-app push silently never worked, with no trace. The
  /// result is now logged (print — release-visible); behaviour
  /// is unchanged.
  Future<void> registerToken() async {
    try {
      final auth = AuthService.instance;
      if (!auth.isLoggedIn || auth.token == null) return;
      final fcmToken = await FirebaseMessaging.instance.getToken();
      if (fcmToken == null || fcmToken.isEmpty) {
        print('Buraq: FCM token registration skipped — no token');
        return;
      }
      final ok = await NotificationService.instance.registerFcmToken(
        auth.token!,
        fcmToken,
      );
      if (ok) {
        print('Buraq: FCM token registered on server');
      } else {
        print(
          'Buraq: FCM token NOT registered on server (rejected) — closed-app push will not work',
        );
      }
    } catch (e) {
      print('Buraq: FCM token registration failed: $e');
    }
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
