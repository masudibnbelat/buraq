<p align="center">
  <img src="assets/app_logo.svg" width="120" alt="buraq logo">
</p>

<h1 align="center">buraq</h1>

<p align="center">
  <b>Free, fast, lightweight messaging — Android app + website.</b><br>
  No ads. No paid features. English only.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/version-1.4.11-blue" alt="version 1.4.11">
  <img src="https://img.shields.io/badge/flutter-3.50-02569B" alt="Flutter 3.50">
  <img src="https://img.shields.io/badge/android-minSdk%2026-3DDC84" alt="Android minSdk 26">
  <img src="https://img.shields.io/badge/free-forever-brightgreen" alt="Free forever">
</p>

---

## What is buraq

buraq is a free messaging app for Android and the web. Chat one-to-one
or in groups, share photos, videos, voice messages and files, call
with voice or video, post stories, and keep private chats behind a
PIN — all in a small, fast app that runs well on low-end phones.

| | |
|---|---|
| 💬 **Chats** | 1-1 and group chats, friend requests, invite link + QR |
| 📷 **Media** | Photos, videos, voice messages, documents, drawings, photo editor |
| 📞 **Calls** | Voice and video calls, earpiece / speaker / Bluetooth |
| ❤️ **Reactions** | React to any message — both sides see it, with counts |
| ✏️ **Edit & delete** | Edit a sent message, or delete it for everyone |
| ⏳ **Delete message** | Messages that delete themselves after a time you pick |
| 📖 **Stories** | Photo, video and text stories with audience control |
| 🔒 **App lock** | 4-digit PIN lock for the whole app |
| 🙈 **Hidden chats** | Hide a chat — it only shows in the Hidden filter, behind your PIN |
| 📝 **Note to self** | Your private notes, on this phone only |
| 🌗 **Themes** | Light and dark, instant switch |

> End-to-end encryption is on the roadmap and not yet enabled —
> messages are relayed through buraq's own service. Do not treat
> chats as private against the service yet.

---

## Screenshots

| Inbox | Chat | Call | Settings |
|---|---|---|---|
| <img src="docs/images/inbox.png" width="200" alt="Inbox"> | <img src="docs/images/chat.png" width="200" alt="Chat"> | <img src="docs/images/call.png" width="200" alt="Video call"> | <img src="docs/images/settings.png" width="200" alt="Settings"> |

---

## User guide

### Install the app

1. **Get the APK** — download the latest release APK, or install the
   APK file shared with you.
2. **Allow the install** — if Android asks, allow *Install unknown
   apps* for the browser or file manager you downloaded it with,
   then tap **Install**.
3. **Open buraq** — tap the blue **b** icon on your home screen.

### Create your account

1. Tap **Register**.
2. Pick a **username** and a **password** (at least 4 characters
   each). Usernames are lowercase letters, digits, dots and
   underscores.
3. **Save your 12-word recovery phrase** somewhere safe — on paper,
   not in a chat. It is the only way back into your account if you
   forget your password.
4. Tap **Login** with your username and password next time.

> An account that is not used for a month is deleted automatically.

### Start a chat

1. Tap the blue **+** button → **New chat**.
2. Share your invite link or QR code, or search for someone by
   username and tap **Send request**.
3. Your first message is a friend request — the chat starts when
   they accept it or reply to you.

| <img src="docs/images/inbox.png" width="220" alt="Inbox"> |
|---|

### Send messages

- Type and send — or hold the mic button for a voice message.
- Tap **+** to send a photo, video, document or drawing. Photos
  and videos are compressed before sending, and uploads show live
  progress (amount + speed).
- **Long-press a message** to react with an emoji, edit it, delete
  it for everyone, delete it for yourself, or forward it.
- **Swipe a message** to reply to it.
- Tap a PDF or other file to download it, then open it with any
  app on your phone that can read it.

| <img src="docs/images/chat.png" width="220" alt="Chat"> |
|---|

