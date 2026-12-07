// Location: lib/services/notification_service.dart
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;

import '../config/api_config.dart';
import '../theme/app_theme.dart';
import '../models/models.dart';
import 'black_hole_service.dart';

/// Local notifications for messages + incoming calls.
///
/// SOUND / DND — DELIBERATELY NOT OVERRIDDEN: both channels use the
/// system default sound and importance only. When the phone is on
/// Silent, Vibration or Do-Not-Disturb, Android itself silences or
/// hides these notifications — the app never forces sound, vibration
/// or a bypass. Volume keys and DND keep working exactly as the user
/// set them. (Full-screen incoming-call UI is still shown because
/// Android treats an incoming call as an interruption the user asked
/// for by enabling calls — it still obeys DND's "calls from anyone /
/// starred contacts" rule via the channel, not by the app.)
///
/// HONEST LIMIT — CLOSED APP: when the app is fully closed (swiped
/// away / killed), no Dart code runs, so no local notification can
/// fire. True closed-app push needs Firebase Cloud Messaging, wired
/// in v1.1.29 (client side):
///   1. DONE — free Firebase project buraq-69, Android app
///      com.buraq.app, google-services.json in android/app/.
///   2. DONE — `firebase_core` + `firebase_messaging` in pubspec,
///      Firebase initialised in main.dart, background handler
///      registered before runApp.
///   3. DONE — main.dart passes the FCM token to [registerFcmToken]
///      below (via FcmService, after login + on token refresh).
///   4. SERVER SIDE (separate work) — the server stores the token
///      (POST /users/me/fcm-token) and sends via FCM when a
///      message/call finds the peer offline. It needs
///      FCM_PROJECT_ID=buraq-69 + FCM_SERVICE_ACCOUNT_JSON set as
///      Render env vars; until then try_send_fcm_push only logs
///      "FCM not configured" and a message/call to a fully-closed
///      app will NOT notify — it is delivered the next time the
///      app opens. That is stated here so nobody ships this
///      believing push "just works" before the server env vars
///      are set.
///
/// HONEST LIMIT — LIVE CALL TO A FULLY-CLOSED APP (v1.1.30,
/// server 0.6.0): push-to-ring. When an offer finds the peer
/// offline, the server stores the pending call and sends an FCM
/// push (type 'call'); main.dart's background handler shows this
/// same full-screen incoming-call notification from its own plugin
/// instance, and the stored offer is forwarded when the socket
/// connects after the app opens. _callDetails needs no change for
/// the background isolate: it is a const (max importance,
/// full-screen intent, ongoing) and the handler builds the
/// identical details itself.
///
/// What DOES work now: app in foreground or background (not killed)
/// — incoming messages notify fast, and an incoming call shows a
/// full-screen incoming UI + a persistent, ongoing notification
/// that cannot be swiped away until the call is answered, declined
/// or times out (30 s, CallService).
class NotificationService {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  /// v1.4.14: the channel id is `buraq_messages_v2`, NOT the old
  /// `buraq_messages`. Root cause of the silent messages: Android
  /// FREEZES a notification channel's sound/importance the first
  /// time it is created — later app updates can never change it.
  /// The old channel was created by an early build, so whatever
  /// sound (or silence) it was born with is what the phone still
  /// plays, no matter what the code says now. A new channel id
  /// creates a FRESH channel with the system default sound, i.e.
  /// the tone the user selected in the phone's own settings.
  /// The old channel stays in the system settings (harmless, and
  /// deleting channels needs the plugin's delete API — not worth
  /// the churn). The calls channel is unchanged: its sound is a
  /// one-shot notification sound and the real incoming ringtone is
  /// the native looped player in CallService.
  static const _messagesChannelId = 'buraq_messages_v2';
  static const _callsChannelId = 'buraq_calls';

  /// Channel ids, public so the FCM background handler in main.dart
  /// (a separate isolate with no access to the singleton) shows on
  /// the exact same channels as the foreground path.
  static const messageChannelId = _messagesChannelId;
  static const callChannelId = _callsChannelId;
  static const _messageNotificationId = 1001;
  static const _callNotificationId = 1002;

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  bool _ready = false;

  /// Make sure the plugin is initialised before showing anything.
  /// init() used to run unawaited from main(), so an early message
  /// or call could hit showMessage/showIncomingCall while _ready
  /// was still false and be silently dropped. Retry briefly
  /// (up to ~2s) instead of returning silently.
  Future<bool> _ensureReady() async {
    for (var i = 0; i < 4; i++) {
      if (_ready) return true;
      try {
        await init();
      } catch (_) {}
      if (_ready) return true;
      await Future.delayed(const Duration(milliseconds: 500));
    }
    return _ready;
  }

