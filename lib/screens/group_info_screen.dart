// Location: lib/screens/group_info_screen.dart
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/chat_store.dart';
import '../services/friend_requests.dart';
import '../services/group_meta.dart';
import '../services/local_db.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';
import 'group_call_screen.dart';
import 'image_viewer.dart';

/// Group profile page (v1.4.12): tap a group header to get here.
/// Avatar + name + member count, members with roles, admin actions,
/// media & files, mute, pin display, leave.
///
/// HONEST LIMIT: the server (v0.6.4) has NO group-management
/// endpoints — only create / list / send-message. Roles, renames,
/// adds and removes are enforced locally (GroupMeta) and the page
/// says so; a member added here does not receive group messages
/// until the server gains an add-member endpoint. Group calls and
/// read receipts DO work across phones (peer-to-peer signals).
class GroupInfoScreen extends StatefulWidget {
  const GroupInfoScreen({super.key, required this.chat});
  final ChatItem chat;

  @override
  State<GroupInfoScreen> createState() => _GroupInfoScreenState();
}

class _GroupInfoScreenState extends State<GroupInfoScreen>
    with SingleTickerProviderStateMixin {
  GroupMeta? _meta;
  List<ChatMessage> _media = [];
  bool _loadingMedia = true;

  // v1.4.16 — one short staggered entrance: avatar -> name -> count
  // -> action icons -> sections. 750ms total, ease-out, no looping.
  late final AnimationController _enter;
  late final Animation<double> _avatarIn;
  late final Animation<double> _nameIn;
  late final Animation<double> _countIn;
  late final Animation<double> _actionsIn;
  late final Animation<double> _sectionsIn;

  String get _me => AuthService.instance.username ?? '';
  String get _groupId => widget.chat.groupId ?? widget.chat.id;
  bool get _iAmAdmin => _meta?.isAdmin(_me) ?? false;

  List<String> get _members =>
      _meta?.visibleMembers(widget.chat.members) ?? widget.chat.members;

  String get _displayName => _meta?.nameOverride ?? widget.chat.name;

  @override
  void initState() {
    super.initState();
    _enter = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 750),
    );
    _avatarIn = CurvedAnimation(
      parent: _enter,
      curve: const Interval(0.0, 0.45, curve: Curves.easeOutBack),
    );
    _nameIn = CurvedAnimation(
      parent: _enter,
      curve: const Interval(0.2, 0.6, curve: Curves.easeOut),
    );
    _countIn = CurvedAnimation(
      parent: _enter,
      curve: const Interval(0.35, 0.7, curve: Curves.easeOut),
    );
    _actionsIn = CurvedAnimation(
      parent: _enter,
      curve: const Interval(0.5, 0.85, curve: Curves.easeOut),
    );
    _sectionsIn = CurvedAnimation(
      parent: _enter,
      curve: const Interval(0.65, 1.0, curve: Curves.easeOut),
    );
    _enter.forward();
    _load();
  }

  @override
  void dispose() {
    _enter.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final meta = await GroupMeta.load(_groupId);
    await meta.ensureAdmins(widget.chat.members);
    List<ChatMessage> media = [];
    try {
      final all = await ChatStore.instance.load(widget.chat.id);
      media = all
          .where(
            (m) =>
                (m.kind == MessageKind.image ||
                    m.kind == MessageKind.video ||
                    m.kind == MessageKind.document ||
                    m.kind == MessageKind.drawing) &&
                m.deletedBy == null,
          )
          .toList()
          .reversed
          .toList();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _meta = meta;
      _media = media;
      _loadingMedia = false;
    });
  }

  Future<void> _rename() async {
    if (!_iAmAdmin) return;
    final ctrl = TextEditingController(text: _displayName);
    final name = await showDialog<String?>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Group name'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 32,
          decoration: const InputDecoration(hintText: 'Group name'),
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
    if (name == null || name.isEmpty || !mounted) return;
    await _meta!.setNameOverride(name);
    setState(() {});
    showInfoSnack(context, 'Name changed on this phone.');
  }

  Future<void> _addMembers() async {
    if (!_iAmAdmin) return;
    await FriendRequestStore.instance.load();
    final friends = FriendRequestStore.instance.accepted
        .where((u) => u != _me && !_members.contains(u))
        .toList();
    if (!mounted) return;
    if (friends.isEmpty) {
      showInfoSnack(context, 'No friends left to add.');
      return;
    }
    // v1.6.6: the friend picker is a bottom sheet now (same visual
    // language as the New chat sheet), not a centred dialog. Same
    // result contract: null when dismissed, else the picked list.
    final picked = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => FriendPickDialog(friends: friends),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    for (final u in picked) {
      await _meta!.addLocalMember(u);
    }
    setState(() {});
    showInfoSnack(context, 'Added on this phone.');
  }

  Future<void> _toggleAdmin(String username) async {
    if (!_iAmAdmin) return;
    final isAdmin = _meta!.isAdmin(username);
    if (!isAdmin) {
      await _meta!.setAdmin(username, true);
      if (mounted) {
        setState(() {});
        showInfoSnack(context, '@$username is now an admin.');
      }
      return;
    }
    final ok = await _meta!.setAdmin(username, false);
    if (!mounted) return;
    setState(() {});
    showInfoSnack(
      context,
      ok
          ? '@$username is now a member.'
          : 'A group must keep at least one admin.',
    );
  }

  Future<void> _removeMember(String username) async {
    if (!_iAmAdmin || username == _me) return;
    // Last-admin guard: removing the only admin would leave the
    // group with no admin at all.
    if (!_meta!.canRemove(username)) {
      showInfoSnack(context, 'A group must keep at least one admin.');
      return;
    }
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Remove @$username?'),
        content: const Text(
          'They will no longer appear in this group on your phone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    await _meta!.removeLocalMember(username);
    setState(() {});
  }

  Future<void> _editNickname(String username) async {
    final ctrl = TextEditingController(text: _meta?.nicknames[username] ?? '');
    final nick = await showDialog<String?>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Nickname for @$username'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 32,
          decoration: const InputDecoration(
            hintText: 'Leave empty to use the username',
          ),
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
    if (nick == null || !mounted) return;
    await _meta!.setNickname(username, nick);
    setState(() {});
  }

  Future<void> _leave() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Leave this group?'),
        content: const Text(
          'The group disappears from your list. Messages stay on this phone until you delete the chat.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Leave'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    final owner = _me;
    if (owner.isNotEmpty) {
      await LocalDb.instance.deleteContact(owner, widget.chat.id);
    }
    final prefs = await SharedPreferences.getInstance();
    final deleted =
        (prefs.getStringList('deleted_group_chats_v1') ?? []).toSet()
          ..add(widget.chat.id);
    await prefs.setStringList('deleted_group_chats_v1', deleted.toList());
    if (!mounted) return;
    Navigator.pop(context);
    Navigator.pop(context);
    showInfoSnack(context, 'You left the group.');
  }

  void _openCall(bool isVideo) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => GroupCallScreen(
          groupId: _groupId,
          groupName: _displayName,
          members: _members,
          isVideo: isVideo,
          startAsCaller: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pad = Responsive.horizontalPadding(context);
    final pinned = _meta?.pinned;
    return Scaffold(
      appBar: AppBar(title: const Text('Group info')),
      body: ResponsiveCenter(
        maxWidth: 720,
        padding: 0,
        child: ListView(
          padding: EdgeInsets.all(pad),
          children: [
            // v1.4.16 header: BIG image, name, member count,
            // then Message | Audio call | Video call round icons.
            ScaleTransition(
              scale: _avatarIn,
              child: FadeTransition(
                opacity: _avatarIn,
                child: Center(
                  child: CircleAvatar(
                    radius: 64,
                    backgroundColor: scheme.primaryContainer,
                    child: Text(
                      _displayName.isEmpty
                          ? '?'
                          : _displayName[0].toUpperCase(),
                      style: TextStyle(
                        fontSize: 52,
                        fontWeight: FontWeight.bold,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, 0.4),
                end: Offset.zero,
              ).animate(_nameIn),
              child: FadeTransition(
                opacity: _nameIn,
                child: Center(
                  child: Text(
                    _displayName,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 4),
            FadeTransition(
              opacity: _countIn,
              child: Center(
                child: Text(
                  '${_members.length} member${_members.length == 1 ? '' : 's'}',
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
              ),
            ),
            const SizedBox(height: 20),
            FadeTransition(
              opacity: _actionsIn,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0, 0.5),
                  end: Offset.zero,
                ).animate(_actionsIn),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    _RoundAction(
                      icon: Icons.chat_bubble_rounded,
                      tooltip: 'Message',
                      filled: true,
                      delay: 0,
                      onTap: () => Navigator.pop(context),
                    ),
                    const SizedBox(width: 20),
                    _RoundAction(
                      icon: Icons.call_rounded,
                      tooltip: 'Audio call',
                      delay: 1,
                      onTap: () => _openCall(false),
                    ),
                    const SizedBox(width: 20),
                    _RoundAction(
                      icon: Icons.videocam_rounded,
                      tooltip: 'Video call',
                      delay: 2,
                      onTap: () => _openCall(true),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 20),
            FadeTransition(
              opacity: _sectionsIn,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0, 0.15),
                  end: Offset.zero,
                ).animate(_sectionsIn),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (pinned != null)
                      Card(
                        child: ListTile(
                          leading: const Icon(Icons.push_pin_rounded),
                          title: Text(pinned.text, maxLines: 2),
                          subtitle: Text('Pinned by ${pinned.by}'),
                          trailing: IconButton(
                            icon: const Icon(Icons.close_rounded),
                            tooltip: 'Unpin',
                            onPressed: () async {
                              await _meta!.setPinned(null);
                              if (mounted) setState(() {});
                            },
                          ),
                        ),
                      ),
                    SwitchListTile(
                      title: const Text('Mute notifications'),
                      value: _meta?.muted ?? false,
                      onChanged: (v) async {
                        await _meta!.setMuted(v);
                        if (mounted) setState(() {});
                      },
                    ),
                    if (_iAmAdmin)
                      ListTile(
                        leading: const Icon(Icons.edit_rounded),
                        title: const Text('Change group name'),
                        onTap: _rename,
                      ),
                    if (_iAmAdmin)
                      ListTile(
                        leading: const Icon(Icons.person_add_rounded),
                        title: const Text('Add member'),
                        onTap: _addMembers,
                      ),
                    const Divider(),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        'Media & files (${_media.length})',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                    if (_loadingMedia)
                      const Center(child: CircularProgressIndicator())
                    else if (_media.isEmpty)
                      const Text('Nothing shared in this group yet.')
                    else
                      GridView.builder(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: 3,
                              crossAxisSpacing: 6,
                              mainAxisSpacing: 6,
                            ),
                        itemCount: _media.length,
                        itemBuilder: (context, i) {
                          final m = _media[i];
                          final path = m.filePath;
                          final isImage =
                              m.kind == MessageKind.image ||
                              m.kind == MessageKind.drawing;
                          return GestureDetector(
                            onTap: path == null
                                ? null
                                : () => Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => MediaViewerScreen(
                                        message: m,
                                        onForward: () {},
                                      ),
                                    ),
                                  ),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: Container(
                                color: scheme.surfaceContainerHigh,
                                child:
                                    isImage &&
                                        path != null &&
                                        File(path).existsSync()
                                    ? Image.file(File(path), fit: BoxFit.cover)
                                    : Center(
                                        child: Icon(
                                          m.kind == MessageKind.video
                                              ? Icons.videocam_rounded
                                              : Icons.insert_drive_file_rounded,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ),
                              ),
                            ),
                          );
                        },
                      ),
                    const Divider(),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        'Members (${_members.length})',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                    // v1.4.14 — one clean row per member: avatar, name,
                    // role pill, and (admins only) one ⋮ menu with every
                    // admin action. Members see no menu at all — the
                    // actions are hidden AND blocked in _toggleAdmin /
                    // _removeMember, not just hidden.
                    Card(
                      margin: EdgeInsets.zero,
                      child: Column(
                        children: [
                          for (final u in _members)
                            ListTile(
                              leading: CircleAvatar(
                                backgroundColor: scheme.primaryContainer,
                                child: Text(
                                  u.isEmpty ? '?' : u[0].toUpperCase(),
                                  style: TextStyle(color: scheme.primary),
                                ),
                              ),
                              title: Text(
                                _meta?.nicknames[u] ?? '@$u',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: _meta?.nicknames[u] != null
                                  ? Text('@$u${u == _me ? ' · You' : ''}')
                                  : (u == _me ? const Text('You') : null),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // Role pill: blue = admin, grey = member.
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 9,
                                      vertical: 3,
                                    ),
                                    decoration: BoxDecoration(
                                      color: (_meta?.isAdmin(u) ?? false)
                                          ? scheme.primary
                                          : scheme.surfaceContainerHigh,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      (_meta?.isAdmin(u) ?? false)
                                          ? 'Admin'
                                          : 'Member',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: (_meta?.isAdmin(u) ?? false)
                                            ? scheme.onPrimary
                                            : scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                  if (_iAmAdmin && u != _me)
                                    PopupMenuButton<String>(
                                      icon: const Icon(Icons.more_vert_rounded),
                                      tooltip: 'Member actions',
                                      onSelected: (v) {
                                        if (v == 'admin') {
                                          _toggleAdmin(u);
                                        } else if (v == 'nick') {
                                          _editNickname(u);
                                        } else if (v == 'remove') {
                                          _removeMember(u);
                                        }
                                      },
                                      itemBuilder: (ctx) => [
                                        PopupMenuItem(
                                          value: 'admin',
                                          child: Text(
                                            (_meta?.isAdmin(u) ?? false)
                                                ? 'Remove admin'
                                                : 'Make admin',
                                          ),
                                        ),
                                        const PopupMenuItem(
                                          value: 'nick',
                                          child: Text('Set nickname'),
                                        ),
                                        const PopupMenuItem(
                                          value: 'remove',
                                          child: Text('Remove from group'),
                                        ),
                                      ],
                                    )
                                  else if (u == _me)
                                    IconButton(
                                      icon: const Icon(
                                        Icons.edit_rounded,
                                        size: 20,
                                      ),
                                      tooltip: 'Nickname',
                                      onPressed: () => _editNickname(u),
                                    ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      height: 52,
                      child: FilledButton.icon(
                        onPressed: _leave,
                        style: FilledButton.styleFrom(
                          backgroundColor: scheme.error,
                          foregroundColor: scheme.onError,
                        ),
                        icon: const Icon(Icons.exit_to_app_rounded),
                        label: const Text('Leave group'),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Admin changes are local to this phone.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One round action icon (v1.4.16 header): Message / Audio call /
/// Video call. Pops in with a small staggered scale animation.
class _RoundAction extends StatefulWidget {
  const _RoundAction({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.filled = false,
    this.delay = 0,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool filled;
  final int delay;

  @override
  State<_RoundAction> createState() => _RoundActionState();
}

class _RoundActionState extends State<_RoundAction>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 320),
    );
    Future.delayed(Duration(milliseconds: 90 * widget.delay), () {
      if (mounted) _c.forward();
    });
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ScaleTransition(
      scale: CurvedAnimation(parent: _c, curve: Curves.easeOutBack),
      child: Tooltip(
        message: widget.tooltip,
        child: Material(
          color: widget.filled ? scheme.primary : scheme.surfaceContainerHigh,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: widget.onTap,
            child: SizedBox(
              width: 56,
              height: 56,
              child: Icon(
                widget.icon,
                size: 26,
                color: widget.filled ? scheme.onPrimary : scheme.onSurface,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Friend picker with search + checkboxes (group info add-member).
///
/// v1.6.6: a bottom sheet in the New chat sheet's visual language
/// (home_screen _showNewSheet) — rounded top, drag handle, search
/// field kept, each friend a big card (avatar, username, checkbox
/// inside the card), Cancel + Add (n) with a live count. Behaviour
/// unchanged: search filters live, tapping a card or its checkbox
/// toggles it, Add returns the picked usernames, Cancel/dismiss
/// returns null.
class FriendPickDialog extends StatefulWidget {
  const FriendPickDialog({super.key, required this.friends});
  final List<String> friends;

  @override
  State<FriendPickDialog> createState() => _FriendPickDialogState();
}

class _FriendPickDialogState extends State<FriendPickDialog> {
  final _search = TextEditingController();
  final _picked = <String>{};

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _toggle(String u) {
    setState(() {
      if (_picked.contains(u)) {
        _picked.remove(u);
      } else {
        _picked.add(u);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final q = _search.text.trim().toLowerCase();
    final shown = widget.friends
        .where((u) => q.isEmpty || u.toLowerCase().contains(q))
        .toList();
    // % of screen height: tall enough to browse a long friend list,
    // short enough to stay a sheet (drag down / Back dismisses).
    return SizedBox(
      height: MediaQuery.of(context).size.height * 0.7,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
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
              TextField(
                controller: _search,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  hintText: 'Search friends',
                  prefixIcon: const Icon(Icons.search_rounded),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Expanded(
                child: shown.isEmpty
                    ? const Center(child: Text('No friends match.'))
                    : ListView.builder(
                        itemCount: shown.length,
                        itemBuilder: (ctx, i) {
                          final u = shown[i];
                          final selected = _picked.contains(u);
                          // Staggered entrance, like the New chat tiles.
                          return SlideFadeIn(
                            delay: Duration(
                              milliseconds: 40 + (i.clamp(0, 8) * 30),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: _friendCard(ctx, u, selected),
                            ),
                          );
                        },
                      ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: () =>
                          Navigator.pop(context, _picked.toList()),
                      child: Text('Add (${_picked.length})'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// One friend card: the New chat tile's card style
  /// (surfaceContainerHigh, radius 20) with an avatar instead of
  /// the blue icon square, username, and the checkbox inside the
  /// card. Tapping anywhere on the card toggles, same as the box.
  Widget _friendCard(BuildContext ctx, String u, bool selected) {
    final scheme = Theme.of(ctx).colorScheme;
    return PressScale(
      child: Material(
        color: selected
            ? scheme.primaryContainer
            : scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _toggle(u),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: Responsive.wPct(ctx, 0.04),
              vertical: Responsive.hPct(ctx, 0.018),
            ),
            child: Row(
              children: [
                UserAvatar(
                  name: u,
                  color: scheme.primary,
                  radius: math.min(Responsive.wPct(ctx, 0.06), 24.0),
                  imageUrl: ApiClient().avatarUrl(u),
                ),
                SizedBox(width: Responsive.wPct(ctx, 0.035)),
                Expanded(
                  child: Text(
                    '@$u',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: math.min(Responsive.wPct(ctx, 0.045), 17.0),
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                Checkbox(
                  value: selected,
                  onChanged: (_) => _toggle(u),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
