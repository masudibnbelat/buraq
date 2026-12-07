import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/api_config.dart';
import '../models/models.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/avatar_cache.dart';
import '../services/call_service.dart';
import '../services/chat_mute.dart';
import '../services/chat_pins.dart';
import '../services/chat_service.dart';
import '../services/disappearing_timer.dart';
import '../services/friend_requests.dart';
import '../widgets/chat_sheets.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import 'avatar_viewer.dart';
import 'black_hole_screen.dart';
import 'calls_screen.dart';
import 'chat_screen.dart';

/// Profile — view-first, Signal-style. Layout, top to bottom:
/// big circular picture (photo when the server has one, otherwise
/// the assigned built-in illustration), display name with a pen,
/// @username, then
/// (visitors only) round Message / Audio / Video buttons, then
/// Copy link + Share for the invite link (the QR code itself is
/// behind the top-right QR icon, v1.1.35). Your own profile keeps
/// the Name and About edit rows below that.
///
/// The pen on your own profile edits the server display name
/// (everyone sees it); the pen on someone else's profile renames
/// them on this phone only — the same local rename as the chat
/// 3-dot menu, stored under the same prefs key. Removed on purpose:
/// Safety-number chip (Phase 3, not needed here), the separate
/// Username card (the @username is already under the name), Log out
/// and the App card (both live in Settings).
///
/// Bio removed in v1.6.8: it was local-only (the server profile
/// has no bio field), so nobody else could ever see it. Open it by
/// tapping a chat header avatar.
class ProfileScreen extends StatefulWidget {
  const ProfileScreen({
    super.key,
    this.username,
    this.fromChat = false,
    this.initialAvatarUrl,
    this.initialAvatarPath,
  });
  final String? username;

  /// True when opened from a chat (v1.6.23): tapping a pinned
  /// message pops back to that chat with the message id, so the
  /// chat can scroll to it. Otherwise the chat opens fresh with
  /// the jump instead.
  final bool fromChat;

  /// Photo seed for the first paint (v1.9.10): Home / the chat
  /// already know whether this contact has a photo and where the
  /// saved file is — passing it in means the DP shows the real
  /// photo at once instead of flashing the built-in illustration
  /// until getProfile returns. Null = unknown: the screen seeds
  /// from the local AvatarCache file instead, and shows a neutral
  /// placeholder while neither is resolved.
  final String? initialAvatarUrl;
  final String? initialAvatarPath;

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

/// Neutral avatar placeholder (v1.9.10): a plain themed circle
/// shown while a profile does not yet know whether the contact
/// has a photo — so the first paint never flashes the wrong
/// built-in illustration for a contact who actually has one.
/// A contact with no photo shows their illustration as soon as
/// the fetch (or seed) confirms it.
class _AvatarPlaceholder extends StatelessWidget {
  const _AvatarPlaceholder({required this.radius});
  final double radius;

  @override
  Widget build(BuildContext context) {
    return CircleAvatar(
      radius: radius,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
    );
  }
}

class _ProfileScreenState extends State<ProfileScreen> {
  static const _displayNameKey = 'display_name_v1';
  String _displayName = '';
  bool _loading = false;

  /// Visitor-only local rename (same prefs key as the chat 3-dot
  /// menu's rename). Null = no local rename: the server name shows.
  String? _localDisplayName;

  /// Chat settings moved here from the chat 3-dot menu (v1.1.14):
  /// disappearing time (seconds, 0 = Off). Same prefs key the
  /// chat screen uses, so a change here takes effect the next
  /// time the chat opens. (Chat accent was removed in v1.1.35 —
  /// every chat uses the default Buraq blue.)
  int _disappearingSecs = 0;

  /// Disappearing-timer changes arriving from the peer (v1.6.0).
  StreamSubscription<Map<String, dynamic>>? _disappearingSub;

  /// Pinned-message count for the Pinned messages row (v1.6.23).
  /// -1 = still loading (the row shows no subtitle until then).
  int _pinnedCount = -1;

  /// Muted 1-1 chat (v1.9.3): the mute bell in the action row
  /// reads and writes this — the local per-chat store Home
  /// gates notifications on (ChatMute, the 1-1 twin of
  /// GroupMeta.muted). The old 'Mute chat' card row is gone
  /// (v1.9.9) — the bell above is the only mute control.
  bool _muted = false;

  /// Buddy (friend) state for the visitor (v2.0.4): the Add
  /// Buddy pill below the action row. Mirrors the member
  /// modal's logic — same request envelope, same store.
  bool _isFriend = false;
  bool _hasOutgoing = false;
  bool _hasIncoming = false;
  bool _requestSent = false;
  bool _sendingRequest = false;

  String get _chatId => 'live-$_username';

  String get _disappearingLabel {
    if (_disappearingSecs <= 0) return 'Off';
    final secs = _disappearingSecs;
    if (secs < 60) return '$secs second${secs == 1 ? '' : 's'}';
    if (secs < 3600) {
      final m = secs ~/ 60;
      return '$m minute${m == 1 ? '' : 's'}';
    }
    if (secs < 86400) {
      final h = secs ~/ 3600;
      return '$h hour${h == 1 ? '' : 's'}';
    }
    final d = secs ~/ 86400;
    return '$d day${d == 1 ? '' : 's'}';
  }

  /// True when the server says this user has a profile photo.
  /// The photo URL is only used then — otherwise the assigned
  /// built-in illustration shows (a 404 URL would load nothing).
  bool _hasAvatar = false;

  /// Saved photo file from the seed (ChatItem / AvatarCache).
  /// Wins over the network URL in UserAvatar — the offline path.
  String? _avatarPath;

  /// Whether the photo question is answered yet (v1.9.10): true
  /// once a seed applied or the profile fetch returned. While
  /// false the DP shows a neutral placeholder circle — never the
  /// built-in illustration, which would be the wrong picture for
  /// a contact who actually has a photo.
  bool _avatarKnown = false;

  /// The saved photo as a File for UserAvatar (null = no saved
  /// photo — it falls back to the network URL, then the
  /// illustration).
  File? get _avatarFile => _avatarPath != null ? File(_avatarPath!) : null;

  /// Name shown everywhere on this page: a local rename (visitor)
  /// wins, otherwise the server display name, otherwise the username.
  String get _shownName {
    final n = _localDisplayName ?? _displayName;
    return n.isEmpty ? _username : n;
  }