  /// True while the app is in the foreground. main.dart sets this
  /// from didChangeAppLifecycleState (see the coordinator patch in
  /// the Phase 1 report). Home only shows a message notification
  /// when this is false — no buzz while the user is already looking
  /// at the chat.
  static bool isAppInForeground = true;

  /// Tapped notification payloads (`incoming_call:<username>` /
  /// `message:<chatId>`). main.dart sets this so a tap on a
  /// backgrounded call notification opens the call screen.
  /// Null = no handler wired yet (tap just opens the app).
  void Function(String payload)? onNotificationTap;

  /// Notification ACTION taps (v1.6.0, item 9): the green Answer /
  /// red Decline buttons on the incoming-call notification.
  /// main.dart sets this to handleCallNotificationAction.
  /// `actionId` is 'answer_call' or 'decline_call' (see
  /// [callActions]); `payload` is the same
  /// `incoming_call:<username>` string a body tap carries.
  void Function(String actionId, String payload)? onCallAction;

  /// Answer / Decline actions on the incoming-call notification
  /// (v1.6.0, item 9 — the clarification: the closed-app call
  /// MUST have a green RECEIVE/Answer button and a red
  /// DECLINE/Cancel button, same pair as CallScreen's green
  /// Receive / red Decline, not a bare notification with only a
  /// tap). `showsUserInterface: true` on both: tapping an action
  /// launches the app into the main isolate, where
  /// [onCallAction] fires with the action id — without it the
  /// tap would go to the background isolate, which has no
  /// socket / call state and could do nothing with it.
  /// Answer does NOT cancel the notification (`cancelNotification:
  /// false`): the ringing notification stays up while the call
  /// screen waits for the forwarded offer, and is cancelled by
  /// accept / decline / timeout through [cancelCall] like every
  /// other end path. Decline cancels it at once. The colours are
  /// Colors.green / Colors.red as raw values (this file does not
  /// import material): green = answer, red = decline.
  static const callActions = <AndroidNotificationAction>[
    AndroidNotificationAction(
      'answer_call',
      'Answer',
      titleColor: AppColors.answerGreen,
      showsUserInterface: true,
      cancelNotification: false,
    ),
    AndroidNotificationAction(
      'decline_call',
      'Decline',
      titleColor: AppColors.declineRed,
      showsUserInterface: true,
      cancelNotification: true,
    ),
  ];

  /// init() only initialises the plugin — it never asks for
  /// permissions. The permission dialogs live in [requestPermissions],
  /// called once after the first frame (fire-and-forget from main),
  /// so app startup never waits on a dialog.
  Future<void> init() async {
    if (_ready || kIsWeb) return;
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const settings = InitializationSettings(android: androidInit);
    try {
      // flutter_local_notifications 22+: all positional params became
      // named — initialize(settings: ...), show(id:/title:/body:/
      // notificationDetails:/payload:), cancel(id: ...).
      await _plugin.initialize(
        settings: settings,
        onDidReceiveNotificationResponse: (response) {
          final payload = response.payload;
          if (payload != null && payload.isNotEmpty) {
            // v1.6.0: an action tap (Answer / Decline on the
            // incoming-call notification) carries its action id —
            // route it to onCallAction, not to the plain body-tap
            // handler, or Answer and Decline would be
            // indistinguishable from a tap on the notification.
            final actionId = response.actionId;
            if (actionId != null && actionId.isNotEmpty) {
              onCallAction?.call(actionId, payload);
              return;
            }
            onNotificationTap?.call(payload);
          }
        },
      );
      _ready = true;
    } catch (_) {
      _ready = false;
    }
  }

  /// Ask for notification + full-screen-intent permission once.
  /// Fire-and-forget: never awaited before the first frame. v1.1.26:
  /// this used to return silently when init() had not finished
  /// yet (`if (!_ready) return`) — main() calls init() unawaited
  /// and this post-frame, so the race skipped the permission
  /// dialog entirely on Android 13+ and no notification ever
  /// appeared. Now it waits for init (up to ~2s) first.
  ///
  /// v1.6.0: [includeFullScreenIntent] is false on every launch
  /// after the one-time prompt (main.dart): on Android 14+ the
  /// plugin OPENS the system full-screen-intent settings page
  /// whenever the permission is not granted, so re-requesting it
  /// on every cold start used to yank the user to Settings on
  /// every launch. The one-time dialog in main.dart is the only
  /// place that asks for it now; later launches only ask for the
  /// notification permission.
  Future<void> requestPermissions({bool includeFullScreenIntent = true}) async {
    if (kIsWeb) return;
    if (!await _ensureReady()) return;
    // Android 13+: ask once.
    try {
      await _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestNotificationsPermission();
    } catch (_) {}
    if (!includeFullScreenIntent) return;
    // Android 14+: full-screen intent needs its own permission.
    // If denied, the call still shows as a high-priority heads-up
    // notification instead of full-screen.
    try {
      await _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestFullScreenIntentPermission();
    } catch (_) {}
  }

