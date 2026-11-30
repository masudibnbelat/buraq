import 'package:flutter/material.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';

/// Create a group: a name + optional members (by username).
/// 0 members is allowed (a group of just me), 1 member is allowed,
/// and so is any number after that — every member is checked live
/// against the server before being added.
class GroupCreateScreen extends StatefulWidget {
  const GroupCreateScreen({super.key});

  @override
  State<GroupCreateScreen> createState() => _GroupCreateScreenState();
}

class _GroupCreateScreenState extends State<GroupCreateScreen> {
  final _nameCtrl = TextEditingController();
  final _memberCtrl = TextEditingController();
  final _members = <String>[];
  bool _checking = false;
  bool _creating = false;

  String get _me => AuthService.instance.username ?? '';

  @override
  void dispose() {
    _nameCtrl.dispose();
    _memberCtrl.dispose();
    super.dispose();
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
    try {
      exists = await ApiClient().userExists(username);
    } on ApiException catch (e) {
      if (mounted) showInfoSnack(context, e.message);
    } finally {
      if (mounted) setState(() => _checking = false);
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
      final group =
          await ApiClient().createGroup(token, name, _members);
      if (!mounted) return;
      Navigator.pop(context, group);
    } on ApiException catch (e) {
      if (mounted) showInfoSnack(context, e.message);
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pad = Responsive.horizontalPadding(context);
    return Scaffold(
      appBar: AppBar(title: const Text('New group')),
      body: ResponsiveCenter(
        maxWidth: 720,
        padding: 0,
        child: ListView(
          padding: EdgeInsets.all(pad),
          children: [
            TextField(
              controller: _nameCtrl,
              autofocus: true,
              maxLength: 32,
              decoration: const InputDecoration(
                labelText: 'Group name',
                border: OutlineInputBorder(),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.015)),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _memberCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Add member by username',
                      border: OutlineInputBorder(),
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
                  onPressed: _checking ? null : _addMember,
                ),
              ],
            ),
            SizedBox(height: Responsive.hPct(context, 0.01)),
            Text(
              '${_members.length} member${_members.length == 1 ? '' : 's'} — '
              '0 is fine, the group is just you.',
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
            ),
            SizedBox(height: Responsive.hPct(context, 0.01)),
            if (_members.isNotEmpty)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: _members
                    .map((m) => Chip(
                          label: Text('@$m'),
                          deleteIcon: const Icon(Icons.close_rounded, size: 18),
                          onDeleted: () => setState(() => _members.remove(m)),
                        ))
                    .toList(),
              ),
            SizedBox(height: Responsive.hPct(context, 0.03)),
            FilledButton(
              onPressed: _creating ? null : _create,
              child: _creating
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Create group'),
            ),
          ],
        ),
      ),
    );
  }
}
