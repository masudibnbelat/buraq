import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:livekit_client/livekit_client.dart' hide Priority;
import 'package:shared_preferences/shared_preferences.dart';

import 'models/models.dart';
import 'screens/app_lock_screen.dart';
import 'screens/black_hole_screen.dart';
import 'screens/calls_screen.dart';
import 'screens/chat_screen.dart';
import 'screens/profile_screen.dart';
import 'screens/welcome_screen.dart';
import 'screens/home_screen.dart';
import 'services/api_client.dart';
import 'services/app_lock_service.dart';
import 'services/auth_service.dart';
import 'services/battery_optimization_service.dart';
import 'services/call_service.dart';
import 'services/chat_service.dart';
import 'services/deep_link_service.dart';
import 'services/fcm_service.dart';
import 'services/friend_requests.dart';
import 'services/notification_service.dart';
import 'services/pending_incoming_call.dart';
import 'services/photo_key_service.dart';
import 'services/screen_wake_service.dart';
import 'services/share_service.dart';
import 'theme/app_theme.dart';
import 'widgets/pill_button.dart';

/// Navigator key for the whole app — notification taps are handled
/// here (main.dart), not in a screen, so a tap can open a chat or
/// the call screen even from a cold start.
final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

// Placeholder app identity — finalise in Phase 0 before release:
// display name "Tabut" (renamed v1.7.0 — was "Buraq"),
// package com.buraq.app (unchanged: renaming it would make
// the update install as a new app and wipe chats/login).
// See README.md.
//
// Live API: https://tabut.onrender.com (see
// lib/config/api_config.dart). Login state is the real server token
// (shared_preferences).
//
// SECURITY — NEVER AUTO-CREATE AN ACCOUNT:
// There is NO auto-register / anonymous / guest flow anywhere in this
// app, and there must never be one. First launch with no saved token
// MUST show Welcome -> Register / Login, and the app stays there
// until a real person registers or logs in. A saved login is kept
// (token in shared_preferences) so reopening the app opens the same
// account — that is a saved login, NOT an automatic account.
//
// STARTUP (v1.1.11): the first frame must never wait on disk, network
// or a permission dialog. runApp shows a dark branded loading screen
// immediately; the fast SharedPreferences inits (Auth / AppLock /
// theme) run concurrently and then swap in the real app.
// NotificationService.init() is deliberately NOT awaited here — the
// plugin call used to block the first real frame. It runs unawaited
// after the real app mounts; a cold-start notification tap is still
// never dropped (pending queue below + post-frame drain in
// _SignalCloneAppState.initState).
/// FCM background handler (v1.1.29). Runs in a separate isolate
/// when the app is closed or backgrounded, so it cannot use the
/// app's singletons — it builds its own local-notifications plugin
/// on the SAME channel ids as NotificationService.
///
/// Message content is NOT saved here — the server stores an offline
/// envelope and re-delivers it on the next socket connect; the
/// message itself arrives through that envelope when the app opens.
/// FCM here only knocks (shows the notification). Never throws.
/// Sender display name out of an FCM data map (v1.4.23): the
/// server sends `from_user` (FCM rejects the reserved key `from`
/// — every push 400'd on 2026-12-02); `from` is kept as a fallback
/// for pushes already in flight from an older server.
String _fcmSenderName(Map<String, dynamic> data) =>
    data['from_name'] as String? ??
    data['from_user'] as String? ??
    data['from'] as String? ??
    'Tabut';

