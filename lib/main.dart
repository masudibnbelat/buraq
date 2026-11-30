import 'package:flutter/material.dart';
import 'screens/app_lock_screen.dart';
import 'screens/welcome_screen.dart';
import 'screens/home_screen.dart';
import 'services/app_lock_service.dart';
import 'services/auth_service.dart';
import 'services/notification_service.dart';
import 'theme/app_theme.dart';

// Placeholder app identity — finalise in Phase 0 before release:
// display name "burak", package com.example.signalclone.
// See README.md.
//
// Live API: https://buraq-server-dbik.onrender.com (see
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
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await AuthService.instance.init();
  await NotificationService.instance.init();
  await AppLockService.instance.init();
  final themeController = ThemeController();
  await themeController.load();
  runApp(SignalCloneApp(themeController: themeController));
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
  late bool _locked =
      _loggedIn && AppLockService.instance.enabled;

  /// When the app was last backgrounded (null = never / in use).
  DateTime? _backgroundedAt;

  @override
  void initState() {
    super.initState();
    themeController = widget.themeController;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    NotificationService.isAppInForeground =
        state == AppLifecycleState.resumed;
    if (!_loggedIn || !AppLockService.instance.enabled) return;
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
    }
  }

  Future<void> _logout() async {
    await AuthService.instance.logout();
    if (mounted) setState(() {
      _loggedIn = false;
      _locked = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeSettings>(
      valueListenable: themeController,
      builder: (context, settings, _) {
        return MaterialApp(
          title: 'burak',
          debugShowCheckedModeBanner: false,
          theme: themeController.lightTheme(),
          darkTheme: themeController.darkTheme(),
          themeMode: themeController.themeMode,
          home: _loggedIn
              ? _locked
                  ? AppLockScreen(
                      mode: AppLockMode.unlock,
                      onSuccess: () => setState(() => _locked = false),
                    )
                  : HomeScreen(
                      themeController: themeController, onLogout: _logout)
              : WelcomeScreen(
                  themeController: themeController,
                  onSignedIn: () => setState(() {
                    _loggedIn = true;
                    // Just signed in: the lock (if set) applies from
                    // the next backgrounding, not immediately.
                    _locked = false;
                  }),
                ),
        );
      },
    );
  }
}
