import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/call_service.dart';
import '../services/chat_pins.dart';
import '../services/chat_service.dart';
import '../widgets/chat_sheets.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';
import 'calls_screen.dart';
import 'chat_screen.dart';

/// Profile — view-first, Signal-style. Layout, top to bottom:
/// big circular picture (photo when the server has one, otherwise
/// the initial letter), display name with a pen, @username, then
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
/// The server profile has no bio field, so About is hidden for
/// visitors. Open it by tapping a chat header avatar.
class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key, this.username, this.fromChat = false});
  final String? username;

  /// True when opened from a chat (v1.6.23): tapping a pinned
  /// message pops back to that chat with the message id, so the
  /// chat can scroll to it. Otherwise the chat opens fresh with
  /// the jump instead.
  final bool fromChat;

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  static const _displayNameKey = 'display_name_v1';
  static const _bioKey = 'profile_bio_v1';
  String _displayName = '';
  String _bio = '';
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
  /// The photo URL is only used then — otherwise the initial
  /// letter shows (a 404 URL would load nothing).
  bool _hasAvatar = false;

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

  /// QR payload: `buraq://user/<username>` — a real resolvable
  /// identifier inside the app. Scanning it identifies the user:
  /// parse the username after `buraq://user/` (see
  /// `parseBuraqUserLink` in qr_view_screen.dart), then confirm the
  /// account exists via GET /users/:username/profile and open their
  /// ProfileScreen. The old payload was an
  /// `https://<server>/invite/<username>` URL —
  /// NOT resolvable: the server has no /invite route (it 404s), so
  /// a scanned QR led nowhere. Do not put the https invite URL back
  /// until a real web /invite/<username> page exists.
  String get _qrData => 'buraq://user/$_username';

  @override
  void initState() {
    super.initState();
    _displayName = _username;
    if (_isMine) {
      _loadOwnProfile();
    } else {
      _loadVisitorProfile();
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

  Future<void> _loadOwnProfile() async {
    final prefs = await SharedPreferences.getInstance();
    final savedName = prefs.getString(_displayNameKey);
    final savedBio = prefs.getString(_bioKey);
    if (!mounted) return;
    setState(() {
      if (savedName != null && savedName.trim().isNotEmpty) {
        _displayName = savedName;
      }
      if (savedBio != null) _bio = savedBio;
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
        setState(() => _hasAvatar = data['has_avatar'] as bool? ?? false);
      }
    } catch (_) {}
  }

  Future<void> _loadVisitorProfile() async {
    setState(() => _loading = true);
    final prefs = await SharedPreferences.getInstance();
    final secs = prefs.getInt('chat_disappearing_secs_$_chatId') ?? 0;
    // Chat accent REMOVED (v1.1.35): delete any colour an older
    // build saved, so it can never come back.
    await prefs.remove('chat_accent_$_chatId');
    if (mounted) {
      setState(() {
        _disappearingSecs = secs;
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
      setState(() {
        _hasAvatar = data['has_avatar'] as bool? ?? false;
        if (remote != null && remote.trim().isNotEmpty) {
          _displayName = remote;
        }
      });
    } catch (_) {
      // Offline or unknown user — the username itself is the name.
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
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('Save'),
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

  /// Username change: server-enforced rule (4-32 chars, lowercase
  /// letters/digits/dot/underscore, must start with a letter — same
  /// as registration). The token stays valid (it carries the user
  /// id); the stored identity and the live socket follow the new
  /// name. Old invite links stop working.
  Future<void> _editUsername() async {
    final result = await _askEdit(
      context,
      title: 'Username',
      initial: _username,
      hint: 'lowercase, 4-32 characters',
      maxLength: 32,
    );
    if (result == null || result.isEmpty || !mounted) return;
    final name = result.trim().toLowerCase();
    if (name.length < 4 || !RegExp(r'^[a-z][a-z0-9._]*$').hasMatch(name)) {
      showInfoSnack(
        context,
        'Username must be 4-32 characters, start with a letter, '
        'lowercase letters, digits, dot and underscore only.',
      );
      return;
    }
    final token = AuthService.instance.token;
    if (token == null) return;
    final old = _username;
    try {
      final saved = await ApiClient().setUsername(token, name);
      await AuthService.instance.updateUsername(saved);
      ChatService.instance.updateUsername(saved);
      final prefs = await SharedPreferences.getInstance();
      // Display name was just the old username — follow the new one.
      final savedName = prefs.getString(_displayNameKey);
      if (savedName == null || savedName == old) {
        await prefs.setString(_displayNameKey, saved);
      }
      if (!mounted) return;
      setState(() {
        if (_displayName == old) _displayName = saved;
      });
      showInfoSnack(
        context,
        'Username changed to @$saved. Your old invite link no longer works.',
      );
    } on ApiException catch (e) {
      if (mounted) showInfoSnack(context, e.message);
    }
  }

  /// Bio is local-only: the server profile has no bio field.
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
                    Expanded(
                      child: FilledButton(
                        onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
                        child: const Text('Save'),
                      ),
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
                      Expanded(
                        child: FilledButton(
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
                          child: const Text('Set'),
                        ),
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
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => ChatScreen(chat: chat)),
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
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ChatScreen(chat: chat, initialJumpMessageId: jumpId),
        ),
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
              Text(
                _shownName,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '@$_username',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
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
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _copyLink();
                    },
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: const Text('Copy link'),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _share();
                    },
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

  void _copyLink() {
    Clipboard.setData(ClipboardData(text: _qrData));
    showInfoSnack(context, 'Invite code copied — buraq://user/$_username');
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
      ShareParams(text: 'Chat with me on Buraq: $_qrData'),
    );
  }

  /// One round action button with a label under it (visitor
  /// profile): Message / Audio call / Video call.
  Widget _actionButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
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
              color: scheme.primaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: scheme.onPrimaryContainer, size: 26),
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

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final username = _username;
    final avatarRadius = Responsive.avatarRadiusPct(context, 56);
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
                  // has one, otherwise the initial letter — the
                  // same avatar as everywhere else (own = primary,
                  // visitor = teal like the chat list).
                  UserAvatar(
                    name: _shownName,
                    color: _isMine ? scheme.primary : Colors.teal,
                    radius: avatarRadius,
                    imageUrl: _hasAvatar
                        ? ApiClient().avatarUrl(username)
                        : null,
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
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '@$username',
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                      if (_isMine) ...[
                        const SizedBox(width: 2),
                        InkWell(
                          onTap: _editUsername,
                          borderRadius: BorderRadius.circular(12),
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: Icon(
                              Icons.edit_outlined,
                              size: 14,
                              color: scheme.onSurfaceVariant.withValues(
                                alpha: 0.7,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  // Message / Audio / Video — visitor profiles only.
                  if (!_isMine) ...[
                    SizedBox(height: Responsive.heightOf(context) * 0.02),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _actionButton(
                          icon: Icons.message_rounded,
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
                      ],
                    ),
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
              const SectionTitle('About'),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: _bio.isEmpty
                        ? Text(
                            'Add a bio',
                            style: TextStyle(
                              color: scheme.onSurfaceVariant,
                              fontSize: 16,
                            ),
                          )
                        : Text(_bio, style: const TextStyle(fontSize: 16)),
                  ),
                  IconButton(
                    icon: const Icon(Icons.edit_outlined, size: 20),
                    tooltip: 'Edit bio',
                    onPressed: _editBio,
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
