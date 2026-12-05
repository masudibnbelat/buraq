import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:image_picker/image_picker.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/api_client.dart';
import '../services/avatar_cache.dart';
import '../services/app_lock_service.dart';
import '../services/app_updater.dart';
import '../services/auth_service.dart';
import '../services/builtin_avatar.dart';
import '../services/chat_service.dart';
import '../services/e2ee_service.dart';
import '../services/media_convert.dart';
import '../theme/app_theme.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import '../widgets/settings_card.dart';
import 'app_lock_screen.dart';
import 'avatar_picker_sheet.dart';
import 'avatar_viewer.dart';
import 'delete_account_sheet.dart';
import 'invite_sheet.dart';
import 'linked_devices_sheet.dart';
import 'media_gallery_panel.dart';
import 'photo_editor_screen.dart';
import 'recovery_words_sheet.dart';
import 'update_screen.dart';

/// Settings, redesigned (v1.6.8): a centred profile header on
/// top — big round photo, display name, @username stacked
/// vertically on the page background (no cramped card around
/// them) — then the remaining rows grouped into clean rounded
/// cards: Appearance, Chat, Devices (v1.7.4), About, Account. No descriptions
/// under the rows except short subtitles where they help. All
/// sizes are % of the screen so the layout never breaks. The QR
/// code button lives in the top corner; the theme is a "Dark
/// mode" row in the Appearance group. Developer contact is a
/// website link, not an email (v1.6.8).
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

  // Recovery words (v1.8.8): null = not loaded yet (or the
  // status call failed), true = words set, false = not set.
  // The words themselves are never fetched — only this flag.
  bool? _wordsSet;

  // My profile (server): display name everyone sees + avatar.
  String _displayName = '';
  bool _hasAvatar = false;
  // Saved profile photo on this phone (v2.0.6): the photo seen
  // while online must keep showing offline too.
  String? _avatarPath;
  File? get _avatarFile => _avatarPath != null ? File(_avatarPath!) : null;
  bool _uploadingAvatar = false;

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

  // Live background-download state for the About row (v1.7.5):
  // mirrored from AppUpdater via downloadChanged — the SAME
  // progress the update dialog already shows. While the row's
  // update is downloading this is true and [_updateProgress] is
  // the live 0..1 fraction; [_updateDownloadComplete] is true
  // once the APK is downloaded AND verified. A failed download
  // leaves both false, so the row falls back to
  // "Update available" and the user can retry by tapping it.
  bool _updateDownloading = false;
  double _updateProgress = 0;
  bool _updateProgressKnown = false;
  bool _updateDownloadComplete = false;

  @override
  void initState() {
    super.initState();
    _displayName = _me;
    _loadProfile();
    AppUpdater.instance.currentVersion().then((v) {
      if (mounted) setState(() => _appVersion = v);
    });
    // v1.7.5: listen to the ONE background download from the
    // start — Home may already be downloading (auto-check on
    // launch) before Settings opens, or a download may have
    // finished in an earlier run. The sync below adopts that
    // download's version as the row's update, so the row shows
    // "Downloading… NN%" live instead of a stale
    // "Update available" while it runs.
    AppUpdater.instance.downloadChanged.addListener(_onUpdaterChanged);
    _syncDownloadState();
    _checkUpdateForCard();
    _loadWordsStatus();
    widget.scrollTopSignal?.addListener(_scrollToTop);
  }

  /// Recovery-words status for the Account row (v1.8.8): "Set"
  /// vs "Not set". A failed call leaves the previous value (or
  /// null) — the row still opens the sheet, which reports the
  /// real error when saving.
  Future<void> _loadWordsStatus() async {
    final token = AuthService.instance.token;
    if (token == null) return;
    try {
      final set = await ApiClient().recoveryWordsStatus(token);
      if (mounted) setState(() => _wordsSet = set);
    } catch (_) {
      // Offline / old server: keep the previous value.
    }
  }

  /// Open the set/change recovery-words sheet (v1.8.8). After a
  /// save the row's "Set" / "Not set" subtitle refreshes.
  void _openRecoveryWords() {
    showRecoveryWordsSheet(
      context: context,
      hasWords: _wordsSet ?? false,
      onSaved: () {
        _loadWordsStatus();
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Recovery words saved.')));
      },
    );
  }

  /// Delete account (Settings → Account): the danger sheet
  /// verifies with the 1-3 secret words — NO phone screen lock,
  /// NO password (the user's call). The server deletes the
  /// account first; only then does the phone wipe its local data
  /// (deleteAccountLocally) and sign out to the welcome screen
  /// (widget.onLogout). A failed delete (wrong words, offline)
  /// changes nothing on the phone.
  void _openDeleteAccount() {
    showDeleteAccountSheet(
      context: context,
      wordsSet: _wordsSet,
      onSetWords: _openRecoveryWords,
      onDeleted: () async {
        await AuthService.instance.deleteAccountLocally();
        widget.onLogout();
      },
    );
  }

  /// A background-download tick (v1.7.5): progress, completion
  /// or failure — rebuild the row so the % ticks live. No
  /// polling: AppUpdater bumps downloadChanged on every
  /// progress/state change.
  void _onUpdaterChanged() {
    if (mounted) setState(_syncDownloadState);
  }

  /// Copy AppUpdater's background-download state for THIS row's
  /// update into the row's fields (v1.7.5 — same mirror the
  /// update dialog keeps in _syncFromUpdater). Does nothing
  /// when the background download is for a different version
  /// (or none): the row then shows its own state.
  void _syncDownloadState() {
    final u = AppUpdater.instance;
    // Adopt the background download's version when the row has
    // no update of its own yet (Home started it first, or it
    // finished in an earlier run and was restored by
    // pendingCompletedUpdate).
    if (_updateInfo == null && u.backgroundUpdate != null) {
      _updateInfo = u.backgroundUpdate;
      _updateUpToDate = false;
    }
    final target = _updateInfo;
    if (target == null || u.backgroundUpdate?.version != target.version) {
      _updateDownloading = false;
      _updateProgress = 0;
      _updateProgressKnown = false;
      _updateDownloadComplete = false;
      return;
    }
    _updateDownloading = u.isBackgroundDownloading;
    _updateProgressKnown = u.backgroundTotal > 0;
    _updateProgress = _updateProgressKnown
        ? (u.backgroundReceived / u.backgroundTotal).clamp(0.0, 1.0)
        : u.backgroundProgress;
    // Complete only with a verified local path — a failed
    // download (backgroundError set, no path) leaves this false
    // so the row goes back to "Update available" for a retry.
    _updateDownloadComplete =
        !_updateDownloading && u.backgroundDownloadedPath != null;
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
  ///
  /// v1.6.10: a check that finds an update starts its background
  /// download at once (unless the user skipped this version on
  /// entry — Skip is respected for the silent start, but the
  /// dialog itself still starts it when the user taps the card
  /// to look at it). Opening Settings must never leave the user
  /// staring at a dead Update button while an update is known
  /// to exist — the download is already running by the time the
  /// dialog opens, and it shows live progress.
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
      // v1.7.5: the check may have found the version already
      // downloading / downloaded — mirror it at once instead of
      // waiting for the next progress tick.
      _syncDownloadState();
    });
    if (info != null &&
        !await AppUpdater.instance.isVersionSkipped(info.version)) {
      unawaited(AppUpdater.instance.startBackgroundDownload(info));
    }
  }

  /// Developer Contact (v1.6.8, replaces the v1.4.5 contact
  /// card — no email address anywhere on this screen any more): opens
  /// the developer's site in the phone's DEFAULT browser
  /// (externalApplication, never an in-app webview — same
  /// pattern as link taps in chat_screen.dart). Nothing is
  /// fetched or previewed; the tap just hands the URL to the
  /// OS. A failed open shows a snackbar, never a crash and
  /// never silent nothing.
  static final _developerWebsite = Uri.parse(
    'https://masudibnbelat.vercel.app',
  );

  Future<void> _openDeveloperWebsite() async {
    try {
      if (!await launchUrl(
        _developerWebsite,
        mode: LaunchMode.externalApplication,
      )) {
        if (mounted) showInfoSnack(context, 'Could not open the website.');
      }
    } catch (_) {
      if (mounted) showInfoSnack(context, 'Could not open the website.');
    }
  }

  /// Tap the "Link a device" card (v1.7.4): opens the Linked
  /// devices modal — Add new device (scanner) on top, the
  /// device list below. The list is the local record (this
  /// phone + codes scanned on it); see linked_devices.dart.
  Future<void> _openLinkedDevices() async {
    await showLinkedDevicesSheet(context);
  }

  /// Tap the About card: re-check, then open the update dialog
  /// ONLY when an update is actually available (v1.1.25). When up
  /// to date — or the check failed — no dialog opens; the card
  /// itself already shows "Latest version" / "Couldn't check".
  ///
  /// v1.7.5: while the row's update is downloading (or already
  /// downloaded) the dialog opens AT ONCE, no re-check first —
  /// the dialog mirrors the same live download, and making the
  /// user wait on a fresh network check just to watch progress
  /// would be the old dead-button bug again. A failed download
  /// is neither downloading nor complete, so it still takes the
  /// re-check path below, which restarts the download.
  Future<void> _openUpdateSheet() async {
    if (_updateInfo != null &&
        (_updateDownloading || _updateDownloadComplete)) {
      showUpdateDialog(context, knownUpdate: _updateInfo);
      return;
    }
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
    // v2.0.6: seed from the SAVED photo — the old code never
    // called AvatarCache here, so offline the server fetch failed,
    // _hasAvatar stayed false and the built-in illustration
    // showed instead of the photo seen while online.
    final saved = await AvatarCache.instance.localPath(_me);
    if (saved != null && mounted) {
      setState(() {
        _avatarPath = saved;
        _hasAvatar = true;
      });
    }
    try {
      final profile = await ApiClient().getProfile(_me);
      if (!mounted) return;
      final hasAvatar = profile['has_avatar'] as bool? ?? false;
      setState(() {
        final name = profile['display_name'] as String?;
        if (name != null && name.isNotEmpty) _displayName = name;
        _hasAvatar = hasAvatar;
      });
      // Save the photo for offline use (no-op if already fresh).
      final file = await AvatarCache.instance.refresh(_me, hasAvatar);
      if (mounted && file != null) {
        setState(() => _avatarPath = file);
      }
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
          // v1.7.0: shared pill — primary.
          BuraqPillButton(
            label: 'Register again',
            onPressed: () => Navigator.pop(ctx, true),
            variant: BuraqPillVariant.primary,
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
                          fontSize: math.min(Responsive.wPct(ctx, 0.045), 17.0),
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: math.min(Responsive.wPct(ctx, 0.036), 14.0),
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
  /// Square crop step for profile photos (v1.9.9): the picked
  /// photo opens in the photo editor locked to a 1:1 square —
  /// drag a corner to resize, drag inside to move the frame,
  /// 'Use photo' uploads the cropped square. Returns the
  /// cropped file's path; null = the user cancelled (X / back)
  /// — upload nothing.
  Future<String?> _cropSquarePhoto(String path) async {
    final result = await Navigator.push<PhotoEditResult>(
      context,
      MaterialPageRoute(
        builder: (_) => PhotoEditorScreen(
          imagePath: path,
          title: 'Crop photo',
          squareCropOnly: true,
        ),
      ),
    );
    return result?.path;
  }

  /// v1.6.6: the gallery source is the SAME photo_manager grid
  /// as the inbox (MediaGalleryPanel, single-pick) instead of
  /// the plain system image_picker — albums, newest first. The
  /// camera source still uses image_picker, as before.
  /// v1.9.9: gallery + camera now go through a SQUARE crop
  /// step (_cropSquarePhoto — the photo editor locked to 1:1,
  /// drag a corner to resize, drag inside to move) before
  /// upload, so the person is centred in the circular DP
  /// instead of cut off; the cropped square is then resized to
  /// 512 px by convertAvatarForUpload. The built-in avatar
  /// choice needs no crop (already square). ProfileScreen
  /// itself has no avatar editing — the photo is changed here,
  /// from the camera badge on the Settings header.
  Future<void> _changeAvatar() async {
    final token = AuthService.instance.token;
    if (token == null || _me.isEmpty) return;
    // (v1.6.8) Big cards in the New chat sheet's language — was
    // plain ListTiles with small icons. Return contract
    // (v1.9.3): 'gallery' | 'camera' | 'avatar' (one of the 12
    // built-in illustrations), null on dismiss; the
    // gallery/camera paths below are untouched.
    final source = await showModalBottomSheet<String>(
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
                  onTap: () => Navigator.pop(ctx, 'gallery'),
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
                  onTap: () => Navigator.pop(ctx, 'camera'),
                ),
              ),
              const SizedBox(height: 12),
              SlideFadeIn(
                delay: const Duration(milliseconds: 120),
                child: _avatarSheetTile(
                  ctx,
                  icon: Icons.face_rounded,
                  title: 'Choose an avatar',
                  subtitle: 'Built-in illustrations',
                  onTap: () => Navigator.pop(ctx, 'avatar'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (source == null || !mounted) return;
    // Gallery: the inbox panel (single-pick). Camera: image_picker
    // as before. Avatar: one of the 12 built-in illustrations,
    // rasterized to PNG here (v1.9.3) so it goes through the same
    // convert + upload path as a real photo — the server stores
    // it as the profile photo, so everyone sees it. Either way
    // the bytes below go through the same convert (WebP, 512 px)
    // + upload + JPEG-fallback path.
    final Uint8List bytes;
    if (source == 'avatar') {
      final asset = await showBuiltinAvatarPicker(
        context,
        // Pre-select the illustration this account already
        // shows when it has no photo.
        currentAsset: _hasAvatar ? null : builtinAvatarAssetFor(_me),
      );
      if (asset == null || !mounted) return;
      final png = await renderBuiltinAvatarPng(asset);
      if (png == null) {
        showInfoSnack(context, 'Could not read that avatar. Try again.');
        return;
      }
      bytes = png;
    } else if (source == 'gallery') {
      final entity = await _pickAvatarFromGallery();
      if (entity == null || !mounted) return;
      final file = await entity.loadFile();
      if (file == null || !mounted) return;
      // Square crop (v1.9.9): the cropped square is what gets
      // uploaded — cancel returns null and uploads nothing.
      final cropped = await _cropSquarePhoto(file.path);
      if (cropped == null || !mounted) return;
      bytes = await File(cropped).readAsBytes();
    } else {
      // No maxWidth/maxHeight here any more (v1.9.9): the crop
      // step frames the photo and convertAvatarForUpload
      // resizes to 512 px — capping first would soften the
      // cropped square.
      final picked = await ImagePicker().pickImage(
        source: ImageSource.camera,
        imageQuality: 85,
      );
      if (picked == null || !mounted) return;
      final cropped = await _cropSquarePhoto(picked.path);
      if (cropped == null || !mounted) return;
      bytes = await File(cropped).readAsBytes();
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
      // Photo E2EE (v2.3.0): encrypt with my long-lived profile
      // key first — the server stores ciphertext only. A pre-1.1.6
      // server rejects the opaque bytes (isEncryptedPhotoRejected)
      // and the plaintext upload below runs instead, so the photo
      // still goes up (just not encrypted).
      var uploadedEncrypted = false;
      try {
        final key = await E2eeService.instance.ownProfileKey();
        final encrypted = await E2eeService.encryptPhotoBytes(
          converted.bytes,
          key,
        );
        await ApiClient().uploadAvatar(
          token,
          encrypted,
          'application/octet-stream',
        );
        uploadedEncrypted = true;
      } on ApiException catch (e) {
        if (!e.isEncryptedPhotoRejected) rethrow;
      }
      var formatUsed = 'WebP';
      if (uploadedEncrypted) {
        formatUsed = 'WebP (encrypted)';
      } else {
        // WebP first (server 0.6.15). An old server (0.6.14) 400s
        // "avatar must be image/jpeg or image/png" — retry once
        // as JPEG instead of showing the user a failure. Any other
        // error (401 account-gone, network, too large) is NOT a
        // format rejection and goes to the outer catch as before.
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
          await ApiClient().uploadAvatar(token, jpeg.bytes, jpeg.contentType);
        }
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
        content: const Text('You will be logged out of Tabut.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('No'),
          ),
          // v1.7.0: shared pill — danger ("Yes, log out").
          // (Was scheme.error bright red; the pill's dark red
          // matches Delete / Leave.)
          BuraqPillButton(
            label: 'Yes',
            onPressed: () => Navigator.pop(ctx, true),
            variant: BuraqPillVariant.danger,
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
                // v1.7.0: shared pill — primary (confirm side;
                // Cancel stays a quiet TextButton).
                BuraqPillButton(
                  label: 'Save',
                  onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
                  variant: BuraqPillVariant.primary,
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
                      color: AppColors.success,
                    ),
                    SizedBox(width: Responsive.wPct(ctx, 0.02)),
                    Text(
                      '@$name is available',
                      style: TextStyle(
                        color: AppColors.success,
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
                            size: math.min(Responsive.wPct(ctx, 0.06), 24.0),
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
                    // v1.7.0: shared pill — primary, large, full
                    // width, with its built-in busy spinner.
                    BuraqPillButton(
                      label: 'Save username',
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
                      variant: BuraqPillVariant.primary,
                      fullWidth: true,
                      large: true,
                      busy: saving,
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
        color: isDark ? AppColors.hintDark : AppColors.hintLight,
      ),
      filled: true,
      fillColor: isDark ? AppColors.surfaceDark : AppColors.surfaceLightLow,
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

  // v1.7.1: label top padding 2.8% -> 1.4% of height (dead-space
  // cut); label style itself unchanged.
  // v1.7.3: top 1.4% -> 1.0% — the @username -> APPEARANCE gap
  // was header bottom padding + label top padding + the
  // username row's own slack stacked together.
  Widget _sectionLabel(String text) => Padding(
    padding: EdgeInsets.fromLTRB(
      Responsive.wPct(context, 0.05),
      Responsive.hPct(context, 0.01),
      Responsive.wPct(context, 0.05),
      Responsive.hPct(context, 0.008),
    ),
    child: Text(
      text.toUpperCase(),
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.bold,
        letterSpacing: 1.2,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );

  /// Trailing status for the About row (v1.7.5): live
  /// download state first — "Downloading… NN%" ticks with
  /// AppUpdater's progress (no % while the total is unknown);
  /// "Download complete" once the APK is verified; a failed
  /// download falls back to "Update available" so tapping
  /// retries. "Checking update…" + spinner while a check runs;
  /// "Update available" when one exists; green tick + "Latest
  /// version" when up to date; chevron when unknown. A method
  /// since v1.8.4 so the About row can be a [SettingsCardRow]
  /// value (an if/else chain cannot sit in a named argument).
  Widget _updateStatusTrailing() {
    final scheme = Theme.of(context).colorScheme;
    if (_updateDownloading) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              value: _updateProgressKnown ? _updateProgress : null,
              strokeWidth: 2,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            _updateProgressKnown
                ? 'Downloading… ${(_updateProgress * 100).round()}%'
                : 'Downloading…',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: scheme.primary,
            ),
          ),
        ],
      );
    }
    if (_updateDownloadComplete) {
      return const Text(
        'Download complete',
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.bold,
          color: AppColors.success,
        ),
      );
    }
    if (_checkingUpdate) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 6),
          Text(
            'Checking update…',
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        ],
      );
    }
    if (_updateInfo != null) {
      return Text(
        'Update available',
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.bold,
          color: scheme.primary,
        ),
      );
    }
    if (_updateUpToDate) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.check_circle_rounded,
            size: 18,
            color: AppColors.success,
          ),
          const SizedBox(width: 4),
          const Text(
            'Latest version',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: AppColors.success,
            ),
          ),
        ],
      );
    }
    return Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final avatarRadius = Responsive.wPct(
      context,
      0.27,
    ).clamp(84.0, 112.0).toDouble();
    final avatarUrl = _hasAvatar ? ApiClient().avatarUrl(_me) : null;
    return Scaffold(
      appBar: AppBar(
        // v1.7.3: toolbarHeight 56 -> 48 — the default 56px bar
        // holds ~14px of blank below the centred title, which
        // read as dead space between "Settings" and the DP.
        // 48px still fits the 20px title + QR action.
        toolbarHeight: 48,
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
            // Centred profile header (v1.6.8): big round photo
            // on top centre, display name under it, @username
            // under that — on the page background, no cramped
            // card box around them. No bio: removed in v1.6.8,
            // it was local-only and nobody else could ever see
            // it. Tapping the photo opens the full-screen viewer
            // (v1.1.24); the camera badge keeps the existing
            // change flow — the two are separate hit targets.
            // The pens edit the display name / @username inline.
            // No phone-number line: Buraq accounts have no number.
            _Entrance(
              index: 0,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  Responsive.horizontalPadding(context),
                  // v1.7.1: header top 3.0% -> 1.5%, bottom
                  // 2.0% -> 1.0% of height (dead-space cut; the
                  // DP itself is untouched — still big, centred).
                  // v1.7.3: top 1.5% -> 0.8%, bottom 1.0% -> 0.6%
                  // — the user's screenshot marked both as dead
                  // space. See the investigation note in the
                  // v1.7.3 report: the AppBar (now 48px) and the
                  // pens' hit-target rows were the other half
                  // of the marked gaps, not just this padding.
                  Responsive.hPct(context, 0.008),
                  Responsive.horizontalPadding(context),
                  Responsive.hPct(context, 0.006),
                ),
                child: Column(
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
                                  // v2.0.6: the saved file wins
                                  // offline, like every other screen.
                                  imageFile: _avatarFile,
                                  avatarKey: _me,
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
                                width: 3,
                              ),
                            ),
                            padding: const EdgeInsets.all(8),
                            child: Icon(
                              Icons.camera_alt_rounded,
                              size: 20,
                              color: scheme.onPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    // v1.7.1: DP -> name gap 1.8% -> 0.9% of height.
                    // v1.7.3: 0.9% -> 0.5%.
                    SizedBox(height: Responsive.hPct(context, 0.005)),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Flexible(
                          child: Text(
                            _displayName.isEmpty ? _me : _displayName,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: math.min(
                                Responsive.wPct(context, 0.06),
                                22.0,
                              ),
                              // v1.7.8: height 1.0 — the default
                              // line height added blank above and
                              // below the glyphs, which read as
                              // gap between name and @username.
                              height: 1.0,
                              fontWeight: FontWeight.bold,
                              color: scheme.onSurface,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        // v1.7.8: the pen is a plain icon with 2px
                        // vertical padding, NOT an IconButton —
                        // IconButton forces a 28px+ row, and that
                        // row height WAS the gap: ~3px under the
                        // 22px name + ~6px above the 16px
                        // @username (~9px between the glyphs,
                        // which is why v1.7.5's 28px pens still
                        // looked unchanged). Now each row is only
                        // as tall as its text, leaving ~2px
                        // between the glyphs. Icon size unchanged.
                        Tooltip(
                          message: 'Change display name',
                          child: GestureDetector(
                            onTap: _editDisplayName,
                            child: const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              child: Icon(Icons.edit_rounded, size: 18),
                            ),
                          ),
                        ),
                      ],
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Flexible(
                          child: Text(
                            '@$_me',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: math.min(
                                Responsive.wPct(context, 0.042),
                                16.0,
                              ),
                              // v1.7.8: height 1.0, same as the
                              // name above — the other half of
                              // the gap (see the name pen note).
                              height: 1.0,
                              color: scheme.onSurfaceVariant,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        // Username pen (v1.4.22): opens the
                        // change-username sheet with live
                        // availability. The display-name pen
                        // above edits the name, this one edits
                        // @username itself.
                        // v1.7.8: plain icon, not IconButton —
                        // same 28px-row fix as the name pen.
                        Tooltip(
                          message: 'Change username',
                          child: GestureDetector(
                            onTap: _editUsername,
                            child: const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              child: Icon(Icons.edit_outlined, size: 16),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            _sectionLabel('Appearance'),
            _Entrance(
              index: 1,
              child: SettingsCard(
                rows: [
                  // Dark mode (v1.1.23): the theme toggle as a row
                  // in the Appearance group. Same code path as the
                  // old AppBar button — themeController.setMode —
                  // the Switch (and tapping the row) just flips it.
                  SettingsCardRow(
                    icon: Icons.dark_mode_rounded,
                    title: 'Dark mode',
                    subtitle: 'Light or dark theme',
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
                      final isDark =
                          Theme.of(context).brightness == Brightness.dark;
                      widget.themeController.setMode(
                        isDark ? AppThemeMode.light : AppThemeMode.dark,
                      );
                    },
                  ),
                ],
              ),
            ),
            _sectionLabel('Chat'),
            _Entrance(
              index: 2,
              child: SettingsCard(
                rows: [
                  SettingsCardRow(
                    icon: Icons.lock_rounded,
                    title: 'App lock',
                    subtitle: 'Lock Tabut with a password',
                    trailing: Switch(
                      value: _appLock,
                      onChanged: _onAppLockToggle,
                    ),
                  ),
                  if (_appLock)
                    SettingsCardRow(
                      icon: Icons.timer_rounded,
                      title: 'Lock after',
                      trailing: Text(
                        AppLockService.delayLabel(
                          AppLockService.instance.lockDelaySeconds,
                        ),
                        style: TextStyle(
                          fontSize: math.min(
                            Responsive.wPct(context, 0.038),
                            14.0,
                          ),
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      onTap: _pickLockDelay,
                    ),
                  if (_appLock)
                    SettingsCardRow(
                      icon: Icons.password_rounded,
                      title: 'Change app-lock password',
                      trailing: Icon(
                        Icons.chevron_right_rounded,
                        color: scheme.onSurfaceVariant,
                      ),
                      onTap: _changeAppLockPassword,
                    ),
                ],
              ),
            ),
            // Devices (v1.7.4): "Link a device" opens the
            // Linked devices modal — Add new device (scanner)
            // on top, the list of logged-in devices below.
            // Its own group after Chat, before About.
            _sectionLabel('Devices'),
            _Entrance(
              index: 3,
              child: SettingsCard(
                rows: [
                  SettingsCardRow(
                    icon: Icons.devices_rounded,
                    title: 'Link a device',
                    subtitle: 'See where you\'re logged in',
                    trailing: Icon(
                      Icons.chevron_right_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                    onTap: _openLinkedDevices,
                  ),
                ],
              ),
            ),
            _sectionLabel('About'),
            _Entrance(
              index: 4,
              child: SettingsCard(
                rows: [
                  // Live update-status row (v1.1.22, v1.1.25,
                  // v1.1.35, v1.4.4, v1.7.5): the real Buraq app icon
                  // left, the app name + version in the middle, live
                  // status on the right — "Checking update…" +
                  // spinner only while a check is running, GREEN
                  // tick + "Latest version" when up to date, app
                  // blue "Update available" when an update exists,
                  // chevron when unknown. v1.7.5: while the row's
                  // update is downloading the row shows
                  // "Downloading… NN%" LIVE (same AppUpdater
                  // downloadChanged stream the dialog shows, with
                  // a determinate ring when the total is known) —
                  // never a stale "Update available" mid-download;
                  // when it finishes the row says "Download
                  // complete" (green, tap opens the Install
                  // dialog); a failed download falls back to
                  // "Update available" so tapping retries. The
                  // downloading/complete states come FIRST, so a
                  // check running at the same time never hides
                  // the live % behind the "Checking" spinner.
                  // Checks automatically when Settings opens;
                  // tapping re-checks and opens the update dialog
                  // ONLY when an update is available — never when
                  // up to date.
                  SettingsCardRow(
                    // Bare logo (v1.6.16): no white circle, no
                    // background — just the mark. White variant in
                    // dark theme, black in light. The card sizes
                    // it to the icon-tile box (v1.8.4).
                    leading: SvgPicture.asset(
                      Theme.of(context).brightness == Brightness.dark
                          ? 'assets/app_logo_white.svg'
                          : 'assets/app_logo.svg',
                    ),
                    title: 'Tabut',
                    titleSize: 14,
                    subtitle: 'v$_appVersion',
                    subtitleSize: 11,
                    trailing: _updateStatusTrailing(),
                    onTap: _openUpdateSheet,
                  ),
                  // Developer Contact (v1.6.8, renamed v1.7.3;
                  // the globe icon became the </> code icon):
                  // replaces the v1.4.5 contact card. Tap opens
                  // the site in the default browser.
                  SettingsCardRow(
                    icon: Icons.code_rounded,
                    title: 'Developer Contact',
                    subtitle: 'masudibnbelat.vercel.app',
                    trailing: Icon(
                      Icons.open_in_new_rounded,
                      size: 20,
                      color: scheme.onSurfaceVariant,
                    ),
                    onTap: _openDeveloperWebsite,
                  ),
                ],
              ),
            ),
            _sectionLabel('Account'),
            _Entrance(
              index: 5,
              child: SettingsCard(
                rows: [
                  // Recovery words (v1.8.8): the 1-3 words that
                  // reset the account password AND the Black Hole
                  // PIN. The subtitle never shows the words —
                  // only "Set" vs "Not set" (or a hint while the
                  // status is still loading).
                  SettingsCardRow(
                    icon: Icons.key_rounded,
                    title: 'Recovery words',
                    subtitle: _wordsSet == null
                        ? '1-3 words to reset your password'
                        : _wordsSet!
                        ? 'Set'
                        : 'Not set',
                    trailing: Icon(
                      Icons.chevron_right_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                    onTap: _openRecoveryWords,
                  ),
                  SettingsCardRow(
                    icon: Icons.logout_rounded,
                    title: 'Log out',
                    subtitle: 'Sign out of Tabut on this phone',
                    danger: true,
                    onTap: _confirmLogout,
                  ),
                  // Delete account: permanent — the sheet verifies
                  // with the secret words, the server deletes the
                  // account, then the phone wipes its local data
                  // and signs out to welcome. Last row: the most
                  // destructive action sits at the bottom.
                  SettingsCardRow(
                    icon: Icons.delete_forever_rounded,
                    title: 'Delete account',
                    subtitle: 'Permanently delete your account',
                    danger: true,
                    onTap: _openDeleteAccount,
                  ),
                ],
              ),
            ),
            // v1.7.1: list bottom spacer 3.0% -> 1.5% of height.
            SizedBox(height: Responsive.hPct(context, 0.015)),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    AppUpdater.instance.downloadChanged.removeListener(_onUpdaterChanged);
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
