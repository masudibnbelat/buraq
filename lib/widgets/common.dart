import 'dart:io';

import 'package:flutter/material.dart';
import 'responsive.dart';

/// Shared lightweight widgets: avatar, empty state, section title.
/// No package, no heavy animation — plain Material 3.
///
/// Shared avatar: photo when it loads, initial letter otherwise.
///
/// Priority (v1.1.27): saved local file [imageFile] first — that
/// is what makes inbox photos show OFFLINE — then the network
/// [imageUrl], then the initial letter. A failed file falls back
/// to the network URL; a failed network load falls back to the
/// letter, exactly as before.
class UserAvatar extends StatefulWidget {
  const UserAvatar({
    super.key,
    required this.name,
    required this.color,
    this.radius = 24,
    this.online = false,
    this.imageUrl,
    this.imageFile,
  });
  final String name;
  final Color color;
  final double radius;
  final bool online;

  /// Server avatar image URL. When set and it loads, the photo is
  /// shown; when it fails (or is null) the initial letter shows.
  final String? imageUrl;

  /// Photo file saved on this phone (AvatarCache). Wins over
  /// [imageUrl] when set — the offline path.
  final File? imageFile;

  @override
  State<UserAvatar> createState() => _UserAvatarState();
}

class _UserAvatarState extends State<UserAvatar> {
  bool _imageFailed = false;
  bool _fileFailed = false;

  @override
  void didUpdateWidget(UserAvatar old) {
    super.didUpdateWidget(old);
    // A different photo URL gets a fresh load attempt.
    if (old.imageUrl != widget.imageUrl) _imageFailed = false;
    // A different saved file gets a fresh load attempt.
    if (old.imageFile?.path != widget.imageFile?.path) _fileFailed = false;
  }

  @override
  Widget build(BuildContext context) {
    final initial = widget.name.isEmpty ? '?' : widget.name[0].toUpperCase();
    final showFile = widget.imageFile != null && !_fileFailed;
    final showImage = !showFile && widget.imageUrl != null && !_imageFailed;
    final showAnyImage = showFile || showImage;
    return Stack(
      children: [
        CircleAvatar(
          radius: widget.radius,
          // No photo: light purple background + deep purple letter
          // (v1.4.2) — the old solid teal/grey letter tile looked
          // heavy; this reads soft and modern in both themes. A real
          // photo keeps the passed colour behind it as before.
          backgroundColor: showAnyImage
              ? widget.color
              : const Color(0xFFEDE7F6),
          backgroundImage: showFile
              ? FileImage(widget.imageFile!)
              : showImage
              ? NetworkImage(widget.imageUrl!)
              : null,
          onBackgroundImageError: showAnyImage
              ? (_, __) {
                  if (mounted) {
                    setState(() {
                      if (showFile) {
                        _fileFailed = true;
                      } else {
                        _imageFailed = true;
                      }
                    });
                  }
                }
              : null,
          child: showAnyImage
              ? null
              : Text(
                  initial,
                  style: TextStyle(
                    color: const Color(0xFF6D28D9),
                    fontWeight: FontWeight.bold,
                    fontSize: widget.radius * 0.8,
                  ),
                ),
        ),
        if (widget.online)
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                color: Colors.green,
                shape: BoxShape.circle,
                border: Border.all(
                  color: Theme.of(context).scaffoldBackgroundColor,
                  width: 2,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
  });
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
              Icon(
                icon,
                size: 56,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(height: 16),
              Text(
                title,
                style: Theme.of(context).textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                subtitle,
                style: Theme.of(context).textTheme.bodyMedium,
                textAlign: TextAlign.center,
              ),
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
      child: Text(
        text,
        style: TextStyle(
          color: Theme.of(context).colorScheme.primary,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }
}

void showInfoSnack(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
  );
}

Future<void> showInfoDialog(BuildContext context, String title, String body) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('OK'),
        ),
      ],
    ),
  );
}
