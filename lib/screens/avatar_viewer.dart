import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:gal/gal.dart';
import 'package:http/http.dart' as http;

import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/builtin_avatar.dart';
import '../services/e2ee_service.dart';
import '../services/photo_image.dart';
import '../theme/app_theme.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';

/// What the viewer reports back to Settings when it closes.
enum AvatarViewerResult {
  /// The photo was deleted on the server.
  deleted,

  /// The server said the account no longer exists (v1.1.20) —
  /// Settings must show the account-gone dialog.
  accountGone,
}

/// Full-screen profile photo viewer (v1.1.24, generalised v1.9.4):
/// tap any profile picture — own profile, a visitor's profile,
/// a chat header DP, a group info DP, a member modal DP — to open
/// it full screen. Pinch to zoom, drag to pan. Back (top-left
/// arrow) closes it; Save (top-right download icon) copies the
/// photo into the phone gallery (Gal — same as the media viewer).
///
/// Delete is only for MY OWN photo (Settings passes it through
/// the constructor, which keeps the legacy default
/// [canDelete] = true). Every other caller opens the viewer
/// through [openProfilePhotoViewer], which defaults
/// [canDelete] to false — nobody can delete someone else's
/// photo from here.
///
/// With no photo set (v1.9.3) the assigned built-in illustration
/// shows full screen instead, and Save saves the rendered PNG —
/// there is always something to save, so the Save button is
/// never hidden any more. A set photo still wins everywhere.
class AvatarViewerScreen extends StatefulWidget {
  const AvatarViewerScreen({
    super.key,
    required this.displayName,
    required this.imageUrl,
    this.imageFile,
    this.avatarKey,
    this.canDelete = true,
  });
  final String displayName;

  /// Cache-busted avatar URL, or null when there is no photo.
  final String? imageUrl;

  /// Photo file saved on this phone (AvatarCache). Wins over
  /// [imageUrl] when set — the offline path, same priority as
  /// UserAvatar.
  final File? imageFile;

  /// Stable id for the deterministic illustration fallback
  /// (the username / group id). Defaults to [displayName]
  /// when the caller has no id at hand.
  final String? avatarKey;

  /// Show the Delete action (own photo only). Settings relies
  /// on the default true; [openProfilePhotoViewer] passes
  /// false.
  final bool canDelete;

  @override
  State<AvatarViewerScreen> createState() => _AvatarViewerScreenState();
}

class _AvatarViewerScreenState extends State<AvatarViewerScreen> {
  bool _busy = false;

  bool get _hasPhoto => widget.imageFile != null || widget.imageUrl != null;

  /// Save: a local file saves directly (Gal.putImage); a network
  /// URL is fetched first (http — already a dependency), then
  /// saved with Gal.putImageBytes (gal 2.3.3, verified in the
  /// pub cache) — the same path as the media viewer. No photo:
  /// the assigned built-in illustration is rendered to PNG
  /// (renderBuiltinAvatarPng) and that is saved instead.
  /// Same 'Saved to gallery.' snack as the media viewer.
  Future<void> _save() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      if (widget.imageFile != null) {
        await Gal.putImage(widget.imageFile!.path);
      } else if (widget.imageUrl != null) {
        final res = await http.get(Uri.parse(widget.imageUrl!));
        if (res.statusCode != 200) {
          throw 'Could not download photo (${res.statusCode}).';
        }
        var bytes = res.bodyBytes;
        // Photo E2EE (v2.3.0): never save ciphertext to the
        // gallery — decrypt first; without the key, saving fails
        // honestly instead of storing an unreadable file.
        if (E2eeService.isEncryptedPhoto(bytes)) {
          final key = await PhotoNetworkImage.keyForUrl(widget.imageUrl!);
          if (key == null) throw 'Photo key not available yet.';
          bytes = Uint8List.fromList(
            await E2eeService.decryptPhotoBytes(bytes, key),
          );
        }
        await Gal.putImageBytes(bytes, name: 'tabut-avatar');
      } else {
        final png = await renderBuiltinAvatarPng(
          builtinAvatarAssetFor(widget.avatarKey ?? widget.displayName),
        );
        if (png == null) throw 'Could not load illustration.';
        await Gal.putImageBytes(png, name: 'tabut-avatar');
      }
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
    if (!widget.canDelete || !_hasPhoto || _busy) return;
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
    return Scaffold(
      // Near-black in both themes — a photo viewer is dark,
      // like the media viewer (theme colour, not a hardcoded
      // black literal).
      backgroundColor: AppColors.surfaceDarkLowest,
      appBar: AppBar(
        backgroundColor: AppColors.surfaceDarkLowest,
        foregroundColor: AppColors.textLight,
        title: Text(widget.displayName),
        actions: [
          // Save is always shown now: a photo saves as-is, a
          // built-in illustration saves as a rendered PNG.
          IconButton(
            icon: const Icon(Icons.download_rounded),
            tooltip: 'Save',
            onPressed: _busy ? null : _save,
          ),
          if (widget.canDelete && _hasPhoto)
            IconButton(
              icon: const Icon(Icons.delete_rounded),
              tooltip: 'Delete',
              onPressed: _busy ? null : _delete,
            ),
        ],
      ),
      body: Center(child: InteractiveViewer(child: _photoWidget(context))),
    );
  }

  Widget _photoWidget(BuildContext context) {
    final file = widget.imageFile;
    if (file != null) {
      return Image.file(
        file,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => const Text(
          'Photo is gone.',
          style: TextStyle(color: AppColors.textLight),
        ),
      );
    }
    final url = widget.imageUrl;
    if (url != null) {
      // Photo E2EE (v2.3.0): the provider decrypts an encrypted
      // photo before decoding it; plaintext photos load as before.
      return Image(
        image: PhotoNetworkImage(url),
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => const Text(
          'Photo is gone.',
          style: TextStyle(color: AppColors.textLight),
        ),
      );
    }
    // No photo: the assigned built-in illustration, big —
    // 80% of the screen width, square (the SVG carries its
    // own pastel circle).
    final side = Responsive.wPct(context, 0.8);
    return SvgPicture.asset(
      builtinAvatarAssetFor(widget.avatarKey ?? widget.displayName),
      width: side,
      height: side,
      fit: BoxFit.contain,
    );
  }
}

/// Open any profile / group photo full screen (v1.9.4): Back +
/// Save, pinch to zoom. The photo source follows UserAvatar's
/// priority — saved file first, then the network URL, then the
/// assigned built-in illustration (via [avatarKey]).
/// Delete is off here — only Settings (own photo) shows it.
Future<AvatarViewerResult?> openProfilePhotoViewer(
  BuildContext context, {
  required String displayName,
  String? imageUrl,
  File? imageFile,
  String? avatarKey,
}) {
  return Navigator.push<AvatarViewerResult>(
    context,
    MaterialPageRoute(
      builder: (_) => AvatarViewerScreen(
        displayName: displayName,
        imageUrl: imageUrl,
        imageFile: imageFile,
        avatarKey: avatarKey,
        canDelete: false,
      ),
    ),
  );
}