  String get _ownUsername => AuthService.instance.username ?? '';
  String get _username => widget.username == null || widget.username!.isEmpty
      ? _ownUsername
      : widget.username!;
  bool get _isMine => _username == _ownUsername;

  /// QR payload (v2.0.6): the https invite link
  /// `${ApiConfig.baseUrl}/invite/<username>` — the server serves a
  /// real invite page at that URL (server 1.1.1), so the QR works in
  /// a browser too, and the app parses it back to the username
  /// (`parseBuraqUserLink` in qr_view_screen.dart). One link
  /// everywhere: this modal, the full-screen QR view and the
  /// invite sheet all encode the same URL.
  String get _qrData => '${ApiConfig.baseUrl}/invite/$_username';

  @override
  void initState() {
    super.initState();
    _displayName = _username;
    // Photo seed (v1.9.10): apply the caller's ChatItem seed
    // synchronously, BEFORE the first paint — the DP then shows
    // the real photo at once. Without a caller seed, seed from
    // the saved file on disk instead (async, but a local read).
    final seedPath = widget.initialAvatarPath;
    final seedUrl = widget.initialAvatarUrl;
    if (seedPath != null && seedPath.isNotEmpty) {
      _avatarPath = seedPath;
      _hasAvatar = true;
      _avatarKnown = true;
    } else if (seedUrl != null && seedUrl.isNotEmpty) {
      _hasAvatar = true;
      _avatarKnown = true;
    } else {
      _seedAvatarFromCache();
    }
    if (_isMine) {
      _loadOwnProfile();
    } else {
      _loadVisitorProfile();
    }
    // Buddy state seed (v2.0.4): the store is loaded at app
    // start (main.dart), so the in-memory sets are already the
    // truth — read them synchronously so a friend's profile
    // never flashes the Add Buddy pill. _loadVisitorProfile
    // re-reads them after await load() as the async backstop.
    if (!_isMine) {
      final store = FriendRequestStore.instance;
      _isFriend = store.isAccepted(_username);
      _hasOutgoing = store.isOutgoingPending(_username);
      _hasIncoming = store.hasIncoming(_username);
    }
    // Disappearing-timer sync (v1.6.0): if the peer changes the
    // timer while this profile is open, refresh the row at once.
    // The service already saved the prefs value. Next open
    // re-reads prefs anyway, so this is live-refresh only.
    _disappearingSub = ChatService.instance.disappearingChanged.listen((e) {
      if (!mounted || e['chatId'] != _chatId) return;
      setState(() => _disappearingSecs = e['seconds'] as int? ?? 0);
    });
    _loadPinnedCount();
  }

  @override
  void dispose() {
    _disappearingSub?.cancel();
    super.dispose();
  }

  /// Seed the photo from the saved file on disk (v1.9.10): when
  /// the caller had no ChatItem to seed from (QR scan, search),
  /// the local AvatarCache file is the fastest truth — a disk
  /// read, not a network fetch. If it exists, the first paint
  /// after it lands shows the real photo; while it is still
  /// resolving the DP shows the neutral placeholder, never the
  /// illustration.
  Future<void> _seedAvatarFromCache() async {
    final path = await AvatarCache.instance.localPath(_username);
    if (!mounted) return;
    if (path != null && path.isNotEmpty) {
      setState(() {
        _avatarPath = path;
        _hasAvatar = true;
        _avatarKnown = true;
      });
    }
  }

  /// Keep the saved photo file in step with the server truth
  /// (v1.9.10). Called only after a SUCCESSFUL profile fetch —
  /// never when the fetch failed (offline says nothing about the
  /// photo). A photo the server no longer has clears the stale
  /// seed and its file; a photo this phone has no file for yet is
  /// downloaded in the background so the NEXT open seeds from
  /// disk at once.
  void _syncAvatarCache(bool hasAvatar) {
    if (!hasAvatar) {
      if (_avatarPath != null) {
        setState(() => _avatarPath = null);
      }
      unawaited(AvatarCache.instance.refresh(_username, false));
      return;
    }
    if (_avatarPath == null) {
      unawaited(
        AvatarCache.instance.refresh(_username, true).then((path) {
          if (path != null && mounted) {
            setState(() => _avatarPath = path);
          }
        }),
      );
    }
  }

  Future<void> _loadOwnProfile() async {
    final prefs = await SharedPreferences.getInstance();
    final savedName = prefs.getString(_displayNameKey);
    if (!mounted) return;
    setState(() {
      if (savedName != null && savedName.trim().isNotEmpty) {
        _displayName = savedName;
      }
    });
    // Server is the source of truth for the name everyone else
    // sees — refresh the local cache from it, so a name changed on
    // another device (or the one saved here) shows up everywhere
    // this phone displays it. Local cache stays the fallback.
    try {
      final data = await ApiClient().getProfile(_username);
      final remote = data['display_name'] as String?;
      if (remote != null && remote.trim().isNotEmpty) {
        await prefs.setString(_displayNameKey, remote);
        if (mounted) setState(() => _displayName = remote);
      }
      if (mounted) {
        final hasAvatar = data['has_avatar'] as bool? ?? false;
        setState(() {
          _hasAvatar = hasAvatar;
          _avatarKnown = true;
        });
        _syncAvatarCache(hasAvatar);
      }
    } catch (_) {
      // Offline — the seed (if any) stands; mark the photo known
      // so the placeholder does not stay forever.
      if (mounted) setState(() => _avatarKnown = true);
    }
  }