  /// The notification (if any) that launched the app from fully
  /// closed (v1.6.0, item 9). The plugin's callback does not
  /// reliably fire for a launch tap, so main.dart drains this
  /// after init: it carries the same payload as a live tap, PLUS
  /// the action id when the user tapped Answer / Decline instead
  /// of the notification body. Null when the app was not launched
  /// by a notification.
  Future<NotificationResponse?> getLaunchNotificationResponse() async {
    if (kIsWeb) return null;
    if (!await _ensureReady()) return null;
    try {
      final details = await _plugin.getNotificationAppLaunchDetails();
      if (details?.didNotificationLaunchApp != true) return null;
      return details?.notificationResponse;
    } catch (_) {
      return null;
    }
  }

  /// Stable id per chat (v1.6.6), so a message in one chat never
  /// overwrites another chat's notification (the old single id
  /// 1001 did). Within one app run the same chat reuses its id, so
  /// a new message from the same person updates that notification.
  /// The hash is FNV-1a over the chat id's code units — the SAME
  /// number on every launch. The old `chatId.hashCode` is only
  /// promised stable within one run, so a notification posted in
  /// one run could not be cancelled in the next: cancelMessage()
  /// computed a different id and cancelled nothing, leaving the
  /// banner in the shade after the message was seen. NOTE: ids
  /// change once vs. builds ≤1.6.5 — a notification already
  /// sitting in the shade at update time keeps its old id and is
  /// cleared only when the user taps or dismisses it.
  static int messageIdForChat(String chatId) {
    var hash = 0x811c9dc5;
    for (final unit in chatId.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return 2000 + (hash % 10000);
  }

  // Notification icons (like WhatsApp/Messenger): the status-bar
  // small icon is the white new-logo mark on transparency
  // (res/drawable-*/ic_notification.png, v1.6.20 — Android renders
  // small icons from the alpha channel, so a white-on-transparent
  // mark is correct and a black-on-white square would be wrong),
  // and the notification row shows the full app icon as the large
  // icon (res/drawable-xxxhdpi/ic_app_logo.png).
  AndroidNotificationDetails get _messageDetails =>
      const AndroidNotificationDetails(
        _messagesChannelId,
        'Messages',
        channelDescription: 'New chat messages',
        importance: Importance.high,
        priority: Priority.high,
        icon: 'ic_notification',
        largeIcon: DrawableResourceAndroidBitmap('ic_app_logo'),
        // No custom sound / vibration pattern: the system default
        // applies, so Silent / Vibration / DND are respected.
        category: AndroidNotificationCategory.message,
        visibility: NotificationVisibility.private,
      );

  AndroidNotificationDetails get _callDetails =>
      const AndroidNotificationDetails(
        _callsChannelId,
        'Incoming calls',
        channelDescription: 'Incoming voice and video calls',
        importance: Importance.max,
        priority: Priority.max,
        icon: 'ic_notification',
        largeIcon: DrawableResourceAndroidBitmap('ic_app_logo'),
        // Ongoing + full-screen: cannot be swiped away, opens the
        // incoming-call UI even from the lock screen / background.
        // Sound still follows the system (no custom sound set).
        // v1.6.0: green Answer / red Decline actions (callActions)
        // — the closed-app call has the same pair as CallScreen,
        // not just a tap.
        ongoing: true,
        fullScreenIntent: true,
        actions: callActions,
        category: AndroidNotificationCategory.call,
        visibility: NotificationVisibility.public,
      );

  /// The phone's selected message/notification tone, played once
  /// (v1.4.14). Used when a message arrives while its chat is
  /// OPEN — no notification is shown then, so the channel sound
  /// never fires and the arrival was silent. The sound comes from
  /// the device (RingtoneManager TYPE_NOTIFICATION via MainActivity's
  /// "burak/ringtone" channel), never a hard-coded asset, and it
  /// plays on the notification stream, so Silent mode stays silent
  /// and the volume follows the phone. Best-effort: a failure just
  /// means no tone, never a crash.
  static const _ringtoneChannel = MethodChannel('burak/ringtone');

  Future<void> playMessageTone() async {
    if (kIsWeb) return;
    try {
      await _ringtoneChannel.invokeMethod<bool>('playNotificationSound');
    } catch (_) {}
  }

  /// Push preview, derived app-side (v1.6.20): the server's FCM data
  /// has no preview for some kinds (a voice message arrived with
  /// none, so the foreground/background handlers fell back to the
  /// generic "New message" — and the voice message never got a
  /// sender-named notification at all). The preview field wins when
  /// present; otherwise the text, otherwise the same kind label the
  /// inbox and the reply quote use (previewLabelFor: "🎤 Voice
  /// message", "📷 Photo", ...). The server is NOT changed.
  static String pushPreview(Map<String, dynamic> data) {
    final preview = data['preview'] as String?;
    if (preview != null && preview.trim().isNotEmpty) return preview;
    final text = data['text'] as String?;
    if (text != null && text.trim().isNotEmpty) return text;
    final kind =
        data['media_kind'] as String? ??
        data['kind'] as String? ??
        data['message_kind'] as String? ??
        data['mediaKind'] as String?;
    return previewLabelFor('', kind);
  }

  /// Push sender name, or null when the push carries none (v1.6.20):
  /// the old 'buraq' fallback posted a notification titled with the
  /// APP name, which is exactly the "app nijei sms dilo naki?"
  /// complaint. Callers skip the local post when this is null (the
  /// FCM system knock already exists for that push) instead of
  /// inventing a sender.
  static String? pushSenderName(Map<String, dynamic> data) {
    final name =
        data['from_name'] as String? ??
        data['from_user'] as String? ??
        data['from'] as String?;
    if (name == null || name.trim().isEmpty) return null;
    return name;
  }

  /// Cancel stray app-name notifications (v1.6.20): the live server
  /// sends FCM pushes with a `notification` payload whose body is
  /// the generic "New message" (title defaults to the app label
  /// "Buraq"), so the SYSTEM shows a "Buraq / New message"
  /// notification alongside the app's own sender-named one — and
  /// for a notification-only push (the voice message) the system
  /// one is the ONLY notification. The app never posted it, so
  /// cancelMessage()'s per-chat id never touches it and it sits in
  /// the shade forever, even after the chat is read and replied to.
  /// This sweeps the shade for that exact fingerprint (app-name
  /// title + "New message" body) and cancels those by id+tag — no
  /// legitimate notification matches it after this version, since
  /// every local notification is sender-named. Safe to call from
  /// any isolate: pass the local plugin when the singleton's is
  /// not initialised (the FCM background handler).
  static Future<void> cancelStaleGenericNotifications([
    FlutterLocalNotificationsPlugin? plugin,
  ]) async {
    final p = plugin ?? instance._plugin;
    try {
      final active = await p.getActiveNotifications();
      for (final n in active) {
        final title = n.title ?? '';
        final body = n.body ?? '';
        // v1.7.0: the app is now Tabut, but old pushes in flight
        // (and the old server) still carry the 'Buraq' title —
        // match both, or a stray old notification is never
        // cleared.
        if ((title == 'Buraq' ||
                title == 'buraq' ||
                title == 'Tabut' ||
                title == 'tabut') &&
            body == 'New message') {
          final id = n.id;
          if (id != null) {
            try {
              await p.cancel(id: id, tag: n.tag);
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  /// Fast background message notification. Shows the sender + a
  /// short preview (never the full E2EE payload — the preview is
  /// what the app already displays in the chat list). Each chat
  /// gets its own notification id (see [messageIdForChat]).
  /// Failures are logged, never swallowed: a dropped notification
  /// used to be invisible in every log (v1.1.30 — the "no banner
  /// on Home" report had no trace of why).
  Future<void> showMessage({
    required String senderName,
    required String preview,
    required String chatId,
  }) async {
    // Black Hole (v2.7.2): a hidden chat shows NOWHERE — no
    // banner, no sender name, no preview on the lock screen.
    // This is the single choke point for every message
    // notification (socket path, FCM foreground, FCM missed
    // call), so all three are covered at once. A prefs read
    // that fails (e.g. the background isolate) falls through
    // to the old behaviour instead of dropping a real message.
    try {
      if (await BlackHoleService.isChatHidden(chatId)) return;
    } catch (_) {}
    if (!await _ensureReady()) {
      print('Buraq: message notification dropped — plugin not ready');
      return;
    }
    try {
      await _plugin.show(
        id: messageIdForChat(chatId),
        title: senderName,
        body: preview,
        notificationDetails: NotificationDetails(android: _messageDetails),
        payload: 'message:$chatId',
      );
      // v1.6.20: the same push may also have raised the FCM system
      // "Buraq / New message" notification — clear it now that the
      // real sender-named one is up, so one message never shows two.
      unawaited(cancelStaleGenericNotifications());
    } catch (e) {
      print('Buraq: showMessage failed: $e');
    }
  }

  /// Incoming call: persistent full-screen notification. Stays up
  /// until [cancelCall] is called (accept / decline / timeout /
  /// hangup) — it does not disappear on its own.
  Future<void> showIncomingCall({
    required String callerName,
    required String callerUsername,
    required bool isVideo,
  }) async {
    if (!await _ensureReady()) {
      print('Buraq: incoming-call notification dropped — plugin not ready');
      return;
    }
    try {
      await _plugin.show(
        id: _callNotificationId,
        title: 'Incoming ${isVideo ? 'video' : 'voice'} call',
        body: '$callerName is calling…',
        notificationDetails: NotificationDetails(android: _callDetails),
        payload: 'incoming_call:$callerUsername',
      );
    } catch (e) {
      print('Buraq: showIncomingCall failed: $e');
    }
  }

  Future<void> cancelCall() async {
    if (!await _ensureReady()) return;
    try {
      await _plugin.cancel(id: _callNotificationId);
    } catch (_) {}
  }

  /// Cancel one chat's message notification (or, with no chat id,
  /// the legacy single id — kept for callers that predate per-chat
  /// ids). This is the "seen" path (v1.6.6): ChatScreen calls it
  /// on open and main.dart calls it on a notification tap, so the
  /// banner leaves the shade as soon as the message is seen. It
  /// waits for init like showMessage does — the old `if (!_ready)
  /// return` dropped the cancel whenever it raced init, which was
  /// exactly the cold-start tap case.
  Future<void> cancelMessage([String? chatId]) async {
    if (!await _ensureReady()) return;
    try {
      await _plugin.cancel(
        id: chatId == null ? _messageNotificationId : messageIdForChat(chatId),
      );
    } catch (_) {}
    // v1.6.20: opening/reading the chat must also clear the FCM
    // system "Buraq / New message" stray for this chat's messages —
    // the per-chat cancel above never touched it, which is why it
    // survived a read + reply. The sweep only matches the generic
    // fingerprint, so other chats' sender-named notifications stay.
    unawaited(cancelStaleGenericNotifications());
  }

  Future<void> cancelAll() async {
    if (!_ready) return;
    try {
      await _plugin.cancelAll();
    } catch (_) {}
  }

  /// The OS-level notification switch, via MainActivity's
  /// "burak/notifications" channel (v1.1.30). False when the user
  /// turned Buraq's notifications off in Settings (Android 12) or
  /// denied the runtime permission (Android 13+) — either way the
  /// system drops every banner silently and the plugin cannot tell
  /// us. Fail-open (true) on web / channel errors: never block
  /// messaging on a check that could not run.
  static const _notificationsChannel = MethodChannel('burak/notifications');

  Future<bool> areNotificationsEnabled() async {
    if (kIsWeb) return true;
    try {
      final enabled = await _notificationsChannel.invokeMethod<bool>(
        'areNotificationsEnabled',
      );
      return enabled ?? true;
    } catch (_) {
      return true;
    }
  }

  /// Open this app's notification settings page, so the user can
  /// turn notifications back on in one tap. Best-effort.
  Future<void> openNotificationSettings() async {
    if (kIsWeb) return;
    try {
      await _notificationsChannel.invokeMethod<bool>(
        'openNotificationSettings',
      );
    } catch (_) {}
  }

  /// Register this device's FCM token with the server so it can push
  /// to a closed app (see the honest-limit note at the top of this
  /// file). The token itself comes from `firebase_messaging` in
  /// main.dart — this file deliberately does NOT import Firebase,
  /// so local notifications keep working before Firebase is set up.
  /// A 404 means the server deploy predates the /users/me/fcm-token
  /// route (delivery.rs patch) — harmless, token is just not stored.
  Future<bool> registerFcmToken(String token, String fcmToken) async {
    if (fcmToken.isEmpty) return false;
    try {
      final res = await http
          .post(
            Uri.parse('${ApiConfig.baseUrl}/users/me/fcm-token'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode({'fcm_token': fcmToken}),
          )
          .timeout(const Duration(seconds: 15));
      return res.statusCode >= 200 && res.statusCode < 300;
    } catch (_) {
      return false;
    }
  }
}
