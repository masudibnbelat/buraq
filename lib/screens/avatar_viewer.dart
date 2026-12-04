import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:http/http.dart' as http;

import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';

/// What the viewer reports back to Settings when it closes.
enum AvatarViewerResult {
  /// The photo was deleted on the server.
  deleted,

  /// The server said the account no longer exists (v1.1.20) —
  /// Settings must show the account-gone dialog.
  accountGone,
}

/// Full-screen view of my own profile photo (v1.1.24): tap the
/// avatar in Settings to open it. Pinch to zoom, drag to pan.
/// Save copies the photo into the phone gallery (Gal — same as
/// the media viewer); Delete removes it from the server after a
/// confirm. With no avatar (default letter avatar) both actions
/// are hidden — there is nothing to save or delete.
class AvatarViewerScreen extends StatefulWidget {
  const AvatarViewerScreen({
    super.key,
    required this.displayName,
    required this.imageUrl,
  });
  final String displayName;

  /// Cache-busted avatar URL, or null when there is no photo.
  final String? imageUrl;

  @override
  State<AvatarViewerScreen> createState() => _AvatarViewerScreenState();
}

class _AvatarViewerScreenState extends State<AvatarViewerScreen> {
  bool _busy = false;

  bool get _hasPhoto => widget.imageUrl != null;

  /// Save: the avatar is a network URL, so fetch the bytes first
  /// (http — already a dependency), then save them with
  /// Gal.putImageBytes (gal 2.3.3, verified in the pub cache).
  /// No temp file needed. Same 'Saved to gallery.' snack as the
  /// media viewer.
  Future<void> _save() async {
    final url = widget.imageUrl;
    if (url == null || _busy) return;
    setState(() => _busy = true);
    try {
      final res = await http.get(Uri.parse(url));
      if (res.statusCode != 200) {
        throw 'Could not download photo (${res.statusCode}).';
      }
      await Gal.putImageBytes(res.bodyBytes, name: 'tabut-avatar');
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Saved to gallery.')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not save: $e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Delete: confirm first, then DELETE /users/me/avatar. The
  /// result goes back to Settings (AvatarViewerResult), which
  /// owns the local state + the account-gone dialog — this screen
  /// never pretends a rejected delete worked (v1.1.20).
  Future<void> _delete() async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove profile photo?'),
        content: const Text('Your profile photo will be removed for everyone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          // v1.7.0: shared pill — danger (confirm side;
          // Cancel stays a quiet TextButton). Was scheme.error
          // bright red; the pill's dark red matches Delete.
          BuraqPillButton(
            label: 'Remove',
            onPressed: () => Navigator.pop(ctx, true),
            variant: BuraqPillVariant.danger,
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final token = AuthService.instance.token;
    if (token == null) return;
    setState(() => _busy = true);
    try {
      await ApiClient().deleteAvatar(token);
      if (mounted) Navigator.pop(context, AvatarViewerResult.deleted);
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.isAccountGone) {
        Navigator.pop(context, AvatarViewerResult.accountGone);
      } else {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.message)));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final url = widget.imageUrl;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(widget.displayName),
        actions: [
          if (_hasPhoto)
            IconButton(
              icon: const Icon(Icons.download_rounded),
              tooltip: 'Save',
              onPressed: _busy ? null : _save,
            ),
          if (_hasPhoto)
            IconButton(
              icon: const Icon(Icons.delete_rounded),
              tooltip: 'Delete',
              onPressed: _busy ? null : _delete,
            ),
        ],
      ),
      body: Center(
        child: InteractiveViewer(
          child: url != null
              ? Image.network(
                  url,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) => const Text(
                    'Photo is gone.',
                    style: TextStyle(color: Colors.white),
                  ),
                )
              : UserAvatar(
                  name: widget.displayName,
                  color: Theme.of(context).colorScheme.primary,
                  radius: 96,
                ),
        ),
      ),
    );
  }
}