  Future<void> _loadVisitorProfile() async {
    setState(() => _loading = true);
    // Buddy state (v2.0.4): the request store is the source of
    // truth for friend / pending — re-read after load() so a
    // request accepted or declined elsewhere is reflected here.
    await FriendRequestStore.instance.load();
    if (mounted) {
      final store = FriendRequestStore.instance;
      setState(() {
        _isFriend = store.isAccepted(_username);
        _hasOutgoing = store.isOutgoingPending(_username);
        _hasIncoming = store.hasIncoming(_username);
      });
    }
    final prefs = await SharedPreferences.getInstance();
    final secs = prefs.getInt('chat_disappearing_secs_$_chatId') ?? 0;
    // Chat accent REMOVED (v1.1.35): delete any colour an older
    // build saved, so it can never come back.
    await prefs.remove('chat_accent_$_chatId');
    // Muted 1-1 chat (v1.9.3): same local per-chat store Home
    // gates notifications on.
    final muted = await ChatMute.isMuted(_username);
    if (mounted) {
      setState(() {
        _disappearingSecs = secs;
        _muted = muted;
      });
    }
    // A local rename (from the chat menu or this screen) wins over
    // the server name — same rule as the chat header.
    final local = prefs.getString(
      '${ChatScreen.displayNameKeyPrefix}$_username',
    );
    if (mounted && local != null && local.isNotEmpty) {
      setState(() => _localDisplayName = local);
    }
    try {
      final data = await ApiClient().getProfile(_username);
      if (!mounted) return;
      final remote = data['display_name'] as String?;
      final hasAvatar = data['has_avatar'] as bool? ?? false;
      setState(() {
        _hasAvatar = hasAvatar;
        _avatarKnown = true;
        if (remote != null && remote.trim().isNotEmpty) {
          _displayName = remote;
        }
      });
      _syncAvatarCache(hasAvatar);
    } catch (_) {
      // Offline or unknown user — the username itself is the name,
      // and the seed (if any) stands. Mark the photo known so the
      // placeholder does not stay forever; the illustration is the
      // fallback only once loading has definitively failed.
      if (mounted) setState(() => _avatarKnown = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// Edit dialog input — the same light outline border the outlined
  /// buttons have, primary ring on focus.
  InputDecoration _editDecoration(BuildContext context, String hint) {
    final scheme = Theme.of(context).colorScheme;
    OutlineInputBorder border(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: color, width: width),
        );
    return InputDecoration(
      hintText: hint,
      border: border(scheme.outlineVariant),
      enabledBorder: border(scheme.outlineVariant),
      focusedBorder: border(scheme.primary, 1.5),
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
    final result = await showDialog<String?>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: maxLength,
          maxLines: maxLines,
          decoration: _editDecoration(ctx, hint),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          // v1.7.0: shared pill — primary (confirm side;
          // Cancel stays a quiet TextButton).
          BuraqPillButton(
            label: 'Save',
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            variant: BuraqPillVariant.primary,
          ),
        ],
      ),
    );
    ctrl.dispose();
    return result;
  }

