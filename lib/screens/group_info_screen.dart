// Location: lib/screens/group_info_screen.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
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

class _GroupInfoScreenState extends State<GroupInfoScreen> {
  GroupMeta? _meta;
  List<ChatMessage> _media = [];
  bool _loadingMedia = true;

  String get _me => AuthService.instance.username ?? '';
  String get _groupId => widget.chat.groupId ?? widget.chat.id;
  bool get _iAmAdmin => _meta?.isAdmin(_me) ?? false;

  List<String> get _members =>
      _meta?.visibleMembers(widget.chat.members) ?? widget.chat.members;

  String get _displayName => _meta?.nameOverride ?? widget.chat.name;

  @override
  void initState() {
    super.initState();
    _load();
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
    showInfoSnack(
      context,
      'Name changed on this phone (the server has no rename yet).',
    );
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
    final picked = await showDialog<List<String>?>(
      context: context,
      builder: (ctx) => FriendPickDialog(friends: friends),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    for (final u in picked) {
      await _meta!.addLocalMember(u);
    }
    setState(() {});
    showInfoSnack(
      context,
      'Added on this phone — they will see new messages once the server supports adding members.',
    );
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
            Center(
              child: CircleAvatar(
                radius: 44,
                backgroundColor: scheme.primaryContainer,
                child: Text(
                  _displayName.isEmpty ? '?' : _displayName[0].toUpperCase(),
                  style: TextStyle(
                    fontSize: 36,
                    fontWeight: FontWeight.bold,
                    color: scheme.primary,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Center(
              child: Text(
                _displayName,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            Center(
              child: Text(
                '${_members.length} member${_members.length == 1 ? '' : 's'}'
                '${_iAmAdmin ? ' · You are admin' : ''}',
                style: TextStyle(color: scheme.onSurfaceVariant),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: () => _openCall(false),
                  icon: const Icon(Icons.call_rounded, size: 18),
                  label: const Text('Audio call'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: () => _openCall(true),
                  icon: const Icon(Icons.videocam_rounded, size: 18),
                  label: const Text('Video call'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Center(
              child: Text(
                'Group call: up to 4 members, peer-to-peer.',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ),
            const SizedBox(height: 16),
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
              subtitle: const Text('No alerts for this group'),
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
                subtitle: const Text('Local only until the server supports it'),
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
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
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
                            isImage && path != null && File(path).existsSync()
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
                              (_meta?.isAdmin(u) ?? false) ? 'Admin' : 'Member',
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
                              icon: const Icon(Icons.edit_rounded, size: 20),
                              tooltip: 'Nickname',
                              onPressed: () => _editNickname(u),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            if (!_iAmAdmin)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  'Only the group admin can add or remove members, change the name, or make someone an admin.',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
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
              'Group management is local to this phone for now — the server has no rename / add / remove / admin endpoints yet. Admin changes, nicknames and pins show on this phone only.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

/// Friend picker with search + checkboxes (shared by group create
/// and group info add-member).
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

  @override
  Widget build(BuildContext context) {
    final q = _search.text.trim().toLowerCase();
    final shown = widget.friends
        .where((u) => q.isEmpty || u.toLowerCase().contains(q))
        .toList();
    return AlertDialog(
      title: const Text('Add friends'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: 'Search friends',
                prefixIcon: Icon(Icons.search_rounded),
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final u in shown)
                    CheckboxListTile(
                      value: _picked.contains(u),
                      onChanged: (v) => setState(() {
                        if (v == true) {
                          _picked.add(u);
                        } else {
                          _picked.remove(u);
                        }
                      }),
                      title: Text('@$u'),
                    ),
                  if (shown.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(12),
                      child: Text('No friends match.'),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _picked.toList()),
          child: Text('Add (${_picked.length})'),
        ),
      ],
    );
  }
}
