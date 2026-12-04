import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../theme/app_theme.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import 'auth_screen.dart';

/// Welcome — just the logo, "Welcome to Tabut", one short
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
              // New logo (v1.6.14): traced SVG of the user's
              // black 'S' mark, transparent — no background, no
              // oval crop. Black on light theme, white variant
              // on dark theme so it never vanishes.
              SvgPicture.asset(
                Theme.of(context).brightness == Brightness.dark
                    ? 'assets/app_logo_white.svg'
                    : 'assets/app_logo.svg',
                width: logoSize,
                height: logoSize,
              ),
              SizedBox(height: Responsive.hPct(context, 0.03)),
              const Text(
                'Welcome to tabut',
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
              // v1.7.0: shared pill — primary, large, full width.
              BuraqPillButton(
                label: 'Lets Go',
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
                variant: BuraqPillVariant.primary,
                fullWidth: true,
                large: true,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