/// Sender username out of an FCM data map (v1.4.23): same
/// `from_user`-first, `from`-fallback rule as [_fcmSenderName].
String _fcmSenderUsername(Map<String, dynamic> data) =>
    data['from_user'] as String? ?? data['from'] as String? ?? '';

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    await Firebase.initializeApp();
    final data = message.data;
    final type = data['type'] as String? ?? '';
    // DIAG (v1.1.32): release-visible — proves a push woke this
    // phone while the app was closed/backgrounded.
    print('Buraq: FCM background type=$type');
    if (type != 'message' && type != 'missed_call' && type != 'call') return;
    final plugin = FlutterLocalNotificationsPlugin();
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    await plugin.initialize(
      settings: const InitializationSettings(android: androidInit),
    );
    if (type == 'message') {
      final chatId = data['chat_id'] as String? ?? '';
      if (chatId.isEmpty) return;
      // v1.6.20: preview is derived app-side when the push has
      // none (a voice message arrived with no preview, so the old
      // code showed the generic "New message"); the sender comes
      // from pushSenderName — never the app name. When the push
      // carries no sender at all, no local post is possible, so
      // skip it and leave the FCM system knock: it clears when
      // the chat is opened (cancelMessage sweep).
      final sender = NotificationService.pushSenderName(data);
      if (sender == null) return;
      final preview = NotificationService.pushPreview(data);
      await plugin.show(
        id: NotificationService.messageIdForChat(chatId),
        title: sender,
        body: preview,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            NotificationService.messageChannelId,
            'Messages',
            channelDescription: 'New chat messages',
            importance: Importance.high,
            priority: Priority.high,
            icon: 'ic_notification',
            largeIcon: DrawableResourceAndroidBitmap('ic_app_logo'),
            category: AndroidNotificationCategory.message,
            visibility: NotificationVisibility.private,
          ),
        ),
        payload: 'message:$chatId',
      );
      // v1.6.20: the same push may also have raised the FCM system
      // "Buraq / New message" notification — clear it now that the
      // real sender-named one is up (local plugin instance: the
      // singleton is not initialised in this isolate).
      await NotificationService.cancelStaleGenericNotifications(plugin);
    } else if (type == 'call') {
      // PUSH-TO-RING (v1.1.30, server 0.6.0): the offer went to an
      // offline peer, so the server stored the pending call and
      // pushed instead. This notification is what rings the closed
      // app — same call channel + full-screen details as the
      // foreground path, payload 'incoming_call:<username>'. The
      // offer itself is NOT here: it is forwarded when the socket
      // connects after the app opens, and then the existing
      // CallService incoming flow shows CallScreen. Id 1002 is
      // NotificationService's call id, so a later cancelCall()
      // clears exactly this notification.
      final caller = _fcmSenderName(data);
      final username = _fcmSenderUsername(data);
      final isVideo = data['is_video'] == 'true';
      // v1.6.0 (item 9): SAVE the pending call, not just the
      // ring timestamp. The tap / cold-start path adopts this
      // record into a real ringing call; without the save, a
      // killed app had nothing to join — the offer only existed
      // in memory after the socket forwarded it.
      if (username.isNotEmpty) {
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setInt(
            'last_call_push_$username',
            DateTime.now().millisecondsSinceEpoch,
          );
          await PendingIncomingCall.save(
            callerUsername: username,
            callerName: caller,
            isVideo: isVideo,
            callId: data['call_id'] as String? ?? '',
          );
        } catch (_) {}
      }
      await plugin.show(
        id: 1002,
        title: 'Incoming ${isVideo ? 'video' : 'voice'} call',
        body: '$caller is calling…',
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            NotificationService.callChannelId,
            'Incoming calls',
            channelDescription: 'Incoming voice and video calls',
            importance: Importance.max,
            priority: Priority.max,
            icon: 'ic_notification',
            largeIcon: DrawableResourceAndroidBitmap('ic_app_logo'),
            ongoing: true,
            fullScreenIntent: true,
            // v1.6.0 (item 9): green Answer / red Decline actions
            // — same pair as CallScreen, not a bare notification.
            // Both launch the app into the main isolate, where
            // NotificationService routes the action id.
            actions: NotificationService.callActions,
            category: AndroidNotificationCategory.call,
            visibility: NotificationVisibility.public,
          ),
        ),
        payload: username.isEmpty ? null : 'incoming_call:$username',
      );
    } else {
      final chatId = data['chat_id'] as String? ?? '';
      final caller = _fcmSenderName(data);
      final isVideo = data['is_video'] == 'true';
      // Premature missed push? (v1.1.35 — see the 'call' branch
      // above.) A real no-answer miss arrives >= 30 s after the
      // offer, so a missed_call push within 25 s of the call push
      // was sent at offer time and must not show over the ringing
      // screen. Fail OPEN: if the prefs read fails, show it.
      var premature = false;
      try {
        final prefs = await SharedPreferences.getInstance();
        final from = _fcmSenderUsername(data);
        final at = prefs.getInt('last_call_push_$from');
        if (at != null && DateTime.now().millisecondsSinceEpoch - at < 25000) {
          premature = true;
        }
      } catch (_) {}
      if (premature) return;
      await plugin.show(
        // Missed-call notification id — distinct from the per-chat
        // message ids, so it never overwrites a message notification.
        id: 1003,
        title: 'Missed ${isVideo ? 'video' : 'voice'} call',
        body: '$caller — missed ${isVideo ? 'video' : 'voice'} call',
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            NotificationService.messageChannelId,
            'Messages',
            channelDescription: 'New chat messages',
            importance: Importance.high,
            priority: Priority.high,
            icon: 'ic_notification',
            largeIcon: DrawableResourceAndroidBitmap('ic_app_logo'),
            category: AndroidNotificationCategory.message,
            visibility: NotificationVisibility.private,
          ),
        ),
        payload: chatId.isEmpty ? null : 'message:$chatId',
      );
    }
  } catch (_) {}
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // v1.1.29 — Firebase first (local, fast): the background handler
  // MUST be registered before runApp, or a push arriving while the
  // app is closed is dropped instead of waking it.
  try {
    await Firebase.initializeApp();
    FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);
  } catch (_) {
    // Firebase absent (no google-services.json / no Play services):
    // the app still works — socket + local notifications as before.
  }
  // v2.6.8 — LiveKit init now runs after runApp below (see there).
  // v1.6.24: the saved theme loads BEFORE the loading screen, so
  // the splash follows it — dark = dark bg + white logo, light =
  // white bg + black logo. Same store ThemeController.load() uses
  // (prefs key theme_mode_v1); system mode resolves from the
  // platform brightness. _LoadingApp itself still reads nothing —
  // it just gets a plain bool.
  final themeController = ThemeController();
  await themeController.load();
  final loadingIsDark =
      themeController.themeMode == ThemeMode.dark ||
      (themeController.themeMode == ThemeMode.system &&
          WidgetsBinding.instance.platformDispatcher.platformBrightness ==
              Brightness.dark);
  runApp(_LoadingApp(isDark: loadingIsDark));
  // v2.0.7 — LiveKit once at startup, before any share room is
  // opened: it wires the native WebRTC audio session. Calls still
  // use raw flutter_webrtc.
  // v2.6.8 — AFTER runApp, not before it: the init builds the
  // native WebRTC factory (first load of the native library),
  // which used to delay the loading screen itself. It still runs
  // before auth init, so it always finishes long before any share
  // room can start — same ordering guarantee, just off the
  // first-frame path. Without it the first Room.connect pays the
  // setup cost (or fails on some devices), so it stays awaited,
  // never dropped.
  try {
    await LiveKitClient.initialize();
  } catch (_) {
    // A failed init must not block the app — share will report
    // its own error when opened, everything else works.
  }
  await Future.wait([
    AuthService.instance.init(),
    AppLockService.instance.init(),
  ]);
  // v1.1.26 — connect + listen for calls/messages AT APP START,
  // not when Home mounts: Home is not mounted while the app-lock
  // screen shows, and ChatListPage.initState was the only place
  // ensureListening() ran — a call arriving before Home mounted
  // (or while the app was locked) was never heard. The socket is
  // the shared singleton; Home/ChatScreen connect() calls are
  // idempotent no-ops while it is live.
  if (AuthService.instance.isLoggedIn && AuthService.instance.token != null) {
    ChatService.instance.connect(
      AuthService.instance.token!,
      username: AuthService.instance.username ?? '',
    );
    CallService.instance.ensureListening();
    // Photo E2EE (v2.3.0): listen for photo-key requests/replies
    // from app start — a key can arrive while Home is not mounted
    // yet, same reason as the call listener above.
    PhotoKeyService.instance.init();
    // v1.6.0 (item 10) — REJOIN ON COLD START: Home only mounts
    // after the app lock is cleared, so a relaunch after a
    // swipe-away used to wait for Home to try the rejoin — and
    // the window could expire under the lock screen. Start the
    // rejoin here, behind the lock screen if needed; Home's own
    // _maybeRejoinCall no-ops once this one has started
    // (tryRejoin returns false unless status is idle), and pushes
    // CallScreen when the call is live again.
    unawaited(CallService.instance.tryRejoinPersistedCall());
  }
  // v1.1.29 — FCM listeners + first token registration (only sends
  // the token when logged in; unawaited, never blocks startup).
  unawaited(FcmService.instance.init(onNotificationTap: handleNotificationTap));
  runApp(SignalCloneApp(themeController: themeController));
  // Notifications initialise AFTER the real app is up — the plugin
  // call used to block the first real frame. A cold-start tap is
  // still never dropped: the plugin delivers the launch tap when
  // init registers its callback, and handleNotificationTap queues
  // anything that arrives before the Navigator exists.
  unawaited(
    NotificationService.instance.init().then((_) {
      NotificationService.instance.onNotificationTap = handleNotificationTap;
      NotificationService.instance.onCallAction = handleCallNotificationAction;
    }),
  );
}