### Voice and video calls

1. Open a chat and tap the **phone** or **video** icon at the top.
2. While it rings you see **Ringing…** and hear the calling sound.
3. During a call you can mute, switch the camera, and pick
   earpiece, speaker or Bluetooth.

| <img src="docs/images/call.png" width="220" alt="Video call"> |
|---|

### Groups and stories

- **New group:** **+** → **New group** — name it, add people by
  username (0 is fine, the group is just you).
- **Story:** tap **Your story** on the inbox, pick a photo, video
  or text, and choose who can see it — Public, Friends or Specific
  contacts.

### App lock and hidden chats

1. Go to **Settings → App lock** and set a 4-digit PIN. From then
   on the app asks for the PIN when it opens.
2. **Hide a chat:** long-press any chat → **Hide chat**. It
   disappears from All, People and Groups.
3. **Open it again:** tap the **Hidden** filter pill. The app lock
   appears — enter your PIN and the Hidden filter opens.
4. **Unhide:** long-press the chat in the Hidden filter →
   **Unhide chat**. It returns to All.
5. **3 wrong PINs** on the Hidden filter close the app. 5 wrong
   PINs on the app lock freeze it for 30 seconds.

### Settings

| <img src="docs/images/settings.png" width="220" alt="Settings"> |
|---|

- **Theme:** light or dark, switches instantly and stays.
- **About:** shows your version and whether an update is available.
- **Contact developer:** email the developer straight from
  Settings.

### If a message is slow

If the app was idle for a while, the first message can take up to
a minute — just try again. Everything else is offline-first:
photos, videos and voice messages you already received stay on
your phone and open without a connection.

---

## Developer guide

### Requirements

- **Flutter 3.50.1** (Dart 3.14) — `flutter --version` to check
- **Android SDK 36** + **JDK 17** for the APK
- **Git**
- Chrome for the web build

### Install and run — step by step

```bash
# 1. Open the project folder
cd buraq

# 2. Install packages
flutter pub get

# 3. Run on a connected phone / emulator
flutter run

# 4. Or run in the browser
flutter run -d chrome

# 5. Static check (must be clean: 0 errors, 0 warnings)
flutter analyze
```

### Build a release

```bash
# Small APKs, one per CPU type, obfuscated
flutter build apk --split-per-abi --obfuscate --split-debug-info=debug-info/

# Website
flutter build web
```

The APKs land in `build/app/outputs/flutter-apk/`.

### Notes for developers

- The app is **English only** — keep every user-facing string in
  English.
- The video compression plugin is **vendored** under
  `plugins/video_compress/` — the published package is abandoned
  and breaks the build. Do not replace it with the store version.
- Release builds use R8 (`minifyEnabled` + `shrinkResources`) and
  split-per-ABI; do not add ABI filters to `build.gradle.kts` —
  that conflicts with the split and fails the build.
- The app name inside the app is lowercase **buraq**.

### Project structure

```
buraq/
├── pubspec.yaml            # version, packages, assets
├── assets/                 # app logo (SVG), ring sounds, stickers
├── docs/images/            # screenshots used by this README
├── plugins/
│   └── video_compress/     # vendored video compression plugin
├── lib/
│   ├── main.dart           # app start, theme wiring, login gate
│   ├── models/models.dart  # ChatMessage, ChatItem, …
│   ├── services/           # login session, chat relay client,
│   │                       # media upload/download, app lock, …
│   ├── theme/app_theme.dart
│   ├── widgets/common.dart # shared avatar, buttons, animations
│   ├── widgets/responsive.dart
│   └── screens/            # welcome, auth, home, chat, calls,
│                           # settings, profile, stories, …
├── android/                # Android only (minSdk 26)
└── web/                    # Flutter Web
```

---

## Free forever

buraq is free — no paid service anywhere in the app. Where a paid
service would be the easy choice, the free path is coded instead.

*Made with Flutter.*
