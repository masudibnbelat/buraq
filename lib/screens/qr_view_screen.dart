import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

/// Parse a scanned Buraq QR / invite code. Returns the username, or
/// null when the text is not a Buraq code.
///
/// Accepted forms:
///   * `buraq://user/<username>` — what the QR encodes now (the
///     resolvable in-app identifier).
///   * `https://<host>/invite/<username>` — the OLD QR payload,
///     kept for backwards compatibility with codes already shared;
///     the server has no /invite route, so this form only identifies
///     the username — the app must still confirm the account with
///     GET /users/:username/profile before opening the chat.
///
/// There is NO QR scanner in the app yet — when one is added, it
/// must call this, then `ApiClient().getProfile(username)` (404 =
/// no such user, do not open a chat), then open
/// `ProfileScreen(username: username)`.
String? parseBuraqUserLink(String scanned) {
  final text = scanned.trim();
  const scheme = 'buraq://user/';
  if (text.startsWith(scheme)) {
    final name = text.substring(scheme.length).trim().toLowerCase();
    if (name.isNotEmpty) return name;
    return null;
  }
  final invite = RegExp(r'/invite/([A-Za-z0-9._-]+)/?$').firstMatch(text);
  if (invite != null) return invite.group(1)!.toLowerCase();
  return null;
}

/// Full-screen QR view for MY invite code. The QR is the real
/// QrImageView of `buraq://user/<username>` — scanning it identifies
/// the user (see [parseBuraqUserLink]); it used to encode an https
/// invite URL, but the server has no /invite route, so that QR led
/// nowhere. Copy and Share both really work.
class QrViewScreen extends StatelessWidget {
  const QrViewScreen({super.key, required this.username});
  final String username;

  String get _qrData => 'buraq://user/$username';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('My QR code')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: QrImageView(
                  data: _qrData,
                  version: QrVersions.auto,
                  size: 240,
                  backgroundColor: Colors.white,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                '@$username',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 4),
              Text(
                _qrData,
                style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: _qrData));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Invite code copied')),
                      );
                    },
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: const Text('Copy link'),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton.icon(
                    onPressed: () => SharePlus.instance.share(
                      ShareParams(text: 'Chat with me on burak: $_qrData'),
                    ),
                    icon: const Icon(Icons.share_rounded, size: 18),
                    label: const Text('Share'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
