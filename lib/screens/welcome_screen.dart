import 'package:flutter/material.dart';
import '../theme/app_theme.dart';
import '../widgets/responsive.dart';
import 'auth_screen.dart';

/// Welcome — just the logo, "Welcome to the burak", one short
/// description and a Lets Go button. No feature cards any more
/// (removed v1.0.3, user order).
class WelcomeScreen extends StatelessWidget {
  const WelcomeScreen({
    super.key,
    required this.themeController,
    required this.onSignedIn,
  });
  final ThemeController themeController;
  final VoidCallback onSignedIn;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final logoSize = Responsive.wPct(context, 0.26).clamp(84.0, 108.0);
    return Scaffold(
      body: SafeArea(
        child: ResponsiveCenter(
          maxWidth: 600,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // Real app icon as the logo (assets/app_logo.png is the
              // black-'b' launcher icon) — no drawn 'b' text any more.
              ClipOval(
                child: Image.asset(
                  'assets/app_logo.png',
                  width: logoSize,
                  height: logoSize,
                  fit: BoxFit.cover,
                ),
              ),
              SizedBox(height: Responsive.hPct(context, 0.03)),
              const Text(
                'Welcome to the burak',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 10),
              Text(
                'Chat, call and share stories with your friends — fast, private and free.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 15, color: scheme.onSurfaceVariant),
              ),
              SizedBox(height: Responsive.hPct(context, 0.05)),
              SizedBox(
                width: double.infinity,
                height: 56,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(28),
                    ),
                  ),
                  onPressed: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => AuthScreen(
                          themeController: themeController,
                          onSignedIn: onSignedIn,
                        ),
                      ),
                    );
                  },
                  child: const Text(
                    'Lets Go',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
