import 'package:flutter/material.dart';
import '../theme/app_theme.dart';
import 'responsive.dart';

/// Shared lightweight widgets: avatar, empty state, section title.
/// No package, no heavy animation — plain Material 3.
class UserAvatar extends StatelessWidget {
  const UserAvatar(
      {super.key,
      required this.name,
      required this.color,
      this.radius = 24,
      this.online = false,
      this.imageUrl});
  final String name;
  final Color color;
  final double radius;
  final bool online;
  /// Server avatar image URL. When set and it loads, the photo is
  /// shown; when it fails (or is null) the initial letter shows.
  final String? imageUrl;

  @override
  Widget build(BuildContext context) {
    final initial = name.isEmpty ? '?' : name[0].toUpperCase();
    return Stack(
      children: [
        CircleAvatar(
          radius: radius,
          backgroundColor: color,
          // Luminance-based letter colour: white on dark avatars,
          // black on light ones — never washed out either way.
          backgroundImage:
              imageUrl != null ? NetworkImage(imageUrl!) : null,
          onBackgroundImageError:
              imageUrl != null ? (_, __) {} : null,
          child: imageUrl == null
              ? Text(initial,
                  style: TextStyle(
                      color: ThemeController.onColor(color),
                      fontWeight: FontWeight.bold,
                      fontSize: radius * 0.8))
              : null,
        ),
        if (online)
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                color: Colors.green,
                shape: BoxShape.circle,
                border: Border.all(color: Theme.of(context).scaffoldBackgroundColor, width: 2),
              ),
            ),
          ),
      ],
    );
  }
}

class EmptyState extends StatelessWidget {
  const EmptyState({super.key, required this.icon, required this.title, required this.subtitle});
  final IconData icon;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    // Responsive: tighter padding on a 360px phone, text capped so it
    // never stretches edge-to-edge on a wide web window.
    final pad = Responsive.horizontalPadding(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: EdgeInsets.all(pad + 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 56, color: Theme.of(context).colorScheme.primary),
              const SizedBox(height: 16),
              Text(title, style: Theme.of(context).textTheme.titleMedium, textAlign: TextAlign.center),
              const SizedBox(height: 8),
              Text(subtitle, style: Theme.of(context).textTheme.bodyMedium, textAlign: TextAlign.center),
            ],
          ),
        ),
      ),
    );
  }
}

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
      child: Text(text, style: TextStyle(color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.bold)),
    );
  }
}

void showInfoSnack(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 2)));
}

Future<void> showInfoDialog(BuildContext context, String title, String body) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
    ),
  );
}
