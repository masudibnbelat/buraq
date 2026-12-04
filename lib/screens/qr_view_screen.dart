import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';

/// Parse a scanned Tabut QR / invite code. Returns the username, or
/// null when the text is not a Tabut code. (The payload scheme
/// stays `buraq://user/<username>` — technical, not user-visible.)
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
/// The QR scanner (v1.4.12, QrScanScreen) calls this, then
/// `ApiClient().userExists(username)` (false = no such user, do not
/// open a chat), then opens `ProfileScreen(username: username)`.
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

/// Parse a scanned Tabut GROUP invite code. Returns the invite
/// code, or null when the text is not a group invite. (The
/// payload scheme stays `buraq://group-invite/<code>` — technical,
/// not user-visible.)
///
/// Accepted forms:
///   * `buraq://group-invite/<code>` — what group QR codes encode
///     now (the resolvable in-app identifier, same scheme as users).
///   * `https://<host>/invite-group/<code>` — the shared invite
///     link (the server serves a join page at that URL).
///
/// The QR scanner (QrScanScreen) calls this first, then joins the
/// group through POST /group-invite/:code/join and opens the group
/// chat. An unknown code shows a plain message instead of opening
/// a dead chat.
String? parseGroupInviteLink(String scanned) {
  final text = scanned.trim();
  const scheme = 'buraq://group-invite/';
  if (text.startsWith(scheme)) {
    final code = text.substring(scheme.length).trim();
    if (code.isNotEmpty) return code;
    return null;
  }
  final invite = RegExp(r'/invite-group/([A-Za-z0-9]+)/?$').firstMatch(text);
  if (invite != null) return invite.group(1);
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
              // v1.7.0: shared pills — Copy neutral, Share primary.
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  BuraqPillButton(
                    icon: Icons.copy_rounded,
                    label: 'Copy link',
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: _qrData));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Invite code copied')),
                      );
                    },
                    variant: BuraqPillVariant.neutral,
                  ),
                  SizedBox(width: Responsive.wPct(context, 0.033)),
                  BuraqPillButton(
                    icon: Icons.share_rounded,
                    label: 'Share',
                    onPressed: () => SharePlus.instance.share(
                      ShareParams(text: 'Chat with me on Tabut: $_qrData'),
                    ),
                    variant: BuraqPillVariant.primary,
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
