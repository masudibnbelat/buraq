# Signal Clone — Flutter Frontend + Live API (v0.2.0)

Free, fast, lightweight Signal alternative — Android app + website
(Flutter Web, runs in the browser). No desktop app. App UI is English
only, as in the plan.

## Live API

Base URL (single place to change it): `lib/config/api_config.dart`

```dart
static const String baseUrl = 'https://buraq-server-dbik.onrender.com';
```

Live server: Axum (Rust) on Render free tier. WebSocket: `wss://buraq-server-dbik.onrender.com/ws?token=...`

**Render sleep warning:** Render free sleeps after ~15 min idle. The
first request after a sleep can take ~50 s to wake the server. The app
uses a 60 s timeout and shows "server waking up…" instead of failing
straight away — just try again after a minute if it times out.

**Change the server for local testing** (edit `baseUrl` in
`lib/config/api_config.dart`):
- Android emulator: `http://10.0.2.2:3000`
- Real phone on the same Wi-Fi: `http://<your-PC-IP>:3000`
- This PC / web: `http://localhost:3000`

### What is now REAL (live server)

- Register / login — `POST /register`, `POST /login`; token persisted
  with shared_preferences (30 days, server-side). Register returns the
  12-word recovery phrase once, shown on the recovery screen.
- Recovery — `POST /recovery/start` (username + DOB = identification
  only) and `POST /recovery/confirm` (12-word phrase = only proof;
  new password works 24h later, server-enforced).
- Username check — `GET /users/:username/exists` and `/public-key`
  (exact username only) on the search screen and the home screen's
  "Live chat" starter.
- Live 1-1 messaging — WebSocket `/ws`: send `{"type":"send",...}`,
  receive `message` frames, `sent`/`queued` acks, `typing`. Incoming
  messages arrive live; offline envelopes are delivered on connect.
- Server health check on the home screen (live / waking up / offline).

### What is still MOCK

- **E2EE — NOT enabled yet.** The envelope is base64(plaintext) until
  the Phase 3 Rust crypto core (X3DH + Double Ratchet) is built. The
  chat screen shows an amber warning: "E2EE not yet enabled —
  messages are relayed, not yet end-to-end encrypted." Do not treat
  live messages as private yet.
- Stories, calls, screen/camera share, drawing, photo editor, voice
  recording, scheduled send (stays pending on this phone), media
  upload/download, app lock, app icon/name change, QR code.
- The chat list's "Demo chats (offline mock)" are local demo data,
  shown when the server is unreachable. Live chats are started from
  the home screen's "Live chat" box or the search screen's live check.

### What is still to come (later phases)

- Phase 2 — Media: real compress + chunked upload, real voice
  recording, real scheduled send (WorkManager + AlarmManager)
- Phase 3 — Real E2EE: Rust crypto core, WebRTC/LiveKit calls,
  screen/camera share over LiveKit (video-only track for camera
  share — no mic, no audio track), smooth-video rules (hardware
  encoding, adaptive bitrate, 480p default / 720p max)
- Phase 4–6 — Stories (24h encrypted blob), group chat, website as a
  linked device (QR, Android is primary), username change, recovery
  with 24-hour delay, custom app lock, themes, performance tests

> **Placeholder identity — finalise in Phase 0 before release:**
> Display name: **Signal Clone** · Package: **com.example.signalclone** ·
> Project name: **signal_clone**. The package name is almost impossible to
> change after release, so pick the real name first, then rename the
> package everywhere (`android/app/build.gradle.kts`,
> `AndroidManifest.xml`, `MainActivity.kt`, `pubspec.yaml`).

## How to run (on your PC)

```bash
cd signal-flutter-frontend
flutter pub get
flutter run            # Android phone / emulator, or Chrome for web
flutter run -d chrome  # website in the browser
```

Builds:

```bash
flutter build apk --split-per-abi   # small APKs, one per CPU type
flutter build web                   # website, serve the build/web folder
flutter analyze                     # static check
flutter test                        # (no tests yet in this frontend build)
```

Requirements: Flutter SDK 3.22+ (Dart 3.4+), Android SDK for the APK,
Chrome for the web build. The live server is already deployed at
https://buraq-server-dbik.onrender.com — no server to run locally.
For local testing, run the Axum server (`cargo run` in
signal-axum-server) and point `lib/config/api_config.dart` at it.

## Screen map

