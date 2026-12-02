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
      final group = await ApiClient().createGroup(token, name, _members);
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
    // Live group avatar: the first letter of the typed name, or a
    // group icon while the name is empty.
    final name = _nameCtrl.text.trim();
    return Scaffold(
      appBar: AppBar(title: const Text('New group')),
      body: ResponsiveCenter(
        maxWidth: 720,
        padding: 0,
        child: ListView(
          padding: EdgeInsets.all(pad),
          children: [
            // Hero avatar (v1.4.5): big blue tile with the live
            // first letter of the group name.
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
                // Each new chip pops in as it mounts (v1.4.5).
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