/// A notification tap that arrived before the real app's Navigator
/// existed (cold start during the loading screen). Drained once the
/// real app mounts — a tap is never silently dropped.
String? _pendingNotificationPayload;

/// The message that launched the app from fully closed (v1.1.35):
/// FirebaseMessaging.getInitialMessage() returns it once. Routed
/// through the same handleNotificationTap as every other tap, so a
/// tapped chat opens and a tapped call rings instead of landing on
/// Home with the payload dropped. Never throws; no message (normal
/// launch) is a silent no-op.
Future<void> _drainInitialMessage() async {
  try {
    final message = await FirebaseMessaging.instance.getInitialMessage();
    if (message == null) return;
    print('Buraq: FCM initial message type=${message.data['type'] ?? ''}');
    // v1.6.0 (item 9): a tap on the FCM system notification
    // (not on the app's own local notification) launches the app
    // WITHOUT the background handler ever running — so the
    // pending call was never saved. Save it here from the
    // message data itself, or the tap below has nothing to adopt.
    if (message.data['type'] == 'call') {
      final username =
          message.data['from_user'] as String? ??
          message.data['from'] as String? ??
          '';
      if (username.isNotEmpty) {
        await PendingIncomingCall.save(
          callerUsername: username,
          callerName: message.data['from_name'] as String? ?? username,
          isVideo: message.data['is_video'] == 'true',
          callId: message.data['call_id'] as String? ?? '',
        );
      }
    }
    final payload = FcmService.payloadFor(message);
    if (payload != null) await handleNotificationTap(payload);
  } catch (e) {
    print('Buraq: FCM initial message handling failed: $e');
  }
}

/// The notification (if any) that launched the app from fully
/// closed, via the local-notifications plugin (v1.6.0, item 9).
/// This is the path a tap on the app's OWN incoming-call
/// notification takes when the app was killed — including taps on
/// its green Answer / red Decline actions, which carry an action
/// id the FCM initial-message path cannot see. Never throws.
/// Dedupe is by CallService's `incoming` claim flag (see
/// [handleNotificationTap]): a tap already handled through
/// [_drainInitialMessage] is a no-op here.
Future<void> _drainLaunchNotification() async {
  try {
    final response = await NotificationService.instance
        .getLaunchNotificationResponse();
    if (response == null) return;
    final payload = response.payload;
    if (payload == null || payload.isEmpty) return;
    final actionId = response.actionId;
    if (actionId != null && actionId.isNotEmpty) {
      await handleCallNotificationAction(actionId, payload);
      return;
    }
    await handleNotificationTap(payload);
  } catch (e) {
    print('Buraq: launch notification handling failed: $e');
  }
}

/// A stored pending incoming call, adopted on a NORMAL launch
/// (v1.6.0, item 9): the push rang while the app was closed and
/// the user opened Buraq from the launcher icon instead of
/// tapping the notification. Without this the ringing call sat
/// on Home with no screen until the socket forwarded the offer.
/// No-op when there is no fresh pending call, when the user is
/// not logged in, or when the call is already ringing on screen.
Future<void> _drainPendingIncomingCall() async {
  try {
    if (!AuthService.instance.isLoggedIn) return;
    final call = CallService.instance;
    if (call.status.value != CallStatus.idle) return;
    // Never adopt over the top of a tap that is already being
    // handled — the tap path below claims `incoming` itself.
    final pending = await PendingIncomingCall.load();
    if (pending == null) return;
    if (pending.callerUsername.isEmpty) return;
    await PendingIncomingCall.clear();
    final adopted = call.adoptPendingIncomingCall(
      callerUsername: pending.callerUsername,
      callerName: pending.callerName,
      isVideo: pending.isVideo,
      receivedAt: pending.receivedAt,
    );
    if (!adopted) return;
    // Claim the screen push (same flag the tap path uses) so a
    // second drain / the resume handler cannot stack a second
    // CallScreen on top of this one.
    call.incoming.value = false;
    navigatorKey.currentState?.push(
      MaterialPageRoute(builder: (_) => const CallScreen()),
    );
  } catch (e) {
    print('Buraq: pending incoming call handling failed: $e');
  }
}