  Future<void> _editName() async {
    final result = await _askEdit(
      context,
      title: 'Display name',
      initial: _displayName,
      hint: 'Your name',
      maxLength: 32,
    );
    if (result == null || result.isEmpty || !mounted) return;
    // Server first (everyone sees it), local-only fallback when the
    // server is unreachable — said plainly in the snack.
    var synced = false;
    final token = AuthService.instance.token;
    if (token != null) {
      try {
        final saved = await ApiClient().setDisplayName(token, result);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_displayNameKey, saved);
        if (mounted) setState(() => _displayName = saved);
        synced = true;
      } on ApiException catch (_) {
        synced = false;
      }
    }
    if (!synced) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_displayNameKey, result);
      if (mounted) setState(() => _displayName = result);
    }
    if (mounted) {
      showInfoSnack(
        context,
        synced
            ? 'Display name updated.'
            : 'Saved on this phone only (server unreachable).',
      );
    }
  }

  /// Rename this person on this phone only (visitor profiles).
  /// Same dialog and same prefs key as the chat 3-dot menu's
  /// rename, so a rename made here shows in the chat header and
  /// Home, and vice versa. Reset restores the server name. The
  /// server name is never touched — you cannot rename someone
  /// else's account.
  Future<void> _editLocalDisplayName() async {
    final ctrl = TextEditingController(text: _shownName);
    // (v1.6.8) Bottom sheet in the New chat sheet's language —
    // was a centred AlertDialog. Same return contract (trimmed
    // name, '' = Reset, null = Cancel) and same 32-char limit;
    // isScrollControlled + viewInsets padding keep the input and
    // Save visible above the keyboard.
    final result = await showModalBottomSheet<String?>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            12,
            20,
            24 + MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _sheetHandle(ctx),
                const SizedBox(height: 20),
                _sheetHeader(
                  ctx,
                  'Display name',
                  'Only on this phone — @$_username stays the same.',
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  maxLength: 32,
                  decoration: _editDecoration(ctx, _username),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, ''),
                      child: const Text('Reset'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('Cancel'),
                    ),
                    const SizedBox(width: 8),
                    // v1.7.0: shared pill — primary, expanded.
                    BuraqPillButton(
                      label: 'Save',
                      onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
                      variant: BuraqPillVariant.primary,
                      expanded: true,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    ctrl.dispose();
    if (result == null || !mounted) return;
    final prefs = await SharedPreferences.getInstance();
    final key = '${ChatScreen.displayNameKeyPrefix}$_username';
    if (result.isEmpty) {
      await prefs.remove(key);
      setState(() => _localDisplayName = null);
    } else {
      await prefs.setString(key, result);
      setState(() => _localDisplayName = result);
    }
  }

  /// Bottom-sheet scaffolding in the New chat sheet's visual
  /// language (v1.6.8): rounded top (28), drag handle, big cards
  /// with a blue-tinted icon square, title + subtitle, chevron —
  /// the same tile as home_screen _newSheetTile / stories
  /// _addSheetTile, so every sheet in the app matches.
  Widget _sheetHandle(BuildContext ctx) => Center(
    child: Container(
      width: 40,
      height: 4,
      decoration: BoxDecoration(
        color: Theme.of(ctx).colorScheme.outlineVariant,
        borderRadius: BorderRadius.circular(2),
      ),
    ),
  );

  Widget _sheetHeader(BuildContext ctx, String title, String subtitle) {
    final scheme = Theme.of(ctx).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w700,
            color: scheme.onSurface,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          subtitle,
          style: TextStyle(fontSize: 14, color: scheme.onSurfaceVariant),
        ),
      ],
    );
  }

  /// One big tile — the New chat sheet tile, plus a selected
  /// state: filled card + blue check instead of the chevron, so
  /// the current choice is unmistakable at a glance.
  Widget _sheetTile(
    BuildContext ctx, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    bool selected = false,
  }) {
    final scheme = Theme.of(ctx).colorScheme;
    final tileSize = math.min(Responsive.wPct(ctx, 0.13), 52.0);
    return PressScale(
      child: Material(
        color: selected ? scheme.primaryContainer : scheme.surfaceContainerHigh,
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
                if (selected)
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: scheme.primary,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.check_rounded,
                      size: 18,
                      color: scheme.onPrimary,
                    ),
                  )
                else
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

  /// Disappearing messages for this person's chat: presets +
  /// any custom duration. Messages are really deleted from this
  /// phone when the timer runs out (the chat screen prunes them).
  Future<void> _showDisappearing() async {
    const options = <String, int>{
      'Off': 0,
      '5 seconds': 5,
      '30 seconds': 30,
      '1 minute': 60,
      '5 minutes': 300,
      '1 hour': 3600,
      '8 hours': 8 * 3600,
      '1 day': 86400,
      '7 days': 7 * 86400,
    };
    // (v1.6.8) Bottom sheet in the New chat sheet's language —
    // was a centred SimpleDialog with plain rows. Same return
    // contract (seconds, -1 = custom, null = dismissed).
    final isCustom =
        _disappearingSecs > 0 && !options.containsValue(_disappearingSecs);
    final picked = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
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
              _sheetHandle(ctx),
              const SizedBox(height: 20),
              _sheetHeader(
                ctx,
                'Delete message',
                'Messages delete themselves after this long.',
              ),
              const SizedBox(height: 16),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      ...options.entries.map((e) {
                        final i = options.keys.toList().indexOf(e.key);
                        final label = e.key;
                        return SlideFadeIn(
                          delay: Duration(
                            milliseconds: 40 + (i.clamp(0, 8) * 30),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: _sheetTile(
                              ctx,
                              icon: e.value == 0
                                  ? Icons.timer_off_rounded
                                  : Icons.timer_rounded,
                              title: label,
                              subtitle: e.value == 0
                                  ? 'Messages stay until you delete them'
                                  : 'Deletes $label after sending',
                              selected: _disappearingSecs == e.value,
                              onTap: () => Navigator.pop(ctx, e.value),
                            ),
                          ),
                        );
                      }),
                      SlideFadeIn(
                        delay: const Duration(milliseconds: 310),
                        child: _sheetTile(
                          ctx,
                          icon: Icons.more_time_rounded,
                          title: 'Custom time…',
                          subtitle: isCustom
                              ? 'Current: $_disappearingLabel'
                              : 'Pick any duration',
                          selected: isCustom,
                          onTap: () => Navigator.pop(ctx, -1),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked == null) return;
    var secs = picked;
    if (secs < 0) {
      secs = await _pickCustomDuration() ?? -1;
      if (secs < 0) return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('chat_disappearing_secs_$_chatId', secs);
    // v2.0.6: the Home row tag + the open chat badge update live.
    DisappearingTimers.set(_chatId, secs);
    if (!mounted) return;
    setState(() => _disappearingSecs = secs);
    // Sync to the peer (v1.6.0, 1-1 only): the envelope carries the
    // seconds in its text; the peer's ChatService applies it with
    // no bubble and never sends one back, so this cannot loop.
    // Own profile has no peer (and this row is visitor-only), and
    // groups never open this screen, so no group guard is needed.
    if (!_isMine) {
      ChatService.instance.sendDisappearing(
        toUsername: _username,
        seconds: secs,
      );
    }
    showInfoSnack(
      context,
      'Messages disappear $_disappearingLabel after they are sent.',
    );
  }

  /// Custom duration: any number + Seconds / Minutes / Hours / Days.
  /// (v1.6.8) Bottom sheet in the New chat sheet's language — was
  /// a centred AlertDialog. Same return contract (seconds, null =
  /// cancelled/invalid), same units, same quick chips.
  Future<int?> _pickCustomDuration() async {
    final ctrl = TextEditingController();
    var unit = 'Minutes';
    const units = ['Seconds', 'Minutes', 'Hours', 'Days'];
    final result = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            12,
            20,
            24 + MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: SingleChildScrollView(
            child: StatefulBuilder(
              builder: (ctx, setDialogState) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _sheetHandle(ctx),
                  const SizedBox(height: 20),
                  _sheetHeader(
                    ctx,
                    'Custom time',
                    'Pick any duration — messages delete after this long.',
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: ctrl,
                    autofocus: true,
                    keyboardType: TextInputType.number,
                    decoration: _editDecoration(ctx, 'e.g. 10'),
                  ),
                  const SizedBox(height: 12),
                  DropdownButton<String>(
                    value: unit,
                    isExpanded: true,
                    items: units
                        .map((u) => DropdownMenuItem(value: u, child: Text(u)))
                        .toList(),
                    onChanged: (v) =>
                        setDialogState(() => unit = v ?? 'Minutes'),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      _quickChip(ctx, '1 second', 1),
                      _quickChip(ctx, '1 minute', 60),
                      _quickChip(ctx, '10 minutes', 600),
                      _quickChip(ctx, '5 hours', 5 * 3600),
                      _quickChip(ctx, '10 hours', 10 * 3600),
                      _quickChip(ctx, '24 hours', 86400),
                      _quickChip(ctx, '15 days', 15 * 86400),
                      _quickChip(ctx, '30 days', 30 * 86400),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('Cancel'),
                      ),
                      const SizedBox(width: 12),
                      // v1.7.0: shared pill — primary, expanded.
                      BuraqPillButton(
                        label: 'Set',
                        onPressed: () {
                          final n = int.tryParse(ctrl.text.trim());
                          if (n == null || n <= 0) {
                            Navigator.pop(ctx);
                            return;
                          }
                          final mult = switch (unit) {
                            'Seconds' => 1,
                            'Hours' => 3600,
                            'Days' => 86400,
                            _ => 60,
                          };
                          Navigator.pop(ctx, n * mult);
                        },
                        variant: BuraqPillVariant.primary,
                        expanded: true,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    ctrl.dispose();
    return result;
  }

  Widget _quickChip(BuildContext ctx, String label, int secs) =>
      ActionChip(label: Text(label), onPressed: () => Navigator.pop(ctx, secs));

  void _openChat() {
    final chat = ChatItem(
      id: 'live-$_username',
      name: _shownName,
      username: _username,
      lastMessage: '',
      time: DateTime.now(),
      avatarColor: Colors.teal,
    );
    // Black Hole (v2.7.2): the Message button is a route into
    // the chat — a hidden contact goes through the PIN gate.
    unawaited(
      openChatWithHiddenGate(
        context,
        chat,
        open: (c) async {
          await Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => ChatScreen(chat: c)),
          );
        },
      ),
    );
  }

  /// Pinned-message count for the Pinned messages row (v1.6.23).
  /// Own profile has no chat, so the row stays hidden there.
  Future<void> _loadPinnedCount() async {
    if (_isMine) return;
    final pins = await ChatPins.load(_chatId);
    if (mounted) setState(() => _pinnedCount = pins.pins.length);
  }

  /// Pinned-messages modal (v1.6.23): tap a pinned message to
  /// jump to it in the chat. From a chat, pop back with the id;
  /// from anywhere else, open the chat and land on it there.
  Future<void> _showPinned() async {
    final jumpId = await showPinnedMessagesSheet(
      context,
      chatId: _chatId,
      isGroup: false,
    );
    await _loadPinnedCount();
    if (jumpId == null || jumpId.isEmpty || !mounted) return;
    if (widget.fromChat) {
      Navigator.pop(context, jumpId);
    } else {
      final chat = ChatItem(
        id: _chatId,
        name: _shownName,
        username: _username,
        lastMessage: '',
        time: DateTime.now(),
        avatarColor: Colors.teal,
      );
      // Black Hole (v2.7.2): jumping into the chat from a pinned
      // message is a route into the chat — same PIN gate.
      await openChatWithHiddenGate(
        context,
        chat,
        open: (c) async {
          await Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) =>
                  ChatScreen(chat: c, initialJumpMessageId: jumpId),
            ),
          );
        },
      );
    }
  }

  /// Media-and-Files modal (v1.6.23): Photos | Videos |
  /// Documents | Links for this chat.
  Future<void> _showMediaFiles() async {
    await showMediaFilesSheet(context, chatId: _chatId);
  }

  /// QR code modal (v1.1.35): the QR code is no longer inline on
  /// the profile page — the top-right QR icon opens this bottom
  /// sheet with the SAME code (buraq://user/<username>) plus the
  /// Copy link / Share actions.
  void _showQrModal() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // v1.6.9: username ONLY above the QR — the display
              // name is gone (the header already shows it, and the
              // QR is what carries the username).
              Text(
                '@$_username',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: Theme.of(context).colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: QrImageView(
                  data: _qrData,
                  version: QrVersions.auto,
                  size: 200,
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
              // v1.7.0: the shared pill component — Copy
              // neutral, Share primary.
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  BuraqPillButton(
                    icon: Icons.copy_rounded,
                    label: 'Copy link',
                    onPressed: () {
                      Navigator.pop(ctx);
                      _copyLink();
                    },
                    variant: BuraqPillVariant.neutral,
                  ),
                  SizedBox(width: Responsive.wPct(context, 0.033)),
                  BuraqPillButton(
                    icon: Icons.share_rounded,
                    label: 'Share',
                    onPressed: () {
                      Navigator.pop(ctx);
                      _share();
                    },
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

  void _copyLink() {
    Clipboard.setData(ClipboardData(text: _qrData));
    showInfoSnack(context, 'Invite link copied.');
  }

  /// Voice or video call to this person (visitor profiles only).
  /// Same path as the chat screen's call buttons.
  Future<void> _startCall({required bool isVideo}) async {
    final ok = await CallService.instance.startCall(
      peerUsername: _username,
      peerDisplayName: _shownName,
      isVideo: isVideo,
    );
    if (!ok) {
      if (mounted) {
        // lastError carries the real reason (v1.1.24): 'No
        // connection…', 'Camera unavailable…', or the generic
        // mic/camera fallback — see chat_screen.dart _startCall.
        showInfoSnack(
          context,
          CallService.instance.lastError.isEmpty
              ? 'Could not start the call. Check mic/camera permission.'
              : CallService.instance.lastError,
        );
      }
      return;
    }
    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CallScreen()),
    );
  }

  void _share() {
    SharePlus.instance.share(
      ShareParams(text: 'Chat with me on Tabut: $_qrData'),
    );
  }

  /// One round action button with a label under it (visitor
  /// profile): Message / Audio call / Video call / Mute. The
  /// member profile modal uses the same [ProfileActionButton]
  /// widget. [filled] is the bell's muted state (primary
  /// background, like the group's filled bell).
  Widget _actionButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool filled = false,
  }) => ProfileActionButton(
    icon: icon,
    label: label,
    onTap: onTap,
    filled: filled,
  );

  /// Mute bell (v1.9.9): the 4th round action button under the
  /// name — the ONLY mute control (the 'Mute chat' card row was
  /// removed — the bell above already does it, like Group info
  /// v1.9.8). Toggles the same ChatMute store Home gates
  /// notifications on; filled primary + slashed bell = muted.
  Future<void> _toggleMute() async {
    final next = !_muted;
    await ChatMute.setMuted(_username, next);
    if (mounted) setState(() => _muted = next);
  }

  /// Send a buddy (friend) request (v2.0.4): the same 'request'
  /// envelope a first message sends — it arrives in their Request
  /// filter with Accept / Delete, exactly like the member modal's
  /// request and a request sent from a chat.
  Future<void> _sendBuddyRequest() async {
    if (_sendingRequest) return;
    setState(() => _sendingRequest = true);
    try {
      ChatService.instance.send(
        toUsername: _username,
        text: "Hi! I'd like to add you as a buddy.",
        kind: 'request',
      );
      await FriendRequestStore.instance.markOutgoing(_username);
      if (!mounted) return;
      setState(() {
        _requestSent = true;
        _hasOutgoing = true;
        _sendingRequest = false;
      });
      showInfoSnack(context, 'Buddy request sent.');
    } catch (_) {
      if (!mounted) return;
      setState(() => _sendingRequest = false);
      showInfoSnack(context, 'Could not send the request. Try again.');
    }
  }

  /// Remove Buddy (v2.0.6): the Buddy pill on a friend's profile
  /// asks first — the confirmation modal the user asked for — and
  /// confirming removes them from the Buddy List at once. The page
  /// stays open so the pill flips back to Add Buddy.
  Future<void> _removeBuddy() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove Buddy?'),
        content: Text('@$_username will no longer be in your Buddy List.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          BuraqPillButton(
            label: 'Remove Buddy',
            onPressed: () => Navigator.pop(ctx, true),
            variant: BuraqPillVariant.danger,
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    await FriendRequestStore.instance.removeContact(_username);
    if (!mounted) return;
    setState(() {
      _isFriend = false;
      _hasOutgoing = false;
      _requestSent = false;
    });
    showInfoSnack(context, 'Buddy removed.');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final username = _username;
    // Main DP (v1.9.9): much bigger than the old 13%-capped
    // radius (was ~47 px radius / 94 px across on a 360 px
    // phone) — the diameter is 40% of the screen width,
    // clamped to 128–180 px across, so the photo is the hero
    // of the page.
    final avatarRadius = (Responsive.widthOf(context) * 0.20).clamp(64.0, 90.0);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Profile'),
        actions: [
          // QR code (v1.1.35): no longer shown inline on this
          // page — it lives behind this top-right icon, which
          // opens a modal with the same QR code (same value,
          // buraq://user/<username>).
          IconButton(
            icon: const Icon(Icons.qr_code_rounded),
            tooltip: 'QR code',
            onPressed: _showQrModal,
          ),
        ],
      ),
      body: ResponsiveCenter(
        maxWidth: 600,
        child: ListView(
          padding: EdgeInsets.symmetric(
            vertical: Responsive.heightOf(context) * 0.02,
          ),
          children: [
            Center(
              child: Column(
                children: [
                  // Big profile picture: the photo when the server
                  // has one, otherwise the assigned built-in
                  // illustration — the same avatar as everywhere
                  // else (own = primary, visitor = teal like the
                  // chat list). Tap it to open it full screen
                  // (v1.9.4) — Back + Save, pinch to zoom.
                  GestureDetector(
                    onTap: () => openProfilePhotoViewer(
                      context,
                      displayName: _shownName,
                      imageUrl: _hasAvatar
                          ? ApiClient().avatarUrl(username)
                          : null,
                      imageFile: _avatarFile,
                      avatarKey: username,
                    ),
                    // v1.9.10: while the photo question is still
                    // unanswered, a neutral placeholder — never
                    // the built-in illustration, which would be
                    // the wrong picture for a contact who
                    // actually has a photo.
                    child: _avatarKnown
                        ? UserAvatar(
                            name: _shownName,
                            color: _isMine ? scheme.primary : Colors.teal,
                            radius: avatarRadius,
                            imageUrl: _hasAvatar
                                ? ApiClient().avatarUrl(username)
                                : null,
                            imageFile: _avatarFile,
                            avatarKey: username,
                          )
                        : _AvatarPlaceholder(radius: avatarRadius),
                  ),
                  const SizedBox(height: 12),
                  // Display name, no pen any more (v1.4.4): the
                  // name is renamed from the Nick Name row below
                  // (visitor) or the Name section (own profile).
                  _loading
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(
                          _shownName,
                          style: Theme.of(context).textTheme.headlineSmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                  // Message / Audio / Video — visitor profiles only.
                  if (!_isMine) ...[
                    SizedBox(height: Responsive.heightOf(context) * 0.02),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _actionButton(
                          // v2.0.4: the Chats tab's bubble glyph
                          // (Icons.chat_bubble_rounded), not the
                          // envelope — same icon as the bottom nav.
                          icon: Icons.chat_bubble_rounded,
                          label: 'Message',
                          onTap: _openChat,
                        ),
                        SizedBox(width: Responsive.widthOf(context) * 0.08),
                        _actionButton(
                          icon: Icons.call_rounded,
                          label: 'Audio',
                          onTap: () => _startCall(isVideo: false),
                        ),
                        SizedBox(width: Responsive.widthOf(context) * 0.08),
                        _actionButton(
                          icon: Icons.videocam_rounded,
                          label: 'Video',
                          onTap: () => _startCall(isVideo: true),
                        ),
                        SizedBox(width: Responsive.widthOf(context) * 0.08),
                        _actionButton(
                          icon: _muted
                              ? Icons.notifications_off_rounded
                              : Icons.notifications_rounded,
                          label: 'Mute',
                          filled: _muted,
                          onTap: _toggleMute,
                        ),
                      ],
                    ),
                    // Buddy button (v2.0.6): the pill follows the
                    // friend-request state — Add Buddy when not a
                    // buddy, Buddy (tap = Remove Buddy confirmation)
                    // when already a buddy, Request sent while a
                    // request is pending. Full-width, below the
                    // action row — never a 5th button in the row.
                    // Before this, a friend got NO pill at all, so
                    // the spot under the action row was blank.
                    if (_isFriend) ...[
                      SizedBox(height: Responsive.heightOf(context) * 0.02),
                      BuraqPillButton(
                        icon: Icons.check_rounded,
                        label: 'Buddy',
                        onPressed: _removeBuddy,
                        variant: BuraqPillVariant.neutral,
                        fullWidth: true,
                        large: true,
                      ),
                    ] else if (!_isFriend &&
                        !_hasIncoming &&
                        !_hasOutgoing &&
                        !_requestSent) ...[
                      SizedBox(height: Responsive.heightOf(context) * 0.02),
                      BuraqPillButton(
                        icon: Icons.person_add_rounded,
                        label: 'Add Buddy',
                        onPressed: _sendingRequest ? null : _sendBuddyRequest,
                        variant: BuraqPillVariant.primary,
                        fullWidth: true,
                        large: true,
                        busy: _sendingRequest,
                      ),
                    ] else if (!_isFriend &&
                        (_hasOutgoing || _requestSent)) ...[
                      SizedBox(height: Responsive.heightOf(context) * 0.02),
                      const BuraqPillButton(
                        icon: Icons.check_rounded,
                        label: 'Request sent',
                        onPressed: null,
                        variant: BuraqPillVariant.neutral,
                        fullWidth: true,
                        large: true,
                      ),
                    ] else if (!_isFriend && _hasIncoming) ...[
                      SizedBox(height: Responsive.heightOf(context) * 0.02),
                      Text(
                        'They sent you a request — accept it from the Request filter.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ],
                  SizedBox(height: Responsive.heightOf(context) * 0.025),
                  // No Copy link / Share row here any more
                  // (v1.4.4): both live in the QR modal (top-right
                  // QR icon) — the duplicate row is gone.
                ],
              ),
            ),
            // Chat settings (v1.1.14): the three actions that used
            // to live in the chat 3-dot menu — now here, on the
            // person's profile, where the user asked for them.
            if (!_isMine) ...[
              const SectionTitle('Chat'),
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('Nick Name'),
                subtitle: Text(
                  _localDisplayName ?? _shownName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: _editLocalDisplayName,
              ),
              ListTile(
                leading: const Icon(Icons.timer_outlined),
                title: const Text('Delete message'),
                subtitle: Text(_disappearingLabel),
                onTap: _showDisappearing,
              ),
              // Pinned messages (v1.6.23): tap to open the modal
              // listing this chat's pins; tapping one jumps the
              // chat to it.
              ListTile(
                leading: const Icon(Icons.push_pin_rounded),
                title: const Text('Pinned messages'),
                subtitle: _pinnedCount < 0
                    ? null
                    : Text(
                        _pinnedCount == 0
                            ? 'No pinned messages'
                            : '$_pinnedCount pinned',
                      ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: _showPinned,
              ),
              const SizedBox(height: 8),
              // Media and Files (v1.6.23): Photos | Videos |
              // Documents | Links for this chat, grouped by date.
              Card(
                child: ListTile(
                  leading: const Icon(Icons.perm_media_rounded),
                  title: const Text('Media and Files'),
                  subtitle: const Text('Photos, videos, documents & links'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: _showMediaFiles,
                ),
              ),
            ],
            if (_isMine) ...[
              const SectionTitle('Name'),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _displayName.isEmpty ? username : _displayName,
                      style: const TextStyle(fontSize: 17),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.edit_outlined, size: 20),
                    tooltip: 'Edit name',
                    onPressed: _editName,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// One round action button with a label under it: Message /
/// Audio call / Video call / Mute. The profile page's design,
/// shared with the member profile modal below so both look
/// the same. [filled] is the mute bell's muted state.
class ProfileActionButton extends StatelessWidget {
  const ProfileActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.filled = false,
  });
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = Responsive.wPct(context, 0.15).clamp(52.0, 64.0).toDouble();
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              // Muted bell (v1.9.9): filled primary, like the
              // group's filled bell; otherwise primaryContainer.
              color: filled ? scheme.primary : scheme.primaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(
              icon,
              color: filled ? scheme.onPrimary : scheme.onPrimaryContainer,
              size: 26,
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          label,
          style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
        ),
      ],
    );
  }
}

/// Member profile modal (v1.8.9): tapping any group member's
/// photo opens this bottom sheet. It uses the NORMAL profile
/// design — the same big photo, display name, @username and
/// Message / Audio / Video buttons as the profile view — plus
/// one conditional element based on whether the member is
/// already a friend (buddy):
/// * not a friend: an "Add Buddy" button — the
///   request arrives in their Request filter (accept / delete).
/// * already a friend: a "buddy" name tag instead of the
///   request button, plus a "Remove Buddy" option (confirmed
///   first; after deleting they no longer show in the buddy list).
Future<void> showMemberProfileModal(
  BuildContext context, {
  required String username,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) =>
        _MemberProfileModal(username: username, parentContext: context),
  );
}

class _MemberProfileModal extends StatefulWidget {
  const _MemberProfileModal({
    required this.username,
    required this.parentContext,
  });
  final String username;

  /// The context that opened the modal — navigation (chat, call)
  /// pushes from here after the sheet pops, so the new screen
  /// does not sit on top of the sheet.
  final BuildContext parentContext;

  @override
  State<_MemberProfileModal> createState() => _MemberProfileModalState();
}

class _MemberProfileModalState extends State<_MemberProfileModal> {
  String get _username => widget.username;
  String get _me => AuthService.instance.username ?? '';
  bool get _isSelf => _username == _me;

  String _displayName = '';
  bool _hasAvatar = false;
  String? _avatarPath;
  bool _loading = true;

  /// Whether the photo question is answered yet (v1.9.10) — same
  /// rule as the main profile: a neutral placeholder while false,
  /// never the illustration for a member who has a photo.
  bool _avatarKnown = false;

  File? get _avatarFile => _avatarPath != null ? File(_avatarPath!) : null;

  /// Keep the saved photo file in step with the server truth
  /// (v1.9.10) — same rule as the main profile: only after a
  /// successful fetch, never when it failed.
  void _syncAvatarCache(bool hasAvatar) {
    if (!hasAvatar) {
      if (_avatarPath != null) {
        setState(() => _avatarPath = null);
      }
      unawaited(AvatarCache.instance.refresh(_username, false));
      return;
    }
    if (_avatarPath == null) {
      unawaited(
        AvatarCache.instance.refresh(_username, true).then((path) {
          if (path != null && mounted) {
            setState(() => _avatarPath = path);
          }
        }),
      );
    }
  }

  bool _isFriend = false;
  bool _hasOutgoing = false;
  bool _hasIncoming = false;
  bool _requestSent = false;
  bool _sendingRequest = false;

  @override
  void initState() {
    super.initState();
    _displayName = _username;
    _load();
  }

  Future<void> _load() async {
    await FriendRequestStore.instance.load();
    final store = FriendRequestStore.instance;
    final prefs = await SharedPreferences.getInstance();
    // A local rename (from the chat menu or the profile page)
    // wins over the server name — same rule as the chat header.
    final local = prefs.getString(
      '${ChatScreen.displayNameKeyPrefix}$_username',
    );
    // Photo seed (v1.9.10): the saved file on disk is the
    // fastest truth — apply it BEFORE the network fetch, so the
    // modal never flashes the illustration for a member who has
    // a photo.
    final savedPath = await AvatarCache.instance.localPath(_username);
    if (mounted && savedPath != null && savedPath.isNotEmpty) {
      setState(() {
        _avatarPath = savedPath;
        _hasAvatar = true;
        _avatarKnown = true;
      });
    }
    var displayName = _username;
    var hasAvatar = false;
    var fetched = false;
    try {
      final data = await ApiClient().getProfile(_username);
      fetched = true;
      hasAvatar = data['has_avatar'] as bool? ?? false;
      final remote = data['display_name'] as String?;
      if (remote != null && remote.trim().isNotEmpty) {
        displayName = remote;
      }
    } catch (_) {
      // Offline or unknown user — the username itself is the
      // name, and the seed (if any) stands: a failed fetch must
      // never overwrite it with "no photo".
    }
    if (!mounted) return;
    setState(() {
      if (local != null && local.isNotEmpty) displayName = local;
      _displayName = displayName;
      if (fetched) {
        _hasAvatar = hasAvatar;
        if (!hasAvatar) _avatarPath = null;
      }
      _avatarKnown = true;
      _isFriend = store.isAccepted(_username);
      _hasOutgoing = store.outgoingPending.contains(_username);
      _hasIncoming = store.hasIncoming(_username);
      _loading = false;
    });
    if (fetched) _syncAvatarCache(hasAvatar);
  }

  void _openChat() {
    final chat = ChatItem(
      id: 'live-$_username',
      name: _displayName,
      username: _username,
      lastMessage: '',
      time: DateTime.now(),
      avatarColor: Colors.teal,
    );
    // Black Hole (v2.7.2): the member modal's Message button is
    // a route into the chat — a hidden member goes through the
    // PIN gate. The gate shows over this modal; on success the
    // modal closes and the chat opens on the parent context.
    unawaited(
      openChatWithHiddenGate(
        context,
        chat,
        open: (c) async {
          Navigator.pop(context);
          await Navigator.push(
            widget.parentContext,
            MaterialPageRoute(builder: (_) => ChatScreen(chat: c)),
          );
        },
      ),
    );
  }

  Future<void> _startCall({required bool isVideo}) async {
    final ok = await CallService.instance.startCall(
      peerUsername: _username,
      peerDisplayName: _displayName,
      isVideo: isVideo,
    );
    if (!ok) {
      if (mounted) {
        showInfoSnack(
          context,
          CallService.instance.lastError.isEmpty
              ? 'Could not start the call. Check mic/camera permission.'
              : CallService.instance.lastError,
        );
      }
      return;
    }
    if (!mounted) return;
    Navigator.pop(context);
    if (!widget.parentContext.mounted) return;
    Navigator.push(
      widget.parentContext,
      MaterialPageRoute(builder: (_) => const CallScreen()),
    );
  }

  /// Send a buddy (friend) request: the same 'request' envelope
  /// a first message sends, with a short greeting as its text —
  /// it arrives in their Request filter with Accept / Delete,
  /// exactly like a request sent from a chat.
  Future<void> _sendBuddyRequest() async {
    if (_sendingRequest) return;
    setState(() => _sendingRequest = true);
    try {
      ChatService.instance.send(
        toUsername: _username,
        text: "Hi! I'd like to add you as a buddy.",
        kind: 'request',
      );
      await FriendRequestStore.instance.markOutgoing(_username);
      if (!mounted) return;
      setState(() {
        _requestSent = true;
        _hasOutgoing = true;
        _sendingRequest = false;
      });
      showInfoSnack(context, 'Buddy request sent.');
    } catch (_) {
      if (!mounted) return;
      setState(() => _sendingRequest = false);
      showInfoSnack(context, 'Could not send the request. Try again.');
    }
  }

  /// Delete this buddy (friend): confirmed first, like the
  /// app's other delete confirmations. The person leaves the
  /// buddy list at once (FriendRequestStore.removeContact) —
  /// the Buddies tab reads the same accepted set.
  Future<void> _deleteBuddy() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove Buddy?'),
        content: Text('@$_username will no longer be in your Buddy List.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          BuraqPillButton(
            label: 'Remove Buddy',
            onPressed: () => Navigator.pop(ctx, true),
            variant: BuraqPillVariant.danger,
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    await FriendRequestStore.instance.removeContact(_username);
    if (!mounted) return;
    Navigator.pop(context);
    if (widget.parentContext.mounted) {
      showInfoSnack(widget.parentContext, 'Buddy deleted.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final avatarRadius = Responsive.avatarRadiusPct(context, 56);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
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
            const SizedBox(height: 16),
            // Photo on top — same big avatar as the profile view
            // (visitor = teal, like the chat list). Tap it to
            // open it full screen (v1.9.4) — Back + Save.
            GestureDetector(
              onTap: () => openProfilePhotoViewer(
                context,
                displayName: _displayName,
                imageUrl: _hasAvatar ? ApiClient().avatarUrl(_username) : null,
                imageFile: _avatarFile,
                avatarKey: _username,
              ),
              // v1.9.10: neutral placeholder while the photo
              // question is unanswered — never the illustration
              // for a member who has a photo.
              child: _avatarKnown
                  ? UserAvatar(
                      name: _displayName,
                      color: Colors.teal,
                      radius: avatarRadius,
                      imageUrl: _hasAvatar
                          ? ApiClient().avatarUrl(_username)
                          : null,
                      imageFile: _avatarFile,
                      avatarKey: _username,
                    )
                  : _AvatarPlaceholder(radius: avatarRadius),
            ),
            const SizedBox(height: 12),
            // Display name below the photo, username below that.
            _loading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(
                    _displayName,
                    style: Theme.of(context).textTheme.headlineSmall,
                    overflow: TextOverflow.ellipsis,
                  ),
            const SizedBox(height: 2),
            Text(
              '@$_username',
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 15),
            ),
            if (!_isSelf) ...[
              SizedBox(height: Responsive.heightOf(context) * 0.02),
              // Message / Audio / Video — same buttons as the
              // profile view.
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  ProfileActionButton(
                    // v2.0.4: the Chats tab's bubble glyph, same
                    // as the main profile's Message button.
                    icon: Icons.chat_bubble_rounded,
                    label: 'Message',
                    onTap: _openChat,
                  ),
                  SizedBox(width: Responsive.widthOf(context) * 0.08),
                  ProfileActionButton(
                    icon: Icons.call_rounded,
                    label: 'Audio',
                    onTap: () => _startCall(isVideo: false),
                  ),
                  SizedBox(width: Responsive.widthOf(context) * 0.08),
                  ProfileActionButton(
                    icon: Icons.videocam_rounded,
                    label: 'Video',
                    onTap: () => _startCall(isVideo: true),
                  ),
                ],
              ),
            ] else ...[
              const SizedBox(height: 8),
              Text(
                'This is you',
                style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 14),
              ),
            ],
            SizedBox(height: Responsive.heightOf(context) * 0.025),
            // Conditional element: friend or not.
            if (_isFriend) ...[
              // Already a friend: a "buddy" name tag instead of
              // the request button…
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: scheme.primaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.check_rounded,
                      size: 16,
                      color: scheme.onPrimaryContainer,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'Buddy',
                      style: TextStyle(
                        color: scheme.onPrimaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              // …plus a "Remove Buddy" option.
              TextButton.icon(
                onPressed: _deleteBuddy,
                icon: const Icon(Icons.person_remove_rounded, size: 20),
                label: const Text('Remove Buddy'),
                style: TextButton.styleFrom(foregroundColor: scheme.error),
              ),
            ] else if (!_isSelf && _hasIncoming) ...[
              Text(
                'They sent you a request — accept it from the Request filter.',
                textAlign: TextAlign.center,
                style: TextStyle(color: scheme.onSurfaceVariant),
              ),
            ] else if (!_isSelf && (_hasOutgoing || _requestSent)) ...[
              BuraqPillButton(
                icon: Icons.check_rounded,
                label: 'Request sent',
                onPressed: null,
                variant: BuraqPillVariant.neutral,
                fullWidth: true,
                large: true,
              ),
            ] else if (!_isSelf) ...[
              BuraqPillButton(
                icon: Icons.person_add_rounded,
                label: 'Add Buddy',
                onPressed: _sendingRequest ? null : _sendBuddyRequest,
                variant: BuraqPillVariant.primary,
                fullWidth: true,
                large: true,
                busy: _sendingRequest,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
