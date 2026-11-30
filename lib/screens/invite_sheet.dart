import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../config/api_config.dart';
import '../models/models.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import 'chat_screen.dart';

/// Invite sheet (opened from the "+" FAB).
/// NOTE: the web invite page does not exist yet — the link below
/// currently opens the server root. The web frontend will handle
/// /invite/<username> later; the link format is already final.
Future<void> showInviteSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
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
      Navigator.pop(context);
      final chat = ChatItem(
        id: 'live-$q',
        name: q,
        username: q,
        lastMessage: '',
        time: DateTime.now(),
        avatarColor: Colors.teal,
      );
      Navigator.push(context, MaterialPageRoute(builder: (_) => ChatScreen(chat: chat)));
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
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // QR code of your invite link — scan it to open your chat.
            AnimatedSize(
              duration: const Duration(milliseconds: 250),
              child: QrImageView(
                data: _inviteLink,
                version: QrVersions.auto,
                size: 200,
                backgroundColor: Colors.white,
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: Text(_inviteLink, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: _inviteLink));
                    ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Invite link copied')));
                  },
                  icon: const Icon(Icons.copy, size: 16),
                  label: const Text('Copy'),
                ),
              ],
            ),
            const SizedBox(height: 24),
            TextField(
              controller: _userCtrl,
              onSubmitted: (_) => _inviteByUsername(),
              decoration: const InputDecoration(
                labelText: 'Invite by username',
                hintText: 'Username',
                prefixText: '@',
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _busy ? null : _inviteByUsername,
                child: _busy
                    ? const SizedBox(
                        width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('Send request'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
