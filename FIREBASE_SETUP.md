# Buraq — closed-app push (Firebase Cloud Messaging), free setup

## What works WITHOUT this (v1.1.26)

- App open (any screen): message + call arrive live over the WebSocket,
  notification shows for every chat except the one open on screen.
- App backgrounded but alive (in Recents, not swiped away): the socket
  reconnects on resume, stored messages/calls arrive, notifications show.
- App fully closed (swiped away / killed): NO Dart code runs, so nothing
  can notify. Messages and calls are stored on the server and arrive the
  next time the app opens — but there is no notification until then.

## Status: client wired in v1.1.29 — server env vars still needed

- DONE (v1.1.29): `firebase_core` + `firebase_messaging` in pubspec,
  `google-services.json` (project `buraq-69`, package `com.buraq.app`)
  in `android/app/`, Firebase initialised in main.dart with the
  background handler registered before runApp, FCM token sent to the
  server after login and on token refresh, token deleted on logout.
- STILL NEEDED: the server env vars in step 4 below. Until they are
  set, the server only logs "FCM not configured" and a fully-closed
  app still gets no push.
- HONEST LIMIT (even with FCM): a live call to a FULLY-CLOSED app
  still cannot ring — the WebRTC offer needs a live socket, so the
  caller sees the peer offline and the closed phone gets a
  missed-call notification instead. FCM delivers message
  notifications + missed-call notifications to a closed app.

## What this setup adds

True closed-app push: the server sends a Firebase Cloud Messaging (FCM)
push when a message/call finds the peer offline, Android wakes the app,
and the notification appears even if the app was killed. FCM is free
(no card needed) for Buraq's scale.

## Steps (do them in this order)

### 1. Create the free Firebase project (5 minutes, on your PC browser)
1. Go to https://console.firebase.google.com/ and sign in with your
   Google account.
2. "Add project" → name it `buraq` → turn OFF Google Analytics
   (not needed) → Create project. (The user's project ended up
   with id `buraq-69` — that is the FCM_PROJECT_ID to use below.)

### 2. Add the Android app
1. In the Firebase console, "Add app" → Android.
2. Android package name: `com.buraq.app`
   (exactly this — it is the package in android/app/build.gradle.kts;
   do NOT change the package, or the phone treats it as a new app and
   the local inbox/messages are stranded).
3. App nickname: `Buraq`. Register app.
4. Download `google-services.json` and put it in
   `android/app/google-services.json` inside the Buraq project.
   (This file is per-project and secret-ish — do NOT post it publicly.)

### 3. App code — DONE in v1.1.29
1. pubspec.yaml: `firebase_core` + `firebase_messaging` added,
   then `flutter pub get`.
2. `google-services.json` (project `buraq-69`, package
   `com.buraq.app`) is in `android/app/`; the google-services
   Gradle plugin is applied in android/app/build.gradle.kts.
3. main.dart: `await Firebase.initializeApp()` + background
   handler (`FirebaseMessaging.onBackgroundMessage`) before
   runApp. The handler only shows the notification — it does NOT
   save the message; the server's stored envelope delivers the
   message itself on the next socket connect.
4. `lib/services/fcm_service.dart`: foreground pushes show via
   NotificationService, taps route to the chat, the FCM token is
   sent with `NotificationService.registerFcmToken(token, fcmToken)`
   after login and on token refresh, and deleted on logout.

### 4. Server (Render, free) — STILL NEEDED
1. In the Firebase console: Project settings → Service accounts →
   "Generate new private key" → download the JSON. This file is a
   SECRET — never post it publicly or in chat.
2. In Render (buraq-server service) → Environment, add:
   - `FCM_PROJECT_ID` = `buraq-69`
   - `FCM_SERVICE_ACCOUNT_JSON` = the whole service-account JSON,
     pasted as one line.
3. Redeploy the server. The server code already calls
   `try_send_fcm_push` when a message/call finds the peer offline —
   today it only logs "FCM not configured"; with these two env vars
   set, the next server version will actually send the push.

### 5. Test (two phones)
1. Phone A: install the Firebase version (v1.1.29), log in, then SWIPE THE APP
   AWAY (fully closed).
2. Phone B: send a message and place a call to A.
3. A must show the message notification — without opening
   the app first. A live call to the closed app will NOT ring (the
   offer needs a live socket); A gets a missed-call notification
   instead, and the message/call itself arrives when A opens the app.
   If no notification comes at all, check: google-services.json is in
   android/app/, the package name matches exactly, and the two Render
   env vars are set (check the server log for "FCM not configured").

## Honest limits (even with FCM)
- A notification needs internet on the receiving phone — no network,
  no push (the message still waits on the server and arrives on open).
- Silent / Do-Not-Disturb still applies: Android silences the sound
  as the user set it; Buraq never overrides DND.
- FCM is a Google service: it needs a Google account and the Play
  services on the phone (standard on realme / most Android phones).