| Screen | File | What works (mock) |
|---|---|---|
| Splash / Welcome + Onboarding | `lib/screens/welcome_screen.dart` | 3 onboarding pages |
| Login / Register | `lib/screens/auth_screen.dart` | Username + password only; username rules 5–32 chars, lowercase/digits/dot/underscore, not starting with a digit. DOB optional, identification only |
| Recovery phrase | `lib/screens/recovery_screen.dart` | 12 words shown + confirm; recovery flow. DOB is NEVER proof — phrase only, 24h delay |
| Chat list / Inbox | `lib/screens/home_screen.dart` | Search, story row, pinned, unread badges, disappearing timer icon |
| Chat | `lib/screens/chat_screen.dart` | Bubbles, reply, react, edit (48h, "Edited"), unsend (24h), delete for me, cancel sending, typing indicator, read receipts, per-chat disappearing time, scheduled messages, screen/camera share entry points |
| Drawing | `lib/screens/drawing_screen.dart` | Blank canvas, pen/brush, eraser, undo/redo, colours, white/black background, text/emoji — send flattens to an image message |
| Photo editor | `lib/screens/photo_editor_screen.dart` | Draw, text, emoji/sticker, crop (Free/1:1/4:5/16:9), rotate, brightness — before sending |
| Voice message | `lib/widgets/voice_recorder.dart` | Hold to record, lock, cancel, waveform, speeds 1x/1.5x/2x |
| Stories | `lib/screens/story_screen.dart` | Viewer + add story, 24h, viewer list (owner only), reply to private chat |
| Find people / Invite | `lib/screens/search_screen.dart` | Exact-username search only, friend requests, message requests, invite link / QR placeholder |
| Calls | `lib/screens/calls_screen.dart` | Call list, audio/video call screen (mock), group up to 8 |
| Settings | `lib/screens/settings_screen.dart` | Theme Light/Dark/AMOLED/System + 8 accents + custom HEX seed, app lock PIN + biometric (mock), app icon + preset app name (Android-only), notification privacy, cache limits |
| Profile | `lib/screens/profile_screen.dart` | Display name, username (30-day change rule), QR, safety number placeholder |

Themes live in `lib/theme/app_theme.dart` (`ThemeController`, a single
`ValueNotifier` — no state-management package). Per-chat accent is in
the chat screen only (`chatScheme`), never sent to the other side.
Mock data lives in `lib/data/mock_data.dart` and `lib/models/models.dart`.

## What is mock vs what comes later

**Still mock in this build:**

- E2EE, stories, calls, screen/camera share, drawing, photo editor,
  voice recording/playback, scheduled messages (they stay "Scheduled"
  — nothing is actually sent later yet), media upload/download
- App lock, biometric, app icon/name change, QR code
- "Demo chats (offline mock)" in the chat list (local demo data)

**Real now (see "Live API" above):** register, login, recovery,
username check, WebSocket live messaging, server health check.

**Still to come (later phases):** Phase 2 media + scheduled send,
Phase 3 real E2EE + calls, Phase 4–6 stories, group chat, linked
device, username change — as listed under "Live API" above.

Zero-cost rule (plan page 10): no paid service anywhere. Where a paid
service would be easy, the free/self-hosted path is coded instead.

## Responsive

Breakpoints (in `lib/widgets/responsive.dart`): phone <600px,
tablet 600–900px, wide web >900px. Targets: 360x640 (small phone),
768x1024 (tablet), 1280x800 (wide web).

What was fixed (layout only — no feature or design change):

- Centred content on wide screens: welcome/auth/recovery 560–600px,
  chat list / settings / search / profile / stories / calls 720px,
  chat messages and input 800px. On phones everything fills the width.
- Chat bubbles capped at 560px (were 75% of the full screen — ~960px
  on a 1280px web window); image/video previews scale with the bubble.
- Chat AppBar: audio-call button moves into the overflow menu below
  400px; leading/avatar shrink. Input row: schedule button hides below
  380px (long-press send still schedules), so attach + field + mic +
  send fit a 360px phone.
- Voice waveform adapts its bar count to the space available; the
  recording bar drops its lock button/timer when narrow.
- Drawing toolbar: colour dots scroll horizontally, Send shrinks to
  fit; brush-size label moved below the slider; background/clear move
  to the overflow menu below 400px. Photo editor preview capped at
  720px, tool buttons scroll horizontally.
- Call controls scroll horizontally (5 buttons), story viewer title
  and profile safety-number chip use ellipsis/scale-down, share-screen
  camera chips wrap, react sheet scrolls horizontally, system-message
  chips wrap inside a capped width.

## Performance budget (plan page 11 — core requirement)

Target: 2–3 GB RAM Android, minSdk 26.

- APK **< 30 MB** target (`--split-per-abi`, `--split-debug-info` on release)
- Cold start **< 2 s** target on a low-end phone
- Idle RAM **< 150 MB** target, chat scroll 60 FPS
- Rules followed here: `ListView.builder` everywhere (lazy lists),
  no heavy packages (Flutter SDK only), no heavy animations, plain
  `StatefulWidget` / `ValueNotifier` state, thumbnail cache limits
  (memory 50 MB / disk 200 MB) in Settings.

## Project structure

```
signal-flutter-frontend/
├── pubspec.yaml            # http + web_socket_channel + shared_preferences
├── lib/
│   ├── main.dart           # MaterialApp, theme wiring, real login gate
│   ├── config/api_config.dart   # baseUrl — change the server here
│   ├── services/
│   │   ├── api_client.dart      # REST: register/login/exists/recovery/health
│   │   ├── auth_service.dart    # token session (shared_preferences)
│   │   └── chat_service.dart    # WebSocket relay client
│   ├── theme/app_theme.dart
│   ├── models/models.dart
│   ├── data/mock_data.dart # offline demo chats only
│   ├── widgets/common.dart
│   ├── widgets/voice_recorder.dart
│   └── screens/            # welcome, auth, recovery, home, chat,
│                           # drawing, photo_editor, share, story,
│                           # search, calls, settings, profile
├── android/                # Android only (minSdk 26)
└── web/                    # Flutter Web
```
