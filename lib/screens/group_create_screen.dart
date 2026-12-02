// Location: lib/screens/group_create_screen.dart
import 'package:flutter/material.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/friend_requests.dart';
import '../services/group_meta.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';

/// Create a group: a name + optional members.
/// 0 members is allowed (a group of just me), 1 member is allowed,
/// and so is any number after that.
///
/// v1.4.12 — the "+" button "didn't work": it called
/// [_addMember], which does a live `userExists` check against the
/// server. On a waking/slow server (or offline) that call hung or
/// failed with no clear message, so tapping + looked dead — and
/// there was no friend list at all, only a bare username field.
/// Now the screen shows a real friend list (accepted contacts, with
/// search + multi-select checkboxes) so adding members works
/// offline from the local list, and the username field is only a
/// fallback for people who are not friends yet. [_addMember] also
/// catches ALL errors now (it used to catch only ApiException, so a
/// timeout left the button spinning with no message).
class GroupCreateScreen extends StatefulWidget {
  const GroupCreateScreen({super.key});

  @override
  State<GroupCreateScreen> createState() => _GroupCreateScreenState();
}

class _GroupCreateScreenState extends State<GroupCreateScreen> {
  final _nameCtrl = TextEditingController();
  final _memberCtrl = TextEditingController();
  final _searchCtrl = TextEditingController();
  final _members = <String>[];
  List<String> _friends = [];
  bool _checking = false;
  bool _creating = false;

  String get _me => AuthService.instance.username ?? '';

  @override
  void initState() {
    super.initState();
    _loadFriends();
  }

  Future<void> _loadFriends() async {
    await FriendRequestStore.instance.load();
    if (!mounted) return;
    setState(() {
      _friends =
          FriendRequestStore.instance.accepted.where((u) => u != _me).toList()
            ..sort();
    });
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _memberCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _toggleFriend(String username, bool selected) {
    setState(() {
      if (selected) {
        if (!_members.contains(username)) _members.add(username);
      } else {
        _members.remove(username);
      }
    });
  }

  Future<void> _addMember() async {
    final username = _memberCtrl.text.trim();
    if (username.isEmpty) return;
    if (username == _me) {
      showInfoSnack(context, 'You are already in the group.');
      return;
    }
    if (_members.contains(username)) {
      showInfoSnack(context, '@$username is already added.');
      return;
    }
    setState(() => _checking = true);
    bool exists = false;
    String? error;
    try {
      exists = await ApiClient().userExists(username);
    } catch (e) {
      // Was: only ApiException was caught, so a timeout / socket
      // error fell through and the + button looked dead.
      error = e is ApiException ? e.message : 'Could not reach the server.';
    } finally {
      if (mounted) setState(() => _checking = false);
    }
    if (error != null) {
      if (mounted) showInfoSnack(context, error);
      return;
    }
    if (!exists) {
      if (mounted) showInfoSnack(context, 'No user named @$username.');
      return;
    }
    setState(() {
      _members.add(username);
      _memberCtrl.clear();
    });
  }

  Future<void> _create() async {
    final token = AuthService.instance.token;
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      showInfoSnack(context, 'Give the group a name.');
      return;
    }
    if (token == null) return;
    setState(() => _creating = true);
    try {
      final group = await ApiClient().createGroup(token, name, _members);
      // The creator is the admin (server lists the creator first
      // in members) — record it locally so Group Info shows the
      // role and admin actions at once.
      final groupId = group['group_id'] as String?;
      if (groupId != null && groupId.isNotEmpty && _me.isNotEmpty) {
        final meta = await GroupMeta.load(groupId);
        await meta.setAdmins([_me]);
      }
      if (!mounted) return;
      Navigator.pop(context, group);
    } on ApiException catch (e) {
      if (mounted) showInfoSnack(context, e.message);
    } catch (_) {
      if (mounted) {
        showInfoSnack(context, 'Could not create the group. Try again.');
      }
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pad = Responsive.horizontalPadding(context);
    final name = _nameCtrl.text.trim();
    final q = _searchCtrl.text.trim().toLowerCase();
    final shownFriends = _friends
        .where((u) => q.isEmpty || u.toLowerCase().contains(q))
        .toList();
    return Scaffold(
      appBar: AppBar(title: const Text('New group')),
      body: ResponsiveCenter(
        maxWidth: 720,
        padding: 0,
        child: ListView(
          padding: EdgeInsets.all(pad),
          children: [
            SlideFadeIn(
              delay: Duration.zero,
              child: Center(
                child: CircleAvatar(
                  radius: 40,
                  backgroundColor: scheme.primaryContainer,
                  child: name.isEmpty
                      ? Icon(
                          Icons.group_rounded,
                          size: 36,
                          color: scheme.onPrimaryContainer,
                        )
                      : Text(
                          name[0].toUpperCase(),
                          style: TextStyle(
                            fontSize: 34,
                            fontWeight: FontWeight.bold,
                            color: scheme.primary,
                          ),
                        ),
                ),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.02)),
            SlideFadeIn(
              delay: const Duration(milliseconds: 60),
              child: TextField(
                controller: _nameCtrl,
                autofocus: true,
                maxLength: 32,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: 'Group name',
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
            SizedBox(height: Responsive.hPct(context, 0.015)),
            SlideFadeIn(
              delay: const Duration(milliseconds: 120),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _memberCtrl,
                      decoration: InputDecoration(
                        labelText: 'Add member by username',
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
                      onSubmitted: (_) => _addMember(),
                    ),
                  ),
                  SizedBox(width: Responsive.wPct(context, 0.02)),
                  IconButton.filled(
                    icon: _checking
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.add_rounded),
                    tooltip: 'Add member',
                    onPressed: _checking ? null : _addMember,
                  ),
                ],
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.01)),
            SlideFadeIn(
              delay: const Duration(milliseconds: 160),
              child: Text(
                '${_members.length} member${_members.length == 1 ? '' : 's'} — '
                '0 is fine, the group is just you.',
                style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.01)),
            if (_members.isNotEmpty)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: _members
                    .map(
                      (m) => SlideFadeIn(
                        delay: Duration.zero,
                        child: Chip(
                          label: Text('@$m'),
                          deleteIcon: const Icon(Icons.close_rounded, size: 18),
                          onDeleted: () => setState(() => _members.remove(m)),
                        ),
                      ),
                    )
                    .toList(),
              ),
            SizedBox(height: Responsive.hPct(context, 0.02)),
            // Friend list (v1.4.12): real friends with search +
            // multi-select checkboxes — the username field above is
            // only for people who are not friends yet.
            Text(
              'Friends',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: scheme.primary,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: 'Search friends',
                prefixIcon: const Icon(Icons.search_rounded),
                filled: true,
                fillColor: scheme.surfaceContainerHigh,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: BorderSide.none,
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
              ),
            ),
            const SizedBox(height: 4),
            if (_friends.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('No friends yet — add someone by username above.'),
              )
            else if (shownFriends.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('No friends match.'),
              )
            else
              for (final u in shownFriends)
                CheckboxListTile(
                  value: _members.contains(u),
                  onChanged: (v) => _toggleFriend(u, v == true),
                  title: Text('@$u'),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                ),
            SizedBox(height: Responsive.hPct(context, 0.03)),
            SlideFadeIn(
              delay: const Duration(milliseconds: 240),
              child: SizedBox(
                width: double.infinity,
                height: 52,
                child: FilledButton(
                  onPressed: _creating ? null : _create,
                  style: FilledButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                  child: _creating
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Create group'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
