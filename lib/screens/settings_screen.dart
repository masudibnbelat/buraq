import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:image_picker/image_picker.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/api_client.dart';
import '../services/app_lock_service.dart';
import '../services/app_updater.dart';
import '../services/auth_service.dart';
import '../services/chat_service.dart';
import '../services/media_convert.dart';
import '../theme/app_theme.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';
import 'app_lock_screen.dart';
import 'avatar_viewer.dart';
import 'invite_sheet.dart';
import 'media_gallery_panel.dart';
import 'update_screen.dart';

/// Settings, redesigned: big profile header on top (photo, name,
/// username), then the necessary settings only, each in a card.
/// No descriptions under the rows — titles only. All sizes are %
/// of the screen so the layout never breaks. The QR code button
/// lives in the top corner; the theme is a "Dark mode" card below
/// the profile header (v1.1.23).
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.themeController,
    required this.onLogout,
    required this.onAccountGone,
    this.scrollTopSignal,
  });
  final ThemeController themeController;
  final VoidCallback onLogout;

  /// Called when the server says my account no longer exists
  /// (v1.1.20) — the app clears ONLY the dead session and shows
  /// the register screen. Unlike onLogout this never wipes local
  /// contacts/messages/notes.
  final VoidCallback onAccountGone;

  /// Bumped when the Settings tab is (re-)selected: every bump
  /// smoothly scrolls the list back to the top (v1.4.5).
  final ValueNotifier<int>? scrollTopSignal;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _scroll = ScrollController();

  // App lock: the toggle opens the password flow.
  bool _appLock = AppLockService.instance.enabled;

  // My profile (server): display name everyone sees + avatar.
  String _displayName = '';
  bool _hasAvatar = false;
  bool _uploadingAvatar = false;

  /// About / bio — local-only, SAME storage as the Profile screen
  /// (v1.1.23): prefs key 'profile_bio_v1'. The server profile has
  /// no bio field, so there is no API call for this.
  static const _bioKey = 'profile_bio_v1';
  String _bio = '';

  String get _me => AuthService.instance.username ?? '';

  // Installed version, loaded live (was a stale hardcoded '1.0.2').
  String _appVersion = '…';

  // Update status for the About card (v1.1.22): auto-checked once
  // when Settings opens; tapping the card re-checks, then opens
  // the update sheet with the fresh result.
  UpdateInfo? _updateInfo;
  bool _checkingUpdate = false;

  /// True only when a check actually ran clean, found no newer
  /// version, and the latest version was really seen — never on a
  /// failed check or before the first check.
  bool _updateUpToDate = false;

  @override
  void initState() {
    super.initState();
    _displayName = _me;
    _loadProfile();
    AppUpdater.instance.currentVersion().then((v) {
      if (mounted) setState(() => _appVersion = v);
    });
    _checkUpdateForCard();
    widget.scrollTopSignal?.addListener(_scrollToTop);
  }

  /// Smooth scroll to the top (v1.4.5): fired when the Settings
  /// tab is tapped while the list is scrolled down.
  void _scrollToTop() {
    if (!_scroll.hasClients) return;
    _scroll.animateTo(
      0,
      duration: const Duration(milliseconds: 400),
      curve: Curves.easeOut,
    );
  }

  /// One auto-check for the About card (v1.1.22): runs once per
  /// Settings open, never on rebuild. The redirect path is
  /// quota-free, so this costs GitHub nothing in the common case.
  Future<void> _checkUpdateForCard() async {
    if (_checkingUpdate) return;
    setState(() => _checkingUpdate = true);
    final info = await AppUpdater.instance.checkForUpdate();
    if (!mounted) return;
    setState(() {
      _checkingUpdate = false;
      _updateInfo = info;
      _updateUpToDate =
          info == null &&
          AppUpdater.instance.lastCheckError == null &&
          AppUpdater.instance.lastKnownLatestVersion != null;
    });
  }

  /// Developer contact (v1.4.5): opens the mail app addressed to
  /// the developer; falls back to a snackbar when no mail app can
  /// handle it.
  Future<void> _contactDeveloper() async {
    final uri = Uri(scheme: 'mailto', path: 'masudibnbelat@gmail.com');
    if (!await launchUrl(uri)) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not open the mail app')),
      );
    }
  }

  /// Tap the About card: re-check, then open the update dialog
  /// ONLY when an update is actually available (v1.1.25). When up
  /// to date — or the check failed — no dialog opens; the card
  /// itself already shows "Latest version" / "Couldn't check".
  Future<void> _openUpdateSheet() async {
    await _checkUpdateForCard();
    if (!mounted) return;
    if (_updateInfo == null) return;
    showUpdateDialog(context, knownUpdate: _updateInfo);
  }

  Future<void> _loadProfile() async {
    if (_me.isEmpty) return;
    // Local fallback first (works offline), then the server truth.
    final prefs = await SharedPreferences.getInstance();
    final local = prefs.getString('display_name_v1');
    if (local != null && local.isNotEmpty && mounted) {
      setState(() => _displayName = local);
    }
    final savedBio = prefs.getString(_bioKey);
    if (savedBio != null && mounted) setState(() => _bio = savedBio);
    try {
      final profile = await ApiClient().getProfile(_me);
      if (!mounted) return;
      setState(() {
        final name = profile['display_name'] as String?;
        if (name != null && name.isNotEmpty) _displayName = name;
        _hasAvatar = profile['has_avatar'] as bool? ?? false;
      });
    } on ApiException catch (e) {
      // The server says this username does not exist any more
      // (v1.1.20: DB wiped, token still verifies) — say so honestly
      // and send the user to register, instead of silently showing
      // the local profile. Other failures (offline, waking up) keep
      // the local values as before.
      if (e.isAccountGone && mounted) await _handleAccountGone();
    } catch (_) {
      // Offline or server without profiles yet — keep local values.
    }
  }

  /// The account behind this login no longer exists on the server
  /// (v1.1.20) — e.g. a Render redeploy wiped the DB before the
  /// backup env vars were set. Show a plain, non-dismissible
  /// message and, on "Register again", clear ONLY the dead session
  /// (clearSessionOnly — contacts/messages/notes stay) and go to
  /// the register screen via widget.onAccountGone. Never show a
  /// success message for a call the server rejected.
  Future<void> _handleAccountGone() async {
    if (!mounted) return;
    final go = await showGeneralDialog<bool>(
      context: context,
      barrierDismissible: false,
      barrierLabel: 'Account not found',
      barrierColor: Colors.black54,
      transitionDuration: const Duration(milliseconds: 280),
      pageBuilder: (ctx, _, __) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text('Account not found'),
        content: const Text(
          'Your account no longer exists on the server. '
          'Please register again.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Register again'),
          ),
        ],
      ),
      transitionBuilder: (ctx, animation, _, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutBack,
        );
        return ScaleTransition(
          scale: Tween<double>(begin: 0.85, end: 1.0).animate(curved),
          child: FadeTransition(opacity: animation, child: child),
        );
      },
    );
    if (go == true) {
      await AuthService.instance.clearSessionOnly();
      widget.onAccountGone();
    }
  }

  /// Profile-photo gallery (v1.6.6): the inbox gallery panel in
  /// single-pick mode — a taller sheet (3/4 of the screen; the
  /// chat uses 1/3) with the Recents grid and an album switcher.
  /// Tapping a photo pops the sheet with that asset; dismissing
  /// the sheet returns null and nothing changes. No Photos
  /// permission: the panel itself shows "Allow Photos access in
  /// Settings to pick a photo." — the same graceful case as the
  /// inbox picker, no crash and no dead end.
  Future<AssetEntity?> _pickAvatarFromGallery() {
    return showModalBottomSheet<AssetEntity?>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SizedBox(
        height: MediaQuery.of(context).size.height * 0.75,
        child: MediaGalleryPanel(
          type: RequestType.image,
          singleSelect: true,
          onPickSingle: (entity) => Navigator.pop(ctx, entity),
        ),
      ),
    );
  }

  /// One big tile for the avatar picker sheet — the New chat
  /// sheet tile (home_screen _newSheetTile): tinted rounded icon
  /// tile, title + subtitle, chevron. % sizes with the same caps.
  Widget _avatarSheetTile(
    BuildContext ctx, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(ctx).colorScheme;
    final tileSize = math.min(Responsive.wPct(ctx, 0.13), 52.0);
    return PressScale(
      child: Material(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: Responsive.wPct(ctx, 0.04),
              vertical: Responsive.hPct(ctx, 0.018),
            ),
            child: Row(
              children: [
                Container(
                  width: tileSize,
                  height: tileSize,
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(
                    icon,
                    size: math.min(Responsive.wPct(ctx, 0.067), 26.0),
                    color: scheme.onPrimaryContainer,
                  ),
                ),
                SizedBox(width: Responsive.wPct(ctx, 0.035)),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: math.min(
                            Responsive.wPct(ctx, 0.045),
                            17.0,
                          ),
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: math.min(
                            Responsive.wPct(ctx, 0.036),
                            14.0,
                          ),
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: math.min(Responsive.wPct(ctx, 0.06), 24.0),
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Change the profile photo: pick, resize to 512 px + WebP,
  /// then upload to the server. Permanent — everyone sees it.
  /// Max 512 KB (server limit). WebP first since v1.6.5
  /// (server 0.6.15 accepts WebP avatars); an old server
  /// (0.6.14) 400s the WebP, and then the upload is retried
  /// automatically as JPEG — so the photo uploads against BOTH
  /// server versions and the user never sees a failure just
  /// because the server is not deployed yet. Any decodable
  /// photo works now — no more "Use a JPG or PNG photo"
  /// rejection.
  /// v1.6.6: the gallery source is the SAME photo_manager grid
  /// as the inbox (MediaGalleryPanel, single-pick) instead of
  /// the plain system image_picker — albums, newest first. The
  /// camera source still uses image_picker, as before. There is
  /// no crop step in this flow (there never was — the old
  /// image_picker maxWidth/maxHeight only resized); the picked
  /// original is resized to 512 px by convertAvatarForUpload.
  /// ProfileScreen itself has no avatar editing — the photo is
  /// changed here, from the camera badge on the Settings header.
  Future<void> _changeAvatar() async {
    final token = AuthService.instance.token;
    if (token == null || _me.isEmpty) return;
    // (v1.6.8) Big cards in the New chat sheet's language — was
    // plain ListTiles with small icons. Same return contract
    // (ImageSource, null on dismiss); the gallery/camera paths
    // below are untouched.
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).colorScheme.outlineVariant,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Text(
                'Change photo',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  color: Theme.of(ctx).colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Pick a new profile photo.',
                style: TextStyle(
                  fontSize: 14,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              SlideFadeIn(
                delay: const Duration(milliseconds: 40),
                child: _avatarSheetTile(
                  ctx,
                  icon: Icons.photo_rounded,
                  title: 'Choose from gallery',
                  subtitle: 'Pick from your photos',
                  onTap: () => Navigator.pop(ctx, ImageSource.gallery),
                ),
              ),
              const SizedBox(height: 12),
              SlideFadeIn(
                delay: const Duration(milliseconds: 80),
                child: _avatarSheetTile(
                  ctx,
                  icon: Icons.camera_alt_rounded,
                  title: 'Take a photo',
                  subtitle: 'Use the camera',
                  onTap: () => Navigator.pop(ctx, ImageSource.camera),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (source == null || !mounted) return;
    // Gallery: the inbox panel (single-pick). Camera: image_picker
    // as before. Either way the bytes below go through the same
    // convert (WebP, 512 px) + upload + JPEG-fallback path.
    final Uint8List bytes;
    if (source == ImageSource.gallery) {
      final entity = await _pickAvatarFromGallery();
      if (entity == null || !mounted) return;
      final file = await entity.loadFile();
      if (file == null || !mounted) return;
      bytes = await file.readAsBytes();
    } else {
      final picked = await ImagePicker().pickImage(
        source: source,
        maxWidth: 512,
        maxHeight: 512,
        imageQuality: 85,
      );
      if (picked == null || !mounted) return;
      bytes = await picked.readAsBytes();
    }
    // v1.6.5: resize to 512 px + WebP (quality 85, stepped down
    // until it fits the server's 512 KB limit) before uploading
    // — the old code uploaded the raw picked bytes and only
    // rejected them afterwards when they were too big.
    final converted = await MediaConvert.convertAvatarForUpload(bytes);
    if (converted == null) {
      showInfoSnack(context, 'Could not read that photo. Try another one.');
      return;
    }
    if (converted.bytes.length > 512 * 1024) {
      showInfoSnack(context, 'Photo is too large (max 512 KB).');
      return;
    }
    setState(() => _uploadingAvatar = true);
    try {
      // WebP first (server 0.6.15). An old server (0.6.14) 400s
      // "avatar must be image/jpeg or image/png" — retry once
      // as JPEG instead of showing the user a failure. Any other
      // error (401 account-gone, network, too large) is NOT a
      // format rejection and goes to the outer catch as before.
      var formatUsed = 'WebP';
      try {
        await ApiClient().uploadAvatar(
          token,
          converted.bytes,
          converted.contentType,
        );
      } on ApiException catch (e) {
        if (!e.isAvatarFormatRejected) rethrow;
        debugPrint(
          'Buraq: avatar WebP rejected by server, retrying as JPEG',
        );
        final jpeg = await MediaConvert.convertAvatarForUpload(
          bytes,
          webp: false,
        );
        if (jpeg == null) {
          if (!mounted) return;
          showInfoSnack(
            context,
            'Could not read that photo. Try another one.',
          );
          return;
        }
        formatUsed = 'JPEG';
        await ApiClient().uploadAvatar(
          token,
          jpeg.bytes,
          jpeg.contentType,
        );
      }
      debugPrint('Buraq: avatar uploaded as $formatUsed');
      if (!mounted) return;
      // ApiClient bumps its avatar version on a successful upload,
      // so avatarUrl() changes and the new photo loads everywhere
      // at once (v1.1.18) — no local version needed here any more.
      setState(() => _hasAvatar = true);
      showInfoSnack(context, 'Profile photo updated.');
    } on ApiException catch (e) {
      if (!mounted) return;
      // Never claim success for a ghost account (v1.1.20): the
      // server 401s "unknown user" when the user row is gone, and
      // the upload must not say "Profile photo updated."
      if (e.isAccountGone) {
        await _handleAccountGone();
      } else {
        showInfoSnack(context, e.message);
      }
    } finally {
      if (mounted) setState(() => _uploadingAvatar = false);
    }
  }

  /// Open my profile photo full screen (v1.1.24): tap the avatar
  /// itself to view it, with Save / Delete. The camera badge keeps
  /// the _changeAvatar flow — it has its own GestureDetector below.
  /// Awaiting the result: 'deleted' clears the local avatar state
  /// (and evicts the old photo from the image cache, so the default
  /// avatar shows at once); 'accountGone' shows the account-gone
  /// dialog instead of pretending the delete worked.
  Future<void> _openAvatarViewer() async {
    if (_uploadingAvatar) return;
    final oldUrl = _hasAvatar ? ApiClient().avatarUrl(_me) : null;
    final result = await Navigator.push<AvatarViewerResult>(
      context,
      MaterialPageRoute(
        builder: (_) => AvatarViewerScreen(
          displayName: _displayName.isEmpty ? _me : _displayName,
          imageUrl: oldUrl,
        ),
      ),
    );
    if (!mounted) return;
    if (result == AvatarViewerResult.deleted) {
      if (oldUrl != null) await imageCache.evict(NetworkImage(oldUrl));
      if (!mounted) return;
      setState(() => _hasAvatar = false);
      showInfoSnack(context, 'Profile photo removed.');
    } else if (result == AvatarViewerResult.accountGone) {
      await _handleAccountGone();
    }
  }

  /// Log out only after asking: a centered "Are you sure?" modal
  /// (v1.1.18) with a scale + fade entrance — Yes (red) logs out
  /// exactly as before, No just closes the modal.
  Future<void> _confirmLogout() async {
    final confirmed = await showGeneralDialog<bool>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Cancel',
      barrierColor: Colors.black54,
      transitionDuration: const Duration(milliseconds: 280),
      pageBuilder: (ctx, _, __) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text('Are you sure?'),
        content: const Text('You will be logged out of Buraq.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('No'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Yes'),
          ),
        ],
      ),
      transitionBuilder: (ctx, animation, _, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutBack,
        );
        return ScaleTransition(
          scale: Tween<double>(begin: 0.85, end: 1.0).animate(curved),
          child: FadeTransition(opacity: animation, child: child),
        );
      },
    );
    if (confirmed == true) widget.onLogout();
  }

  /// Edit my display name (server — everyone sees it).
  ///
  /// Editor (v1.6.1): modern bottom sheet, same shell as About
  /// — rounded top, drag handle, theme-aware grey field, counter
  /// 9/32, Cancel + filled app-blue Save. Save pops the trimmed
  /// text (empty = no-op, as before); the server save below is
  /// unchanged.
  Future<void> _editDisplayName() async {
    final token = AuthService.instance.token;
    if (token == null || _me.isEmpty) return;
    final ctrl = TextEditingController(text: _displayName);
    final result = await showModalBottomSheet<String?>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => _EditSheetShell(
        title: 'Display name',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: ctrl,
              autofocus: true,
              maxLength: 32,
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(ctx, 0.045), 17.0),
              ),
              decoration: _editDecoration(ctx, 'Your name'),
            ),
            SizedBox(height: Responsive.hPct(ctx, 0.02)),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.symmetric(
                      horizontal: Responsive.wPct(ctx, 0.04),
                      vertical: Responsive.hPct(ctx, 0.014),
                    ),
                  ),
                  child: Text(
                    'Cancel',
                    style: TextStyle(
                      fontSize: math.min(Responsive.wPct(ctx, 0.042), 16.0),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                SizedBox(width: Responsive.wPct(ctx, 0.02)),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
                  style: FilledButton.styleFrom(
                    padding: EdgeInsets.symmetric(
                      horizontal: Responsive.wPct(ctx, 0.06),
                      vertical: Responsive.hPct(ctx, 0.016),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                  ),
                  child: Text(
                    'Save',
                    style: TextStyle(
                      fontSize: math.min(Responsive.wPct(ctx, 0.042), 16.0),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    if (result == null || result.isEmpty || !mounted) return;
    try {
      final saved = await ApiClient().setDisplayName(token, result);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('display_name_v1', saved);
      if (mounted) setState(() => _displayName = saved);
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.isAccountGone) {
        await _handleAccountGone();
      } else {
        showInfoSnack(context, e.message);
      }
    }
  }

  /// Change my username (v1.4.22): bottom sheet with LIVE
  /// availability. Same rule as registration / the Profile
  /// screen's pen: 4-32 chars, start with a letter, lowercase
  /// letters, digits, dot and underscore only. Availability is
  /// the existing GET /users/:username/exists via
  /// ApiClient.userExists (debounced 500 ms) — no new server
  /// endpoint. Save is enabled ONLY when the typed name is valid
  /// and free; the sheet stays open with the real error on a
  /// 409 / network failure. The save path is the Profile
  /// screen's (setUsername + updateUsername on AuthService +
  /// ChatService), so both pens stay in sync.
  Future<void> _editUsername() async {
    final token = AuthService.instance.token;
    if (token == null || _me.isEmpty) return;
    final old = _me;
    final ctrl = TextEditingController(text: old);
    // checking | available | taken | invalid | current | error
    var status = 'current';
    var errorMsg = '';
    var saving = false;
    var sheetOpen = true;
    Timer? timer;

    bool valid(String name) =>
        name.length >= 4 &&
        name.length <= 32 &&
        RegExp(r'^[a-z][a-z0-9._]*$').hasMatch(name);

    Future<void> check(String raw, StateSetter setSheet) async {
      final name = raw.trim().toLowerCase();
      if (name == old) {
        setSheet(() => status = 'current');
        return;
      }
      if (!valid(name)) {
        setSheet(() => status = 'invalid');
        return;
      }
      setSheet(() => status = 'checking');
      try {
        final exists = await ApiClient().userExists(name);
        // Ignore a stale answer if the user typed on meanwhile,
        // or if the sheet was closed while checking.
        if (!sheetOpen || ctrl.text.trim().toLowerCase() != name) return;
        setSheet(() => status = exists ? 'taken' : 'available');
      } catch (_) {
        if (!sheetOpen || ctrl.text.trim().toLowerCase() != name) return;
        setSheet(() {
          status = 'error';
          errorMsg = 'Could not check — check your connection and try again.';
        });
      }
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final scheme = Theme.of(ctx).colorScheme;
          final name = ctrl.text.trim().toLowerCase();
          final canSave = status == 'available' && !saving;
          // v1.6.1: % sizes — status icons ~20, status text 14
          // on a 360px phone; validation + availability logic
          // below is untouched.
          final statusIconSize = math.min(Responsive.wPct(ctx, 0.05), 20.0);
          final statusTextSize = math.min(Responsive.wPct(ctx, 0.038), 14.0);
          Widget statusRow() {
            switch (status) {
              case 'checking':
                return Row(
                  children: [
                    SizedBox(
                      width: statusIconSize,
                      height: statusIconSize,
                      child: const CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: Responsive.wPct(ctx, 0.02)),
                    Text(
                      'Checking…',
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        fontSize: statusTextSize,
                      ),
                    ),
                  ],
                );
              case 'available':
                return Row(
                  children: [
                    Icon(
                      Icons.check_circle_rounded,
                      size: statusIconSize,
                      color: Colors.green,
                    ),
                    SizedBox(width: Responsive.wPct(ctx, 0.02)),
                    Text(
                      '@$name is available',
                      style: TextStyle(
                        color: Colors.green,
                        fontSize: statusTextSize,
                      ),
                    ),
                  ],
                );
              case 'taken':
                return Row(
                  children: [
                    Icon(
                      Icons.cancel_rounded,
                      size: statusIconSize,
                      color: scheme.error,
                    ),
                    SizedBox(width: Responsive.wPct(ctx, 0.02)),
                    Text(
                      '@$name is taken',
                      style: TextStyle(
                        color: scheme.error,
                        fontSize: statusTextSize,
                      ),
                    ),
                  ],
                );
              case 'invalid':
                return Text(
                  '4-32 characters, start with a letter, lowercase '
                  'letters, digits, dot and underscore only.',
                  style: TextStyle(
                    color: scheme.error,
                    fontSize: statusTextSize,
                  ),
                );
              case 'error':
                return Text(
                  errorMsg,
                  style: TextStyle(
                    color: scheme.error,
                    fontSize: statusTextSize,
                  ),
                );
              default: // current
                return Text(
                  'This is your current username.',
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: statusTextSize,
                  ),
                );
            }
          }

          return SafeArea(
            child: Padding(
              // (v1.6.8) Reference metrics from the New chat sheet:
              // fixed 20/12/20/24 padding and a 40x4 drag handle.
              padding: EdgeInsets.fromLTRB(
                20,
                12,
                20,
                MediaQuery.of(ctx).viewInsets.bottom + 24,
              ),
              child: SlideFadeIn(
                delay: const Duration(milliseconds: 40),
                child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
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
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Change username',
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: Icon(
                          Icons.close_rounded,
                          size: math.min(
                            Responsive.wPct(ctx, 0.06),
                            24.0,
                          ),
                          color: scheme.onSurfaceVariant,
                        ),
                        tooltip: 'Close',
                        onPressed: () => Navigator.pop(sheetCtx),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: ctrl,
                    autofocus: true,
                    maxLength: 32,
                    style: TextStyle(
                      fontSize: math.min(Responsive.wPct(ctx, 0.045), 17.0),
                    ),
                    decoration: _editDecoration(
                      ctx,
                      'lowercase, 4-32 characters',
                    ).copyWith(prefixText: '@ '),
                    onChanged: (_) {
                      timer?.cancel();
                      timer = Timer(
                        const Duration(milliseconds: 500),
                        () => check(ctrl.text, setSheet),
                      );
                    },
                  ),
                  SizedBox(height: Responsive.hPct(ctx, 0.01)),
                  statusRow(),
                  SizedBox(height: Responsive.hPct(ctx, 0.022)),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        padding: EdgeInsets.symmetric(
                          vertical: Responsive.hPct(ctx, 0.018),
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(20),
                        ),
                      ),
                      onPressed: !canSave
                          ? null
                          : () async {
                              setSheet(() => saving = true);
                              try {
                                final saved = await ApiClient().setUsername(
                                  token,
                                  name,
                                );
                                await AuthService.instance.updateUsername(
                                  saved,
                                );
                                ChatService.instance.updateUsername(saved);
                                final prefs =
                                    await SharedPreferences.getInstance();
                                // Display name was just the old
                                // username — follow the new one.
                                final savedName = prefs.getString(
                                  'display_name_v1',
                                );
                                if (savedName == null || savedName == old) {
                                  await prefs.setString(
                                    'display_name_v1',
                                    saved,
                                  );
                                }
                                if (!mounted) return;
                                setState(() {
                                  if (_displayName == old) {
                                    _displayName = saved;
                                  }
                                });
                                if (sheetCtx.mounted) {
                                  Navigator.pop(sheetCtx);
                                }
                                showInfoSnack(
                                  context,
                                  'Username changed to @$saved. Your old '
                                  'invite link no longer works.',
                                );
                              } on ApiException catch (e) {
                                if (!mounted) return;
                                if (e.isAccountGone) {
                                  if (sheetCtx.mounted) {
                                    Navigator.pop(sheetCtx);
                                  }
                                  await _handleAccountGone();
                                } else {
                                  setSheet(() {
                                    saving = false;
                                    status = 'error';
                                    errorMsg = e.message;
                                  });
                                }
                              }
                            },
                      child: saving
                          ? SizedBox(
                              width: statusIconSize,
                              height: statusIconSize,
                              child: const CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Text(
                              'Save username',
                              style: TextStyle(
                                fontSize: math.min(
                                  Responsive.wPct(ctx, 0.042),
                                  16.0,
                                ),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                    ),
                  ),
                  SizedBox(height: Responsive.hPct(ctx, 0.01)),
                  Center(
                    child: TextButton(
                      onPressed: () => Navigator.pop(sheetCtx),
                      style: TextButton.styleFrom(
                        padding: EdgeInsets.symmetric(
                          horizontal: Responsive.wPct(ctx, 0.04),
                          vertical: Responsive.hPct(ctx, 0.014),
                        ),
                      ),
                      child: Text(
                        'Cancel',
                        style: TextStyle(
                          fontSize: math.min(
                            Responsive.wPct(ctx, 0.042),
                            16.0,
                          ),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            ),
          );
        },
      ),
    );
    sheetOpen = false;
    timer?.cancel();
    ctrl.dispose();
  }

  /// Bio is local-only: the server profile has no bio field.
  /// Same dialog + same prefs key as the Profile screen's
  /// _editBio — do not invent a new About field or API.
  Future<void> _editBio() async {
    final result = await _askEdit(
      context,
      title: 'About',
      initial: _bio,
      hint: 'Write something about yourself',
      maxLength: 140,
      maxLines: 3,
    );
    if (result == null || !mounted) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_bioKey, result);
    if (mounted) setState(() => _bio = result);
    if (mounted) showInfoSnack(context, 'Bio updated.');
  }

  /// Edit field (v1.6.1, border fixed v1.6.2): theme-aware grey
  /// filled pill, same as the Forward / Edit-message sheets —
  /// light #F6F6F6, dark #2B2B2B, radius 20. Shared by About,
  /// Display name and Change username. v1.6.2: the box MUST have
  /// a visible 1px outline — the borderless #F6F6F6 fill on a
  /// white sheet was invisible, the user could not see where the
  /// input box was at all. Focused = primary border.
  InputDecoration _editDecoration(BuildContext context, String hint) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    const radius = BorderRadius.all(Radius.circular(20));
    final enabledBorder = OutlineInputBorder(
      borderRadius: radius,
      borderSide: BorderSide(color: scheme.outlineVariant),
    );
    final focusedBorder = OutlineInputBorder(
      borderRadius: radius,
      borderSide: BorderSide(color: scheme.primary, width: 1.5),
    );
    return InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(
        color: isDark ? const Color(0xFF9E9E9E) : const Color(0xFF848484),
      ),
      filled: true,
      fillColor: isDark ? const Color(0xFF2B2B2B) : const Color(0xFFF6F6F6),
      border: enabledBorder,
      enabledBorder: enabledBorder,
      focusedBorder: focusedBorder,
      contentPadding: EdgeInsets.symmetric(
        horizontal: Responsive.wPct(context, 0.04),
        vertical: Responsive.hPct(context, 0.018),
      ),
      counterStyle: TextStyle(
        color: scheme.onSurfaceVariant,
        fontSize: math.min(Responsive.wPct(context, 0.033), 13.0),
      ),
    );
  }

  Future<String?> _askEdit(
    BuildContext context, {
    required String title,
    required String initial,
    required String hint,
    int maxLength = 32,
    int maxLines = 1,
  }) async {
    final ctrl = TextEditingController(text: initial);
    // v1.6.1: bottom sheet instead of the bare AlertDialog —
    // same shell as Display name. Counter (0/140 for About)
    // comes from maxLength, as before.
    final result = await showModalBottomSheet<String?>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => _EditSheetShell(
        title: title,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: ctrl,
              autofocus: true,
              maxLength: maxLength,
              maxLines: maxLines,
              minLines: maxLines > 1 ? maxLines : null,
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(ctx, 0.045), 17.0),
              ),
              decoration: _editDecoration(ctx, hint),
            ),
            SizedBox(height: Responsive.hPct(ctx, 0.02)),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.symmetric(
                      horizontal: Responsive.wPct(ctx, 0.04),
                      vertical: Responsive.hPct(ctx, 0.014),
                    ),
                  ),
                  child: Text(
                    'Cancel',
                    style: TextStyle(
                      fontSize: math.min(Responsive.wPct(ctx, 0.042), 16.0),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                SizedBox(width: Responsive.wPct(ctx, 0.02)),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
                  style: FilledButton.styleFrom(
                    padding: EdgeInsets.symmetric(
                      horizontal: Responsive.wPct(ctx, 0.06),
                      vertical: Responsive.hPct(ctx, 0.016),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                  ),
                  child: Text(
                    'Save',
                    style: TextStyle(
                      fontSize: math.min(Responsive.wPct(ctx, 0.042), 16.0),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    return result;
  }

  /// App-lock delay: how long after leaving the app before it locks.
  Future<void> _pickLockDelay() async {
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Lock after'),
        children: AppLockService.delayOptions
            .map(
              (s) => SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, s),
                child: Text(AppLockService.delayLabel(s)),
              ),
            )
            .toList(),
      ),
    );
    if (picked == null) return;
    await AppLockService.instance.setLockDelay(picked);
    if (mounted) setState(() {});
  }

  /// Toggle tapped: turning ON opens the set-password screen;
  /// turning OFF (or changing) first asks the CURRENT password.
  Future<void> _onAppLockToggle(bool value) async {
    if (value && !AppLockService.instance.enabled) {
      final set = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => AppLockScreen(
            mode: AppLockMode.setup,
            onSuccess: () => Navigator.pop(context, true),
          ),
        ),
      );
      if (mounted) setState(() => _appLock = set == true);
      return;
    }
    if (!value && AppLockService.instance.enabled) {
      final verified = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => AppLockScreen(
            mode: AppLockMode.verify,
            title: 'Enter current password to turn off',
            onSuccess: () => Navigator.pop(context, true),
          ),
        ),
      );
      if (verified == true) {
        await AppLockService.instance.disable();
        if (mounted) setState(() => _appLock = false);
      }
    }
  }

  Future<void> _changeAppLockPassword() async {
    final verified = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => AppLockScreen(
          mode: AppLockMode.verify,
          title: 'Enter current password',
          onSuccess: () => Navigator.pop(context, true),
        ),
      ),
    );
    if (verified != true || !mounted) return;
    final set = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => AppLockScreen(
          mode: AppLockMode.setup,
          title: 'Set new app-lock password',
          onSuccess: () => Navigator.pop(context, true),
        ),
      ),
    );
    if (mounted && set == true) {
      showInfoSnack(context, 'App-lock password changed.');
    }
  }

  /// One modern settings row: big tinted icon + title + trailing
  /// control. Titles only, no subtitles. Taller than before, with a
  /// staggered fade-and-slide entrance (see _Entrance).
  Widget _row({
    required IconData icon,
    required String title,
    required int index,
    Widget? trailing,
    VoidCallback? onTap,
    Color? titleColor,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final pad = Responsive.horizontalPadding(context);
    final iconSize = Responsive.wPct(
      context,
      0.13,
    ).clamp(48.0, 56.0).toDouble();
    return _Entrance(
      index: index,
      child: Card(
        margin: EdgeInsets.fromLTRB(
          pad,
          0,
          pad,
          Responsive.hPct(context, 0.012),
        ),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: Responsive.wPct(context, 0.04),
              vertical: Responsive.hPct(context, 0.02),
            ),
            child: Row(
              children: [
                Container(
                  width: iconSize,
                  height: iconSize,
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(
                    icon,
                    size: iconSize * 0.52,
                    color: scheme.onPrimaryContainer,
                  ),
                ),
                SizedBox(width: Responsive.wPct(context, 0.035)),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: titleColor ?? scheme.onSurface,
                    ),
                  ),
                ),
                if (trailing != null) trailing,
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _sectionLabel(String text) => Padding(
    padding: EdgeInsets.fromLTRB(
      Responsive.wPct(context, 0.05),
      Responsive.hPct(context, 0.025),
      Responsive.wPct(context, 0.05),
      Responsive.hPct(context, 0.008),
    ),
    child: Text(
      text.toUpperCase(),
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.bold,
        letterSpacing: 1.2,
        color: Theme.of(context).colorScheme.primary,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final avatarRadius = Responsive.wPct(
      context,
      0.13,
    ).clamp(48.0, 64.0).toDouble();
    final avatarUrl = _hasAvatar ? ApiClient().avatarUrl(_me) : null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        actions: [
          // QR code in the top corner (v1.1.23) — opens the small
          // QR modal (QR + Copy link / Share). The theme toggle
          // used to live here; it is a "Dark mode" card now.
          IconButton(
            icon: const Icon(Icons.qr_code_rounded),
            tooltip: 'QR code',
            onPressed: () => showQrModal(context),
          ),
        ],
      ),
      body: ResponsiveCenter(
        maxWidth: 720,
        padding: 0,
        child: ListView(
          controller: _scroll,
          children: [
            // Big profile header: photo (tap to view full screen,
            // with Save / Delete there; the camera badge still
            // changes it), name + pen, username. The photo and name
            // live on the server — every
            // Profile header, WhatsApp/Telegram-style (v1.1.22):
            // LARGE avatar left, display name (bold) + @username
            // middle. Tapping the avatar opens the full-screen
            // viewer (v1.1.24); the camera badge keeps the existing
            // change flow — the two are separate hit targets. The
            // pen still edits the display name — inline, right here
            // in Settings. The
            // header does NOT navigate anywhere any more (v1.1.23):
            // ProfileScreen is reached from chat header avatars.
            // The QR button used to live here; it is in the top
            // corner now. No phone-number line: Buraq accounts have
            // no number.
            Padding(
              padding: EdgeInsets.fromLTRB(
                Responsive.horizontalPadding(context),
                Responsive.hPct(context, 0.015),
                Responsive.horizontalPadding(context),
                Responsive.hPct(context, 0.01),
              ),
              child: Card(
                clipBehavior: Clip.antiAlias,
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: Responsive.wPct(context, 0.04),
                    vertical: Responsive.hPct(context, 0.016),
                  ),
                  child: Row(
                    children: [
                      Stack(
                        alignment: Alignment.bottomRight,
                        children: [
                          GestureDetector(
                            onTap: _uploadingAvatar ? null : _openAvatarViewer,
                            child: _uploadingAvatar
                                ? CircleAvatar(
                                    radius: avatarRadius,
                                    child: const CircularProgressIndicator(),
                                  )
                                : UserAvatar(
                                    name: _displayName.isEmpty
                                        ? _me
                                        : _displayName,
                                    color: scheme.primary,
                                    radius: avatarRadius,
                                    imageUrl: avatarUrl,
                                  ),
                          ),
                          // Camera badge — its OWN hit target
                          // (v1.1.24): tapping it still changes the
                          // photo (_changeAvatar). It sits on top of
                          // the avatar in the Stack, so its tap wins
                          // the gesture arena and the viewer tap
                          // below never fires with it.
                          GestureDetector(
                            onTap: _uploadingAvatar ? null : _changeAvatar,
                            child: Container(
                              decoration: BoxDecoration(
                                color: scheme.primary,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: scheme.surface,
                                  width: 2,
                                ),
                              ),
                              padding: const EdgeInsets.all(5),
                              child: Icon(
                                Icons.camera_alt_rounded,
                                size: 14,
                                color: scheme.onPrimary,
                              ),
                            ),
                          ),
                        ],
                      ),
                      SizedBox(width: Responsive.wPct(context, 0.035)),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    _displayName.isEmpty ? _me : _displayName,
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleLarge
                                        ?.copyWith(fontWeight: FontWeight.bold),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                IconButton(
                                  icon: const Icon(
                                    Icons.edit_rounded,
                                    size: 18,
                                  ),
                                  tooltip: 'Change display name',
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 36,
                                    minHeight: 36,
                                  ),
                                  onPressed: _editDisplayName,
                                ),
                              ],
                            ),
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    '@$_me',
                                    style: TextStyle(
                                      color: scheme.onSurfaceVariant,
                                      fontSize: 13,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                // Username pen (v1.4.22): opens the
                                // change-username sheet with live
                                // availability. The display-name pen
                                // above edits the name, this one
                                // edits @username itself.
                                IconButton(
                                  icon: const Icon(
                                    Icons.edit_outlined,
                                    size: 16,
                                  ),
                                  tooltip: 'Change username',
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 32,
                                    minHeight: 32,
                                  ),
                                  onPressed: _editUsername,
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            // About (bio) row (v1.1.23): shows the bio — or
            // 'Add a bio' when empty — with a pen. Tapping edits
            // it right here in Settings (same dialog + storage as
            // the Profile screen).
            _Entrance(
              index: 0,
              child: Card(
                margin: EdgeInsets.fromLTRB(
                  Responsive.horizontalPadding(context),
                  0,
                  Responsive.horizontalPadding(context),
                  Responsive.hPct(context, 0.012),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: _editBio,
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: Responsive.wPct(context, 0.04),
                      vertical: Responsive.hPct(context, 0.016),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                'About',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                _bio.isEmpty ? 'Add a bio' : _bio,
                                style: TextStyle(
                                  fontSize: 15,
                                  color: _bio.isEmpty
                                      ? scheme.onSurfaceVariant
                                      : scheme.onSurface,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Icon(
                          Icons.edit_outlined,
                          size: 18,
                          color: scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            // Dark mode card (v1.1.23): the theme toggle moved out
            // of the top corner into a card, first in the list.
            // Same code path as the old AppBar button —
            // themeController.setMode — the Switch (and tapping the
            // row) just flips it.
            _row(
              index: 1,
              icon: Icons.dark_mode_rounded,
              title: 'Dark mode',
              trailing: ValueListenableBuilder<ThemeSettings>(
                valueListenable: widget.themeController,
                builder: (context, settings, _) {
                  final isDark =
                      Theme.of(context).brightness == Brightness.dark;
                  return Switch(
                    value: isDark,
                    onChanged: (v) => widget.themeController.setMode(
                      v ? AppThemeMode.dark : AppThemeMode.light,
                    ),
                  );
                },
              ),
              onTap: () {
                final isDark = Theme.of(context).brightness == Brightness.dark;
                widget.themeController.setMode(
                  isDark ? AppThemeMode.light : AppThemeMode.dark,
                );
              },
            ),
            _sectionLabel('Account'),
            _row(
              index: 2,
              icon: Icons.logout_rounded,
              title: 'Log out',
              titleColor: scheme.error,
              onTap: _confirmLogout,
            ),
            _sectionLabel('Chat'),
            _row(
              index: 3,
              icon: Icons.lock_rounded,
              title: 'App lock',
              trailing: Switch(value: _appLock, onChanged: _onAppLockToggle),
            ),
            if (_appLock)
              _row(
                index: 5,
                icon: Icons.timer_rounded,
                title: 'Lock after',
                trailing: Text(
                  AppLockService.delayLabel(
                    AppLockService.instance.lockDelaySeconds,
                  ),
                ),
                onTap: _pickLockDelay,
              ),
            if (_appLock)
              _row(
                index: 6,
                icon: Icons.password_rounded,
                title: 'Change app-lock password',
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: _changeAppLockPassword,
              ),
            _sectionLabel('About'),
            // Live update-status card (v1.1.22, v1.1.25, v1.1.35,
            // v1.4.4): the real Buraq app icon left, the app name
            // in the middle, live status on the right — "Checking
            // update…" + spinner only while a check is running,
            // GREEN tick + "Latest version vX" when up to date,
            // RED new version when an update exists, chevron when
            // unknown. Checks automatically when Settings opens;
            // tapping re-checks and opens the update dialog ONLY
            // when an update is available — never when up to date.
            _Entrance(
              index: 7,
              child: Card(
                margin: EdgeInsets.fromLTRB(
                  Responsive.horizontalPadding(context),
                  0,
                  Responsive.horizontalPadding(context),
                  Responsive.hPct(context, 0.012),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: _openUpdateSheet,
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: Responsive.wPct(context, 0.04),
                      vertical: Responsive.hPct(context, 0.016),
                    ),
                    child: Row(
                      children: [
                        // New logo (v1.6.14): black 'S' mark on a
                        // white circle, clipped to a circle; 48px.
                        // The white tile keeps the black mark
                        // visible in light AND dark theme.
                        ClipOval(
                          child: Container(
                            color: Colors.white,
                            width: 48,
                            height: 48,
                            padding: const EdgeInsets.all(8),
                            child: SvgPicture.asset(
                              'assets/app_logo.svg',
                            ),
                          ),
                        ),
                        SizedBox(width: Responsive.wPct(context, 0.035)),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // App name, small and lowercase
                              // (v1.4.5); the version sits under it,
                              // also small.
                              const Text(
                                'buraq',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'v$_appVersion',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        SizedBox(width: Responsive.wPct(context, 0.02)),
                        if (_checkingUpdate)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                'Checking update…',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          )
                        else if (_updateInfo != null)
                          Text(
                            'Update available',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: scheme.primary,
                            ),
                          )
                        else if (_updateUpToDate)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.check_circle_rounded,
                                size: 18,
                                color: Colors.green,
                              ),
                              const SizedBox(width: 4),
                              // Small status text only (v1.4.5) —
                              // the version lives under the name.
                              const Text(
                                'Latest version',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  color: Colors.green,
                                ),
                              ),
                            ],
                          )
                        else
                          Icon(
                            Icons.chevron_right_rounded,
                            color: scheme.onSurfaceVariant,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            // Developer contact (v1.4.5): email only — tap opens
            // the mail app to masudibnbelat@gmail.com.
            _Entrance(
              index: 8,
              child: Card(
                margin: EdgeInsets.fromLTRB(
                  Responsive.horizontalPadding(context),
                  0,
                  Responsive.horizontalPadding(context),
                  Responsive.hPct(context, 0.012),
                ),
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  leading: const Icon(Icons.mail_rounded),
                  title: const Text('Contact developer'),
                  subtitle: const Text('masudibnbelat@gmail.com'),
                  trailing: const Icon(Icons.open_in_new_rounded, size: 20),
                  onTap: _contactDeveloper,
                ),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.03)),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    widget.scrollTopSignal?.removeListener(_scrollToTop);
    _scroll.dispose();
    super.dispose();
  }
}

/// Staggered entrance: each row fades in and slides up a little,
/// one after another (index * 60 ms), 300 ms each. One controller
/// per row, disposed with the row.
class _Entrance extends StatefulWidget {
  const _Entrance({required this.index, required this.child});
  final int index;
  final Widget child;

  @override
  State<_Entrance> createState() => _EntranceState();
}

class _EntranceState extends State<_Entrance>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 300),
  );
  late final Animation<double> _opacity = CurvedAnimation(
    parent: _ctrl,
    curve: Curves.easeOut,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: const Offset(0, 0.15),
    end: Offset.zero,
  ).animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeOut));

  @override
  void initState() {
    super.initState();
    Future.delayed(Duration(milliseconds: widget.index * 60), () {
      if (mounted) _ctrl.forward();
    });
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _opacity,
      child: SlideTransition(position: _slide, child: widget.child),
    );
  }
}

/// Shared bottom-sheet shell (v1.6.1) for the profile edit
/// dialogs (About, Display name) — rounded top, drag handle,
/// title + close, staggered fade-in. Callers supply the field +
/// buttons as [child]; the sheet pops [String] results via
/// Navigator.pop, exactly like the old AlertDialogs did.
class _EditSheetShell extends StatelessWidget {
  const _EditSheetShell({required this.title, required this.child});
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          // (v1.6.8) Reference metrics from the New chat sheet:
          // fixed 20/12/20/24 padding and a 40x4 drag handle.
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: SlideFadeIn(
            delay: const Duration(milliseconds: 40),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: scheme.outlineVariant,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: Icon(
                        Icons.close_rounded,
                        size: math.min(Responsive.wPct(context, 0.06), 24.0),
                        color: scheme.onSurfaceVariant,
                      ),
                      tooltip: 'Close',
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                child,
              ],
            ),
          ),
        ),
      ),
    );
  }
}