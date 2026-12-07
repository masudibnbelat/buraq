import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../config/api_config.dart';
import '../models/models.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../widgets/responsive.dart';
import 'black_hole_screen.dart';
import 'chat_screen.dart';

/// Small QR modal (v1.1.23): just the QR code of your invite
/// link (app logo in the centre) + Copy link / Share. No tabs, no
/// Scan, no colour picker, no safety note — the full-screen QR
/// page (qr_page.dart) is gone. Opened from the Settings top-right
/// QR button. Same invite-link content + copy/share actions as the
/// invite sheet below.
Future<void> showQrModal(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (_) => const _QrModal(),
  );
}

class _QrModal extends StatelessWidget {
  const _QrModal();

  String get _inviteLink {
    final me = AuthService.instance.username ?? 'you';
    return '${ApiConfig.baseUrl}/invite/$me';
  }

  Future<void> _copyLink(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: _inviteLink));
    if (!context.mounted) return;
    // v1.6.1: copy feedback is the themed TOP toast.
    showTopToast(context, 'Invite link copied');
  }

  void _shareLink() {
    SharePlus.instance.share(
      ShareParams(text: 'Chat with me on tabut: $_inviteLink'),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ResponsiveCenter(
      maxWidth: 600,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Drag handle.
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            // Close button, top-right.
            Align(
              alignment: Alignment.centerRight,
              child: IconButton(
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close_rounded),
                visualDensity: VisualDensity.compact,
              ),
            ),
            // The QR code, on a white tile so it scans cleanly.
            Center(
              child: Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: QrImageView(
                  data: _inviteLink,
                  version: QrVersions.auto,
                  size: 210,
                  backgroundColor: Colors.white,
                  embeddedImage: const AssetImage('assets/app_logo_qr.png'),
                  embeddedImageStyle: const QrEmbeddedImageStyle(
                    size: Size(48, 48),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            // v2.5.8: the username is back under the QR (it used
            // to show here) — the QR alone does not say whose it is.
            Text(
              '@${AuthService.instance.username ?? 'you'}',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 16),
            // v1.7.0: the shared pill component — Copy neutral,
            // Share primary, equal flex, ~3.3% gap.
            Row(
              children: [
                BuraqPillButton(
                  icon: Icons.copy_rounded,
                  label: 'Copy link',
                  onPressed: () => _copyLink(context),
                  variant: BuraqPillVariant.neutral,
                  expanded: true,
                ),
                SizedBox(width: Responsive.wPct(context, 0.033)),
                BuraqPillButton(
                  icon: Icons.share_rounded,
                  label: 'Share',
                  onPressed: _shareLink,
                  variant: BuraqPillVariant.primary,
                  expanded: true,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Invite sheet (opened from the "+" FAB).
/// NOTE: the web invite page does not exist yet — the link below
/// currently opens the server root. The web frontend will handle
/// /invite/<username> later; the link format is already final.
Future<void> showInviteSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => const InviteSheet(),
  );
}

class InviteSheet extends StatefulWidget {
  const InviteSheet({super.key});

  @override
  State<InviteSheet> createState() => _InviteSheetState();
}

class _InviteSheetState extends State<InviteSheet> {
  final _userCtrl = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _userCtrl.dispose();
    super.dispose();
  }

  String get _inviteLink {
    final me = AuthService.instance.username ?? 'you';
    return '${ApiConfig.baseUrl}/invite/$me';
  }

  Future<void> _inviteByUsername() async {
    final q = _userCtrl.text.trim().toLowerCase();
    final uErr = validateUsername(q);
    setState(() {
      _error = uErr;
      _busy = uErr == null;
    });
    if (uErr != null) return;
    try {
      final exists = await ApiClient().userExists(q);
      if (!mounted) return;
      if (!exists) {
        setState(() => _error = 'No user with this username');
        return;
      }
      final chat = ChatItem(
        id: 'live-$q',
        name: q,
        username: q,
        lastMessage: '',
        time: DateTime.now(),
        avatarColor: Colors.teal,
      );
      // Black Hole (v2.7.2): inviting by username is a route
      // into the chat — a hidden contact goes through the PIN
      // gate before this sheet closes and the chat opens.
      final opened = await openChatWithHiddenGate(
        context,
        chat,
        open: (c) async {
          Navigator.pop(context);
          await Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => ChatScreen(chat: c)),
          );
        },
      );
      if (!opened) {
        if (mounted) setState(() => _busy = false);
        return;
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not reach the server.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Drag handle.
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: scheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 20),
            // Title + subtitle (v1.4.5 redesign).
            const SlideFadeIn(
              delay: Duration.zero,
              child: Text(
                'New chat',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(height: 4),
            SlideFadeIn(
              delay: const Duration(milliseconds: 40),
              child: Text(
                'Share your invite, or start a chat by username',
                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
              ),
            ),
            const SizedBox(height: 20),
            // QR code of your invite link — on a white tile with a
            // soft shadow so it scans cleanly and looks modern.
            SlideFadeIn(
              delay: const Duration(milliseconds: 80),
              child: Center(
                child: Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(24),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 16,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
                  child: QrImageView(
                    data: _inviteLink,
                    version: QrVersions.auto,
                    size: 190,
                    backgroundColor: Colors.white,
                    // v2.5.8: app logo in the centre (white-backed
                    // tile asset, so the black logo reads on the
                    // black modules) — same as the settings QR.
                    embeddedImage: const AssetImage('assets/app_logo_qr.png'),
                    embeddedImageStyle: const QrEmbeddedImageStyle(
                      size: Size(48, 48),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            SlideFadeIn(
              delay: const Duration(milliseconds: 140),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _inviteLink,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                    const SizedBox(width: 8),
                    InkWell(
                      onTap: () {
                        Clipboard.setData(ClipboardData(text: _inviteLink));
                        // v1.6.1: copy feedback is the themed TOP toast.
                        showTopToast(context, 'Invite link copied');
                      },
                      borderRadius: BorderRadius.circular(8),
                      child: Icon(
                        Icons.copy_rounded,
                        size: 20,
                        color: scheme.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 20),
            SlideFadeIn(
              delay: const Duration(milliseconds: 200),
              child: TextField(
                controller: _userCtrl,
                onSubmitted: (_) => _inviteByUsername(),
                decoration: InputDecoration(
                  labelText: 'Invite by username',
                  hintText: 'Username',
                  prefixText: '@',
                  filled: true,
                  fillColor: scheme.surfaceContainerHigh,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide.none,
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 16,
                  ),
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(color: scheme.error)),
            ],
            const SizedBox(height: 12),
            SlideFadeIn(
              delay: const Duration(milliseconds: 260),
              // v1.7.0: shared pill — primary, large, full width,
              // with its built-in busy spinner.
              child: BuraqPillButton(
                label: 'Send request',
                onPressed: _busy ? null : _inviteByUsername,
                variant: BuraqPillVariant.primary,
                fullWidth: true,
                large: true,
                busy: _busy,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
