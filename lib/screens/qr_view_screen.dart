import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../config/api_config.dart';

import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';

/// Parse a scanned Tabut QR / invite code. Returns the username, or
/// null when the text is not a Tabut code.
///
/// Accepted forms:
///   * `https://<host>/invite/<username>` — the canonical invite
///     link (v2.0.6): what every QR now encodes, and what the
///     server serves as a real invite page (server 1.1.1).
///   * `tabut://user/<username>` — the deep-link form the invite
///     page's "Open in Tabut" button uses.
///   * `buraq://user/<username>` — old QR payloads, still accepted.
///
/// The QR scanner (v1.4.12, QrScanScreen) calls this, then
/// `ApiClient().userExists(username)` (false = no such user, do not
/// open a chat), then opens `ProfileScreen(username: username)`.
/// Home search calls it too, so a pasted invite link opens the
/// profile instead of failing username validation.
String? parseBuraqUserLink(String scanned) {
  final text = scanned.trim();
  for (final scheme in ['tabut://user/', 'buraq://user/']) {
    if (text.startsWith(scheme)) {
      final name = text.substring(scheme.length).trim().toLowerCase();
      if (name.isNotEmpty) return name;
      return null;
    }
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
/// QrImageView of the https invite link (v2.0.6, server 1.1.1 serves
/// a real invite page there) — scanning it identifies the user
/// (see [parseBuraqUserLink]). Copy and Share both really work.
class QrViewScreen extends StatelessWidget {
  const QrViewScreen({super.key, required this.username});
  final String username;

  String get _qrData => '${ApiConfig.baseUrl}/invite/$username';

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
                  // v2.5.8: app logo in the centre (white-backed
                  // tile asset, so the black logo reads on the
                  // black modules) — same as the other QRs.
                  embeddedImage: const AssetImage('assets/app_logo_qr.png'),
                  embeddedImageStyle: const QrEmbeddedImageStyle(
                    size: Size(48, 48),
                  ),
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