/// A notification ACTION tap: the green Answer / red Decline
/// buttons on the incoming-call notification (v1.6.0, item 9).
/// Answer opens the ringing call screen and answers it (at once
/// when the offer is already here, via auto-answer when it is
/// still on its way); Decline sends the decline signal so the
/// caller hears "declined" instead of ringing for 30 s. A
/// Decline tapped before the offer arrived is queued — the offer
/// handler declines it when it lands. Never throws; anything
/// that is not a live call tap just leaves the user on Home.
Future<void> handleCallNotificationAction(
  String actionId,
  String payload,
) async {
  if (!payload.startsWith('incoming_call:')) return;
  final username = payload.substring('incoming_call:'.length);
  if (username.isEmpty) return;
  final call = CallService.instance;
  if (actionId == 'decline_call') {
    await NotificationService.instance.cancelCall();
    if (call.status.value == CallStatus.incoming &&
        call.peerUsername == username) {
      // declineIncoming writes the callee-side missed row, so
      // the queued copy must say so — otherwise the offer path
      // would write a second row for the same call.
      await PendingIncomingCall.saveQueuedDecline(
        callerUsername: username,
        callId: '',
        rowWritten: true,
      );
      call.declineIncoming();
    } else {
      // No live ringing state (app woken only by the action):
      // queue the decline for the offer handler, and drop the
      // stored pending call — it was just declined.
      await PendingIncomingCall.saveQueuedDecline(
        callerUsername: username,
        callId: '',
        rowWritten: false,
      );
      await PendingIncomingCall.clearIfCaller(username);
    }
    return;
  }
  if (actionId != 'answer_call') return;
  // Green Answer: the user already said "answer". Remember it so
  // the offer handler answers at once when the forwarded offer
  // lands, then open the ringing screen like a body tap. If the
  // offer is already here (live ringing call), answer right now.
  call.requestAutoAnswer(username);
  await handleNotificationTap(payload);
  if (call.status.value == CallStatus.incoming &&
      call.peerUsername == username) {
    unawaited(call.acceptIncoming());
  }
}

/// A notification tap, routed by payload. Top-level (not a State
/// method) so main() can install it before the real app exists.
/// Uses the navigator key so it works from a cold start too. Never
/// crashes: when the thing tapped no longer exists (call already
/// ended, chat unknown) it just leaves the user on Home.
Future<void> handleNotificationTap(String payload) async {
  final nav = navigatorKey.currentState;
  if (nav == null) {
    // Real app not mounted yet — queue it for the first frame.
    _pendingNotificationPayload = payload;
    return;
  }
  if (payload.startsWith('incoming_call:')) {
    final username = payload.substring('incoming_call:'.length);
    final call = CallService.instance;
    // Live call already ringing (the offer arrived before the tap):
    // open its screen. incoming.value is the claim flag — the
    // resume handler and Home use it too, so a double push is
    // impossible.
    if (call.status.value == CallStatus.incoming &&
        call.incoming.value &&
        call.peerUsername == username) {
      call.incoming.value = false;
      nav.push(MaterialPageRoute(builder: (_) => const CallScreen()));
      return;
    }
    // v1.6.0 (item 9): PUSH-TO-RING, ADOPTED. The offer has NOT
    // arrived yet — the tap only woke the app — but the FCM push
    // saved who is calling, so adopt that record into a real
    // ringing call and open CallScreen NOW (green Receive / red
    // Decline, ringing, no-answer timer) instead of landing on
    // Home with nothing to join. The stored offer is forwarded
    // when the socket connects and completes the call; a call
    // that already ended / was answered elsewhere lands on Home
    // either way. Not logged in (stale token): there is no
    // socket to forward the offer, so do not ring either.
    if (AuthService.instance.isLoggedIn) {
      final pending = await PendingIncomingCall.consumeFor(username);
      if (pending != null) {
        final adopted = call.adoptPendingIncomingCall(
          callerUsername: pending.callerUsername,
          callerName: pending.callerName,
          isVideo: pending.isVideo,
          receivedAt: pending.receivedAt,
        );
        if (adopted) {
          call.incoming.value = false;
          nav.push(MaterialPageRoute(builder: (_) => const CallScreen()));
          return;
        }
      }
    }
    // No stored pending call (expired, or the push never saved
    // one): stay on Home and let the offer drive CallScreen
    // (Home / resume handler) when it arrives, as before.
    return;
  }
  if (payload.startsWith('message:')) {
    final chatId = payload.substring('message:'.length);
    // v1.6.6 (Task 6): tapping the notification IS seeing the
    // message — drop this chat's banner from the shade at once,
    // before ChatScreen even mounts (its initState cancels again;
    // cancelling twice is harmless). Other chats untouched.
    unawaited(NotificationService.instance.cancelMessage(chatId));
    final chat = await _chatForNotification(chatId);
    if (chat != null) {
      // v1.7.8: already looking at this chat (e.g. a second tap
      // on the same notification) — pushing a second copy of
      // the same ChatScreen would stack it on itself.
      if (ChatService.currentOpenChatId == chat.id) return;
      // Black Hole (v2.7.2): a notification tap is a route into
      // the chat — a hidden chat goes through the PIN gate
      // instead of opening straight in. (Notifications for
      // hidden chats are no longer posted at all — see
      // NotificationService.showMessage — so this only fires
      // for a banner posted before the chat was hidden.)
      await openChatWithHiddenGate(
        nav.context,
        chat,
        open: (c) async {
          nav.push(MaterialPageRoute(builder: (_) => ChatScreen(chat: c)));
        },
      );
    }
    // Unknown chat: stay on Home.
    return;
  }
}

/// Resolve a notification chat id to a ChatItem, or null when it
/// cannot be resolved (then the tap just opens Home). `chatId` is
/// a username, or `group-<id>` for groups.
///
/// v1.7.8 — THE NOTIFICATION-TAP BUG (user repro 2026-12-04:
/// tapping a message notification only opened Home, never the
/// chat). Every sender of these payloads uses the FULL chat id
/// `live-<username>` — Home's _onIncoming posts
/// 'message:live-asif', the FCM background handler posts
/// 'message:live-asif', and the server's FCM contract is
/// chat_id 'live-<username>' — but this function treated the
/// whole string as a bare username and asked the store
/// isAccepted('live-asif'), which is never true, so it returned
/// null for EVERY 1-1 message tap and the tap fell through to
/// Home. Now the 'live-' prefix is stripped first. And the
/// store check is a guard, not a gate: a notification is itself
/// proof a message exists from this person, so an unknown-to-
/// the-store username still opens its chat instead of dropping
/// the tap (e.g. store not loaded yet on a cold start).
Future<ChatItem?> _chatForNotification(String chatId) async {
  if (chatId.isEmpty) return null;
  if (chatId.startsWith('group-')) {
    final groupId = chatId.substring('group-'.length);
    if (groupId.isEmpty) return null;
    return ChatItem(
      id: chatId,
      name: 'Group',
      username: '',
      lastMessage: '',
      time: DateTime.now(),
      avatarColor: Colors.teal,
      isGroup: true,
      groupId: groupId,
    );
  }
  final username = chatId.startsWith('live-')
      ? chatId.substring('live-'.length)
      : chatId;
  if (username.isEmpty) return null;
  // Warm the store (best-effort) for the avatar/name lookup
  // ChatScreen does on mount — but never let it veto the tap.
  try {
    await FriendRequestStore.instance.load();
  } catch (_) {}
  return ChatItem(
    id: 'live-$username',
    name: username,
    username: username,
    lastMessage: '',
    time: DateTime.now(),
    avatarColor: Colors.teal,
  );
}

/// Handle a pending deep link (v1.8.9 group-invite, v2.0.6 user
/// invite): the browser group-invite page's "Open in Tabut" button
/// (tabut://group-invite/<code>) joins the group and opens its chat;
/// the profile invite page's button (tabut://user/<username>) opens
/// that person's profile (after confirming the account exists).
/// No-ops when there is no link, when it is not a link we know, or
/// when the app is not logged in — the link stays pending in
/// MainActivity for the next check (after login or unlock), so it
/// is never lost. Callers must only call this when the app is
/// unlocked (initState / resume / unlock / login-success below).
Future<void> _handlePendingDeepLink() async {
  final link = await DeepLinkService.pendingLink();
  if (link == null) return;
  // v2.0.6: a user invite link opens the profile.
  final invitedUser = DeepLinkService.userLinkUsername(link);
  if (invitedUser != null) {
    final auth = AuthService.instance;
    if (!auth.isLoggedIn || auth.token == null) return;
    try {
      final exists = await ApiClient().userExists(invitedUser);
      await DeepLinkService.clearPendingLink();
      if (!exists) return;
      navigatorKey.currentState?.push(
        MaterialPageRoute(builder: (_) => ProfileScreen(username: invitedUser)),
      );
    } catch (_) {
      await DeepLinkService.clearPendingLink();
    }
    return;
  }
  final code = DeepLinkService.groupInviteCode(link);
  if (code == null) {
    await DeepLinkService.clearPendingLink();
    return;
  }
  final auth = AuthService.instance;
  if (!auth.isLoggedIn || auth.token == null) return;
  try {
    final group = await ApiClient().joinGroupViaInvite(auth.token!, code);
    final groupId = group['group_id'] as String? ?? '';
    if (groupId.isEmpty) {
      await DeepLinkService.clearPendingLink();
      return;
    }
    await DeepLinkService.clearPendingLink();
    final members = (group['members'] as List? ?? [])
        .map((e) => e.toString())
        .toList();
    final hasPhoto = group['has_photo'] as bool? ?? false;
    final photoVersion = (group['photo_version'] as num?)?.toInt() ?? 0;
    final chat = ChatItem(
      id: 'group-$groupId',
      name: group['name'] as String? ?? 'Group',
      username: '',
      lastMessage: '',
      time: DateTime.now(),
      avatarColor: Colors.teal,
      isGroup: true,
      groupId: groupId,
      members: members,
      avatarUrl: hasPhoto
          ? ApiClient().groupPhotoUrl(groupId, photoVersion)
          : null,
    );
    // Black Hole (v2.7.2): a group invite deep link is a route
    // into that group chat — a hidden group goes through the
    // PIN gate instead of opening straight in.
    final ctx = navigatorKey.currentContext;
    if (ctx != null) {
      await openChatWithHiddenGate(
        ctx,
        chat,
        open: (c) async {
          navigatorKey.currentState?.push(
            MaterialPageRoute(builder: (_) => ChatScreen(chat: c)),
          );
        },
      );
    }
  } on ApiException catch (e) {
    await DeepLinkService.clearPendingLink();
    final ctx = navigatorKey.currentContext;
    if (ctx != null) {
      ScaffoldMessenger.of(
        ctx,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    }
  } catch (_) {
    await DeepLinkService.clearPendingLink();
  }
}

/// The very first frame: branded, not a white void. v1.6.24: it
/// follows the SAVED theme — dark = dark bg + white logo (as
/// before), light = white bg + black logo. The theme is resolved
/// in main() before runApp and passed in as a plain bool, so this
/// widget still reads no AuthService, theme controller, or prefs.
/// The logo fades + scales in gently (500ms ease-out); the
/// spinner stays below it. No tile anywhere — just the bare mark.
class _LoadingApp extends StatelessWidget {
  const _LoadingApp({required this.isDark});

  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Tabut',
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        backgroundColor: isDark ? AppColors.pageDark : Colors.white,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // v1.6.24: bare theme-aware mark (black SVG in light,
              // white SVG in dark) with a fade + gentle scale-in.
              TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 0, end: 1),
                duration: const Duration(milliseconds: 500),
                curve: Curves.easeOutCubic,
                builder: (context, t, child) => Opacity(
                  opacity: t,
                  child: Transform.scale(scale: 0.92 + 0.08 * t, child: child),
                ),
                child: SvgPicture.asset(
                  isDark ? 'assets/app_logo_white.svg' : 'assets/app_logo.svg',
                  width: 96,
                  height: 96,
                ),
              ),
              const SizedBox(height: 28),
              CircularProgressIndicator(
                color: isDark ? AppColors.appBlueDark : AppColors.ownBubble,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class SignalCloneApp extends StatefulWidget {
  const SignalCloneApp({super.key, required this.themeController});
  final ThemeController themeController;

  @override
  State<SignalCloneApp> createState() => _SignalCloneAppState();
}

class _SignalCloneAppState extends State<SignalCloneApp>
    with WidgetsBindingObserver {
  late ThemeController themeController;
  late bool _loggedIn = AuthService.instance.isLoggedIn;

  // App lock: locked on launch AND when the app comes back from the
  // background after the chosen delay — but only for a logged-in
  // user with the lock turned on. The Welcome/Login screen is never
  // locked. The lock screen is always up BEFORE the first frame
  // after returning, so the chat content never flashes.
  late bool _locked = _loggedIn && AppLockService.instance.enabled;

  /// When the app was last backgrounded (null = never / in use).
  DateTime? _backgroundedAt;

  /// v1.6.7: true only when the app was REALLY backgrounded
  /// (paused/hidden). Unlike [_backgroundedAt] this is set even
  /// when the app lock is off, and it is consumed on the next
  /// resume — so a later in-app resume (image picker, permission
  /// dialog, notification tap) never re-triggers the reset.
  bool _wasBackgrounded = false;

  /// One-time prompt guards (v1.6.0): the full-screen-intent
  /// dialog (item 9) and the battery-exemption dialog (item 10)
  /// are each shown at most once ever — a flag in
  /// SharedPreferences, plus an in-memory guard so two triggers
  /// racing on the same launch cannot show the same dialog twice.
  bool _fsiPromptRunning = false;
  bool _batteryPromptScheduled = false;

  @override
  void initState() {
    super.initState();
    themeController = widget.themeController;
    WidgetsBinding.instance.addObserver(this);
    // v1.6.0 (item 10): when the first call connects, ask once
    // for the battery-optimisation exemption — it is what keeps
    // a live call alive on realme/ColorOS after the app is
    // closed. The listener is removed in dispose().
    CallService.instance.status.addListener(_maybePromptBatteryExemption);
    // v1.9.5 — app-wide keep-screen-on: a call ending switches
    // the shared wakelock off (CallService._cleanup/_resetState),
    // so re-assert the foreground rule on every call-status
    // change (see ScreenWakeService.refresh). The app starts in
    // the foreground, so the screen is kept awake from launch.
    CallService.instance.status.addListener(_onCallStatusForWakelock);
    unawaited(ScreenWakeService.instance.setForeground(true));
    // Permissions are asked once, after the first frame, and never
    // awaited — startup never blocks on a dialog. v1.1.26: init()
    // is awaited FIRST so the permission request cannot race ahead
    // of it and silently skip the dialog (see requestPermissions).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(
        NotificationService.instance.init().then(
          (_) => _requestPermissionsWithFsiPrompt(),
        ),
      );
      // A notification tap that launched the app cold was queued
      // while the loading screen was up — handle it now.
      final pending = _pendingNotificationPayload;
      _pendingNotificationPayload = null;
      if (pending != null) unawaited(handleNotificationTap(pending));
      // CLOSED-APP TAP (v1.1.35): a notification tap that launched
      // the app from fully closed arrives as the initial FCM
      // message — without this it opened Buraq and dropped the
      // payload, so the tapped chat/call never opened. Routed
      // through the same handleNotificationTap as every other tap.
      unawaited(_drainInitialMessage());
      // v1.6.0 (item 9): the same tap, via the local-notifications
      // plugin — including Answer / Decline action taps, which
      // the FCM path cannot see. Dedupe is by CallService's
      // `incoming` claim flag, so a tap handled twice still
      // pushes CallScreen only once.
      unawaited(_drainLaunchNotification());
      // v1.6.0 (item 9): opened from the launcher icon while a
      // call was ringing — adopt the stored pending call instead
      // of sitting on Home.
      unawaited(_drainPendingIncomingCall());
      // v1.8.9: opened from a browser group-invite link
      // (tabut://group-invite/<code>) — joins the group and
      // opens its chat. Only when logged in and not locked; the
      // link stays pending otherwise and is picked up after
      // unlock / login.
      if (_loggedIn && !_locked) unawaited(_handlePendingDeepLink());
    });
  }

  /// True when this phone has the Android 14+ full-screen-intent
  /// permission to ask for (v2.6.8, API 34). Fail-open (true) when
  /// the version cannot be read, so the prompt is never silently
  /// skipped on a phone that has the permission; false only on a
  /// known pre-14 Android or a non-Android platform.
  Future<bool> _supportsFullScreenIntentPermission() async {
    try {
      if (!Platform.isAndroid) return false;
      final info = await DeviceInfoPlugin().androidInfo;
      return info.version.sdkInt >= 34;
    } catch (_) {
      return true;
    }
  }

  /// Notification permissions + the one-time full-screen-intent
  /// prompt (v1.6.0, item 9). On Android 14+ a closed-app call
  /// only rings full-screen when the user granted the
  /// full-screen-intent permission; without it the call is a
  /// quiet heads-up banner the user can miss. The prompt explains
  /// that ONCE (SharedPreferences flag) and, on "Open Settings",
  /// calls the normal permission request — which opens the system
  /// full-screen-intent page only when the permission is not
  /// already granted. On later launches the full-screen request
  /// is skipped entirely: re-requesting it would yank the user to
  /// Settings on every cold start.
  Future<void> _requestPermissionsWithFsiPrompt() async {
    if (_fsiPromptRunning) return;
    _fsiPromptRunning = true;
    try {
      if (!_loggedIn) {
        unawaited(
          NotificationService.instance.requestPermissions(
            includeFullScreenIntent: false,
          ),
        );
        return;
      }
      // v2.6.8: the full-screen-intent permission exists only on
      // Android 14+ (API 34) — below that the plugin's request is
      // a no-op and there is no Settings page to open, so showing
      // the "On Android 14 and newer..." dialog would send the
      // user to a dead end ("Open Settings" does nothing). Skip
      // the dialog AND leave the one-time flag unset, so a user
      // who later upgrades to Android 14 still gets asked.
      if (!await _supportsFullScreenIntentPermission()) {
        unawaited(
          NotificationService.instance.requestPermissions(
            includeFullScreenIntent: false,
          ),
        );
        return;
      }
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('fsi_prompt_shown_v1') == true) {
        unawaited(
          NotificationService.instance.requestPermissions(
            includeFullScreenIntent: false,
          ),
        );
        return;
      }
      await prefs.setBool('fsi_prompt_shown_v1', true);
      if (!mounted) {
        unawaited(
          NotificationService.instance.requestPermissions(
            includeFullScreenIntent: false,
          ),
        );
        return;
      }
      final allow = await showDialog<bool>(
        context: context,
        barrierDismissible: true,
        builder: (context) => AlertDialog(
          title: const Text('Calls when the app is closed'),
          content: const Text(
            'On Android 14 and newer, Tabut needs the full-screen permission to ring for incoming calls when the app is fully closed. Without it, a call only shows as a quiet banner you can miss. Open Settings to allow it.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Not now'),
            ),
            // v1.7.0: shared pill — primary (confirm side;
            // "Not now" stays a quiet TextButton).
            BuraqPillButton(
              label: 'Open Settings',
              onPressed: () => Navigator.of(context).pop(true),
              variant: BuraqPillVariant.primary,
            ),
          ],
        ),
      );
      if (allow == true) {
        // Includes the full-screen request: opens the system
        // page when not granted, no-op when already granted.
        unawaited(NotificationService.instance.requestPermissions());
      } else {
        unawaited(
          NotificationService.instance.requestPermissions(
            includeFullScreenIntent: false,
          ),
        );
      }
    } catch (_) {
      // Never block startup on a prompt that could not show.
      unawaited(
        NotificationService.instance.requestPermissions(
          includeFullScreenIntent: false,
        ),
      );
    } finally {
      _fsiPromptRunning = false;
    }
  }

  /// App-wide keep-screen-on (v1.9.5): a call ending switches
  /// the shared wakelock off (CallService._cleanup/_resetState),
  /// so re-assert the foreground rule on every call-status
  /// change — otherwise the screen could time out mid-chat
  /// right after a hangup. The service owns the ordering
  /// (immediate + delayed re-assert); this listener just
  /// triggers it. Removed in dispose().
  void _onCallStatusForWakelock() {
    unawaited(ScreenWakeService.instance.refresh());
  }

  /// Battery-optimisation exemption prompt (v1.6.0, item 10):
  /// fires once, when a call first connects. The foreground
  /// service alone does not survive realme/ColorOS background
  /// kills — the exemption is what lets the call keep going
  /// after the app is swiped away. The dialog opens Android's
  /// own exemption page ("Don't optimise"); "Not now" never
  /// asks again. Never runs when the user is logged out, when
  /// the exemption is already granted, or when the prompt was
  /// already shown once.
  void _maybePromptBatteryExemption() {
    if (CallService.instance.status.value != CallStatus.connected) return;
    if (!_loggedIn) return;
    if (_batteryPromptScheduled) return;
    _batteryPromptScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        if (prefs.getBool('battery_opt_prompt_shown_v1') == true) return;
        await prefs.setBool('battery_opt_prompt_shown_v1', true);
        if (!mounted) return;
        if (await BatteryOptimizationService.instance.isExempt()) return;
        if (!mounted) return;
        final allow = await showDialog<bool>(
          context: context,
          barrierDismissible: true,
          builder: (context) => AlertDialog(
            title: const Text('Keep calls alive when the app is closed'),
            content: const Text(
              'Android can stop Tabut in the background to save battery — on some phones (including realme) that cuts a live call when the app is swiped away. Allow Tabut to run without battery optimisation so your calls keep going.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Not now'),
              ),
              // v1.7.0: shared pill — primary (confirm side;
              // "Not now" stays a quiet TextButton).
              BuraqPillButton(
                label: 'Allow',
                onPressed: () => Navigator.of(context).pop(true),
                variant: BuraqPillVariant.primary,
              ),
            ],
          ),
        );
        if (allow == true) {
          await BatteryOptimizationService.instance.requestExemption();
        }
      } catch (_) {}
    });
  }

  @override
  void dispose() {
    CallService.instance.status.removeListener(_maybePromptBatteryExemption);
    CallService.instance.status.removeListener(_onCallStatusForWakelock);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    NotificationService.isAppInForeground = state == AppLifecycleState.resumed;
    // v1.9.5 — app-wide keep-screen-on: the screen stays awake
    // while Tabut is in the foreground (voice recording,
    // messaging, or just using the app) and the normal timeout
    // returns when it goes to the background. 'inactive' is
    // deliberately NOT here — it also fires for in-app dialogs,
    // the image picker and permission sheets, which are not
    // "leaving the app"; the service itself keeps the wakelock
    // on while a call is live, so backgrounding mid-call does
    // not switch the screen off.
    if (state == AppLifecycleState.resumed) {
      unawaited(ScreenWakeService.instance.setForeground(true));
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      unawaited(ScreenWakeService.instance.setForeground(false));
    }
    // v1.6.7: 'inactive' is deliberately NOT here — it also fires
    // for in-app dialogs, the image picker and permission sheets,
    // which are not "leaving the app".
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _wasBackgrounded = true;
    }
    if (state == AppLifecycleState.resumed) {
      // v1.6.7: ALWAYS land on Chats after leaving the app —
      // wherever the user was (Settings tab, a Request filter, a
      // pushed chat), reopening shows the Chats list, All filter.
      // Cold start already does this (Home mounts at tab 0);
      // this is the warm-resume path. Skipped while a call is
      // live (popping the call screen would kill it) and when
      // the app was never backgrounded at all.
      // v2.5.7: NO LONGER skipped while a share is live. The
      // old guard assumed popping the ShareScreen would kill
      // the share — it does not: the host keeps sharing in the
      // background on the foreground service (ShareScreen's
      // PopScope, v2.0.6 — leaving is the same as pressing
      // back), a viewer leaving ends only their own viewing,
      // and the share is stopped from its notification or
      // re-opened from the Chats menu. So a resume from the
      // share screen lands on Chats, All filter, with the
      // share still running behind it.
      if (_wasBackgrounded && _loggedIn) {
        _wasBackgrounded = false;
        final callStatus = CallService.instance.status.value;
        final inCall =
            callStatus == CallStatus.calling ||
            callStatus == CallStatus.connected ||
            callStatus == CallStatus.incoming;
        if (!inCall) {
          navigatorKey.currentState?.popUntil((r) => r.isFirst);
          HomeScreen.requestResetToChats();
        }
      }
      // v1.4.15: back from PiP dismiss / background with a LIVE
      // call — re-bind the videos (they can come back black after
      // the view was recreated), make sure my camera is still
      // sending, re-arm PiP for the next Home press, and re-anchor
      // the foreground service + persisted session. Never starts a
      // new call, never rings the peer again.
      final liveCall = CallService.instance;
      if (liveCall.status.value == CallStatus.calling ||
          liveCall.status.value == CallStatus.connected) {
        unawaited(liveCall.onAppResumed());
      }
      // The socket may have died while backgrounded (Render sleep,
      // network switch, Doze) — reconnect at once instead of
      // leaving messages queued until the app is killed.
      if (_loggedIn) ChatService.instance.reconnectIfNeeded();
      // A call that arrived while backgrounded is still ringing:
      // show its screen now (the notification tap is the other way
      // in — incoming.value is the claim flag, so only one of the
      // two paths ever pushes).
      final call = CallService.instance;
      if (_loggedIn &&
          call.status.value == CallStatus.incoming &&
          call.incoming.value) {
        call.incoming.value = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          navigatorKey.currentState?.push(
            MaterialPageRoute(builder: (_) => const CallScreen()),
          );
        });
      }
    }
    // v1.4.15: engine detaching under a LIVE call (PiP dismissed /
    // activity destroyed). The engine itself survives (cached
    // engine), but this is the last Dart-side signal before the
    // view goes away — re-anchor the foreground service and
    // re-persist the call so the process and the rejoin path both
    // survive the teardown. Never a hangup.
    if (state == AppLifecycleState.detached) {
      final liveCall = CallService.instance;
      if (liveCall.status.value == CallStatus.calling ||
          liveCall.status.value == CallStatus.connected) {
        unawaited(liveCall.onActivityDetached());
      }
      return;
    }
    if (!_loggedIn || !AppLockService.instance.enabled) return;
    // v1.4.12: NEVER lock over a live call. Locking rebuilds the
    // app home to the lock screen, which drops the CallScreen route
    // — the user came back to a lock screen and a dead call. A call
    // in progress defers the lock until the call ends (the next
    // backgrounding after that locks as normal).
    final callStatus = CallService.instance.status.value;
    if (callStatus == CallStatus.calling ||
        callStatus == CallStatus.connected ||
        callStatus == CallStatus.incoming) {
      return;
    }
    // v1.4.14: NEVER lock over a live SHARE either. Same reason as
    // a call: locking rebuilds the app home to the lock screen,
    // which drops the ShareScreen route — and the share's
    // foreground service is not the thing that dies, the route is.
    // (The share itself keeps running behind the lock screen only
    // if the route survives; dropping it would strand the host
    // with a live share they cannot stop from the app.)
    final shareState = ShareService.instance.state.value;
    if (shareState == ShareState.live || shareState == ShareState.starting) {
      return;
    }
    final delay = AppLockService.instance.lockDelaySeconds;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // Truly backgrounded. NOTE: 'inactive' is deliberately NOT
      // here — it also fires for in-app dialogs, the image picker
      // and permission sheets, which used to lock the app while the
      // user was still inside it.
      _backgroundedAt = DateTime.now();
      if (delay <= 0 && mounted) setState(() => _locked = true);
    } else if (state == AppLifecycleState.resumed) {
      // Decide synchronously, before the next frame is drawn, so no
      // chat content ever flashes before the lock screen.
      final at = _backgroundedAt;
      _backgroundedAt = null;
      if (at != null &&
          delay > 0 &&
          DateTime.now().difference(at).inSeconds >= delay) {
        if (mounted) setState(() => _locked = true);
      }
      // v1.8.9: came back from the browser with a group-invite
      // link — only when logged in and not locked; the link stays
      // pending otherwise and is picked up after unlock.
      if (_loggedIn && !_locked) unawaited(_handlePendingDeepLink());
    }
  }

  Future<void> _logout() async {
    await AuthService.instance.logout();
    if (mounted) {
      setState(() {
        _loggedIn = false;
        _locked = false;
      });
    }
  }

  /// The server says the account behind this token no longer exists
  /// (v1.1.20: DB wiped, token still verifies). Clear ONLY the dead
  /// session — contacts/messages/notes stay (clearSessionOnly) — and
  /// show the register screen. Unlike _logout, this never wipes
  /// local account data.
  Future<void> _handleAccountGone() async {
    await AuthService.instance.clearSessionOnly();
    if (mounted) {
      setState(() {
        _loggedIn = false;
        _locked = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeSettings>(
      valueListenable: themeController,
      builder: (context, settings, _) {
        return MaterialApp(
          title: 'Tabut',
          debugShowCheckedModeBanner: false,
          navigatorKey: navigatorKey,
          navigatorObservers: [routeObserver],
          theme: themeController.lightTheme(),
          darkTheme: themeController.darkTheme(),
          themeMode: themeController.themeMode,
          home: _loggedIn
              ? _locked
                    ? AppLockScreen(
                        mode: AppLockMode.unlock,
                        onSuccess: () {
                          setState(() => _locked = false);
                          // v1.8.9: a group-invite link that arrived
                          // while the app was locked — handle it now
                          // that the app is unlocked.
                          unawaited(_handlePendingDeepLink());
                        },
                      )
                    : HomeScreen(
                        themeController: themeController,
                        onLogout: _logout,
                        onAccountGone: _handleAccountGone,
                      )
              : WelcomeScreen(
                  themeController: themeController,
                  onSignedIn: () {
                    // Just signed in: connect + listen for calls at
                    // once (v1.1.26) — do not wait for Home to mount.
                    final auth = AuthService.instance;
                    if (auth.token != null) {
                      ChatService.instance.connect(
                        auth.token!,
                        username: auth.username ?? '',
                      );
                      CallService.instance.ensureListening();
                      // Photo E2EE (v2.3.0): same — listen for photo
                      // key frames from the moment of sign-in.
                      PhotoKeyService.instance.init();
                      // v1.1.29 — register this device's FCM token
                      // now that there is a session to attach it to.
                      unawaited(FcmService.instance.registerToken());
                    }
                    setState(() {
                      _loggedIn = true;
                      // Just signed in: the lock (if set) applies from
                      // the next backgrounding, not immediately.
                      _locked = false;
                    });
                    // v1.8.9: a group-invite link that arrived while
                    // logged out — handle it now that there is a
                    // session.
                    unawaited(_handlePendingDeepLink());
                    // v1.6.0 (item 9): the full-screen-intent prompt
                    // only runs for logged-in users — offer it now
                    // that there is a session (once ever; the flag
                    // inside guards a second showing).
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      unawaited(_requestPermissionsWithFsiPrompt());
                    });
                  },
                ),
        );
      },
    );
  }
}
