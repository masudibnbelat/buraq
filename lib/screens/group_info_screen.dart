// Location: lib/screens/group_info_screen.dart
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/api_config.dart';
import '../models/models.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/chat_pins.dart';
import '../services/friend_requests.dart';
import '../services/group_meta.dart';
import '../services/local_db.dart';
import '../services/media_convert.dart';
import '../widgets/chat_sheets.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import 'group_call_screen.dart';
import 'profile_screen.dart';

/// Group profile page (v1.4.12): tap a group header to get here.
/// Avatar + name + member count, members with roles, admin actions,
/// media & files, mute, pin display, leave.
///
/// SERVER IS THE SOURCE OF TRUTH (v1.8.9 / server 1.0.4): renames,
/// adds/removes, nicknames, the photo and invites now live on the
/// server — EVERY member can change them (no admin gate), and
/// every member's phone sees the same values. A member added here
/// receives the group's messages for real, a removed member stops
/// receiving them, and a leaver is really gone. Group calls and
/// read receipts work across phones (peer-to-peer signals).
class GroupInfoScreen extends StatefulWidget {
  const GroupInfoScreen({super.key, required this.chat});
  final ChatItem chat;

  @override
  State<GroupInfoScreen> createState() => _GroupInfoScreenState();
}

class _GroupInfoScreenState extends State<GroupInfoScreen>
    with SingleTickerProviderStateMixin {
  GroupMeta? _meta;

  /// Pinned messages for this group (v1.6.23, multi-pin list).
  ChatPins? _pins;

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

  /// Members from the server (v1.8.9) — the ChatItem list is only
  /// the fallback until the first refresh lands.
  List<String> get _members => _serverMembers ?? widget.chat.members;
  List<String>? _serverMembers;

  /// Name from the server (v1.8.9) — the ChatItem name is only the
  /// fallback until the first refresh lands.
  String get _displayName => (_serverName != null && _serverName!.isNotEmpty)
      ? _serverName!
      : widget.chat.name;
  String? _serverName;

  /// Group photo URL (v1.8.9): the server photo with its ?v=
  /// version, or null when the group has no photo yet.
  String? _photoUrl;

  /// Stable invite code for this group (v1.8.9) — one per group,
  /// fetched once on open so the invite row + QR modal never wait
  /// on the network when opened.
  String? _inviteCode;

  /// Shareable invite link for this group, or null until the code
  /// is fetched.
  String? get _inviteLink => _inviteCode == null
      ? null
      : '${ApiConfig.baseUrl}/invite-group/$_inviteCode';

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
    final pins = await ChatPins.load(widget.chat.id, groupId: _groupId);
    if (!mounted) return;
    setState(() {
      _meta = meta;
      _pins = pins;
    });
    await _refreshFromServer();
  }

  /// Fresh name / members / nicknames / photo from the server
  /// (v1.8.9): the server is the source of truth now — a rename,
  /// add, nickname or photo change on another phone shows here on
  /// every open. Silent on failure — the ChatItem values stay as
  /// the fallback.
  Future<void> _refreshFromServer() async {
    final token = AuthService.instance.token;
    if (token == null) return;
    try {
      final data = await ApiClient().getGroup(token, _groupId);
      final members = (data['members'] as List? ?? [])
          .map((e) => e.toString())
          .toList();
      final nicks = <String, String>{
        for (final e in (data['nicknames'] as Map? ?? {}).entries)
          e.key.toString(): e.value.toString(),
      };
      final hasPhoto = data['has_photo'] as bool? ?? false;
      final version = (data['photo_version'] as num?)?.toInt() ?? 0;
      if (_meta != null) await _meta!.syncNicknames(nicks);
      if (!mounted) return;
      setState(() {
        _serverName = data['name'] as String?;
        _serverMembers = members;
        _photoUrl = hasPhoto
            ? ApiClient().groupPhotoUrl(_groupId, version)
            : null;
      });
    } catch (_) {
      // Offline: the ChatItem values stay as the fallback.
    }
    // The invite code (stable per group) — fetched once, so the
    // invite row + QR modal never wait on the network when opened.
    if (_inviteCode == null) {
      try {
        final invite = await ApiClient().createGroupInvite(token, _groupId);
        if (mounted) {
          setState(() => _inviteCode = invite['invite_code'] as String?);
        }
      } catch (_) {}
    }
  }

  /// Pinned-messages modal (v1.6.23): tap a pinned message to
  /// jump to it in the chat — pop back with its id.
  Future<void> _showPinned() async {
    final jumpId = await showPinnedMessagesSheet(
      context,
      chatId: widget.chat.id,
      groupId: _groupId,
      isGroup: true,
    );
    if (mounted) {
      final pins = await ChatPins.load(widget.chat.id, groupId: _groupId);
      if (mounted) setState(() => _pins = pins);
    }
    if (jumpId != null && jumpId.isNotEmpty && mounted) {
      Navigator.pop(context, jumpId);
    }
  }

  /// Media-and-Files modal (v1.6.23): Photos | Videos |
  /// Documents | Links for this group.
  Future<void> _showMediaFiles() async {
    await showMediaFilesSheet(context, chatId: widget.chat.id);
  }

  Future<void> _rename() async {
    // Any member may rename (v1.8.9) — no admin gate. The server
    // is the source of truth, so the new name shows in the chat
    // list, the inbox header and on every member's phone.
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
    if (name == null || name.isEmpty || !mounted) return;
    final token = AuthService.instance.token;
    if (token == null) return;
    try {
      final data = await ApiClient().renameGroup(token, _groupId, name);
      if (!mounted) return;
      setState(() => _serverName = data['name'] as String? ?? name);
      showInfoSnack(context, 'Group name changed.');
    } on ApiException catch (e) {
      if (mounted) showInfoSnack(context, e.message);
    } catch (_) {
      if (mounted) {
        showInfoSnack(context, 'Could not change the name. Try again.');
      }
    }
  }

  Future<void> _addMembers() async {
    // Any member may add (v1.8.9) — including re-adding a member
    // who was removed: they are simply not in the member list any
    // more, so the friend picker offers them again. The server
    // adds them for real, so they receive the group's messages.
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
    final token = AuthService.instance.token;
    if (token == null) return;
    var added = 0;
    var failed = '';
    for (final u in picked) {
      try {
        await ApiClient().addGroupMember(token, _groupId, u);
        added++;
      } on ApiException catch (e) {
        failed = e.message;
      } catch (_) {
        failed = 'Could not add @$u.';
      }
    }
    await _refreshFromServer();
    if (!mounted) return;
    if (added > 0) {
      showInfoSnack(
        context,
        added == 1 ? 'Member added.' : '$added members added.',
      );
    } else if (failed.isNotEmpty) {
      showInfoSnack(context, failed);
    }
  }

  Future<void> _toggleAdmin(String username) async {
    // Any member may promote / demote (v1.8.9) — the admin label
    // gates nothing any more.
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
    // Any member may remove any member (v1.8.9) — no admin gate,
    // no last-admin guard (the admin label gates nothing). The
    // server removes them for real, so they stop receiving the
    // group's messages; their phone drops the group too.
    if (username == _me) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Remove @$username?'),
        content: const Text(
          'They will no longer be in this group and will stop receiving its messages.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          // v1.7.0: shared pill — danger.
          BuraqPillButton(
            label: 'Remove',
            onPressed: () => Navigator.pop(ctx, true),
            variant: BuraqPillVariant.danger,
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    final token = AuthService.instance.token;
    if (token == null) return;
    try {
      await ApiClient().removeGroupMember(token, _groupId, username);
      await _refreshFromServer();
      if (mounted) {
        showInfoSnack(context, '@$username removed from the group.');
      }
    } on ApiException catch (e) {
      if (mounted) showInfoSnack(context, e.message);
    } catch (_) {
      if (mounted) {
        showInfoSnack(context, 'Could not remove @$username. Try again.');
      }
    }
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
    if (nick == null || !mounted) return;
    // Any member may nickname any member (v1.8.9) — the nickname
    // lives on the server now, so every member sees the same name.
    final token = AuthService.instance.token;
    if (token == null) return;
    try {
      await ApiClient().setGroupNickname(token, _groupId, username, nick);
      await _refreshFromServer();
    } on ApiException catch (e) {
      if (mounted) showInfoSnack(context, e.message);
    } catch (_) {
      if (mounted) {
        showInfoSnack(context, 'Could not set the nickname. Try again.');
      }
    }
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
          // v1.7.0: shared pill — danger.
          BuraqPillButton(
            label: 'Leave',
            onPressed: () => Navigator.pop(ctx, true),
            variant: BuraqPillVariant.danger,
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    // Leave for real (v1.8.9): the server drops the membership,
    // so the leaver stops receiving the group's messages — the
    // old local-only leave kept them on the server's member list.
    final token = AuthService.instance.token;
    if (token != null) {
      try {
        await ApiClient().leaveGroup(token, _groupId);
      } on ApiException catch (e) {
        if (mounted) showInfoSnack(context, e.message);
        return;
      } catch (_) {
        if (mounted) {
          showInfoSnack(context, 'Could not leave the group. Try again.');
        }
        return;
      }
    }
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

  /// Change the group photo (v1.8.9): any member may do it. Pick
  /// from the gallery or camera, resize to 512 px WebP (JPEG
  /// fallback, same as the profile photo), upload — the new photo
  /// shows in the chat list, the inbox header and here at once
  /// (server photo version).
  Future<void> _changePhoto() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_rounded),
              title: const Text('Choose from gallery'),
              onTap: () => Navigator.pop(ctx, 'gallery'),
            ),
            ListTile(
              leading: const Icon(Icons.camera_alt_rounded),
              title: const Text('Take a photo'),
              onTap: () => Navigator.pop(ctx, 'camera'),
            ),
            if (_photoUrl != null)
              ListTile(
                leading: const Icon(Icons.delete_rounded),
                title: const Text('Remove photo'),
                onTap: () => Navigator.pop(ctx, 'remove'),
              ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    final token = AuthService.instance.token;
    if (token == null) return;
    if (choice == 'remove') {
      try {
        await ApiClient().deleteGroupPhoto(token, _groupId);
        await _refreshFromServer();
        if (mounted) showInfoSnack(context, 'Group photo removed.');
      } on ApiException catch (e) {
        if (mounted) showInfoSnack(context, e.message);
      } catch (_) {
        if (mounted) {
          showInfoSnack(context, 'Could not remove the photo. Try again.');
        }
      }
      return;
    }
    final picked = await ImagePicker().pickImage(
      source: choice == 'camera' ? ImageSource.camera : ImageSource.gallery,
      maxWidth: 1024,
      maxHeight: 1024,
    );
    if (picked == null || !mounted) return;
    final bytes = await picked.readAsBytes();
    final converted = await MediaConvert.convertAvatarForUpload(bytes);
    if (converted == null) {
      if (mounted) {
        showInfoSnack(context, 'Could not read that photo. Try another one.');
      }
      return;
    }
    try {
      // WebP first (server 1.0.4). An old server 400s WebP — retry
      // once as JPEG instead of showing a failure (same pattern as
      // the profile photo).
      try {
        await ApiClient().uploadGroupPhoto(
          token,
          _groupId,
          converted.bytes,
          converted.contentType,
        );
      } on ApiException catch (e) {
        if (!e.isAvatarFormatRejected) rethrow;
        final jpeg = await MediaConvert.convertAvatarForUpload(
          bytes,
          webp: false,
        );
        if (jpeg == null) {
          if (mounted) {
            showInfoSnack(
              context,
              'Could not read that photo. Try another one.',
            );
          }
          return;
        }
        await ApiClient().uploadGroupPhoto(
          token,
          _groupId,
          jpeg.bytes,
          jpeg.contentType,
        );
      }
      await _refreshFromServer();
      if (mounted) showInfoSnack(context, 'Group photo updated.');
    } on ApiException catch (e) {
      if (mounted) showInfoSnack(context, e.message);
    } catch (_) {
      if (mounted) {
        showInfoSnack(context, 'Could not update the photo. Try again.');
      }
    }
  }

  /// Copy the invite link to the clipboard.
  Future<void> _copyInviteLink() async {
    final link = _inviteLink;
    if (link == null) {
      showInfoSnack(context, 'Invite link is not ready yet. Try again.');
      return;
    }
    await Clipboard.setData(ClipboardData(text: link));
    if (mounted) showInfoSnack(context, 'Invite link copied');
  }

  /// Group invite modal (v1.8.9): the QR code + the invite link,
  /// with Copy / Share — the same modal language as a profile's
  /// QR modal. The QR encodes the in-app form
  /// (buraq://group-invite/<code>); Copy / Share send the https
  /// link, which opens the server's join page in a browser.
  Future<void> _showInviteModal() async {
    if (_inviteCode == null) {
      final token = AuthService.instance.token;
      if (token != null) {
        try {
          final invite = await ApiClient().createGroupInvite(token, _groupId);
          if (!mounted) return;
          setState(() => _inviteCode = invite['invite_code'] as String?);
        } catch (_) {}
      }
    }
    if (!mounted) return;
    final link = _inviteLink;
    if (link == null) {
      showInfoSnack(context, 'Could not load the invite link. Try again.');
      return;
    }
    final qrData = 'buraq://group-invite/$_inviteCode';
    final groupName = _displayName;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                groupName,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                link,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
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
                  data: qrData,
                  version: QrVersions.auto,
                  size: 200,
                  backgroundColor: Colors.white,
                  embeddedImage: const AssetImage('assets/app_logo.png'),
                  embeddedImageStyle: const QrEmbeddedImageStyle(
                    size: Size(48, 48),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  BuraqPillButton(
                    icon: Icons.copy_rounded,
                    label: 'Copy link',
                    onPressed: () {
                      Navigator.pop(ctx);
                      _copyInviteLink();
                    },
                    variant: BuraqPillVariant.neutral,
                  ),
                  SizedBox(width: Responsive.wPct(ctx, 0.033)),
                  BuraqPillButton(
                    icon: Icons.share_rounded,
                    label: 'Share',
                    onPressed: () {
                      Navigator.pop(ctx);
                      SharePlus.instance.share(
                        ShareParams(text: 'Join $groupName on Tabut: $link'),
                      );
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
    final pinnedCount = _pins?.pins.length ?? 0;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Group info'),
        actions: [
          // Group invite (v1.8.9): the QR icon opens the invite
          // modal — QR + link + Copy/Share — like a profile's QR.
          IconButton(
            icon: const Icon(Icons.qr_code_rounded),
            tooltip: 'Invite link',
            onPressed: _showInviteModal,
          ),
        ],
      ),
      body: ResponsiveCenter(
        maxWidth: 720,
        padding: 0,
        child: ListView(
          padding: EdgeInsets.all(pad),
          children: [
            // v1.4.16 header: BIG image, name, member count,
            // then Message | Audio call | Video call round icons.
            // The photo is the same GroupAvatar the chat list and
            // the inbox header use (v1.8.9) — tap it (or the
            // 'Change group photo' row below) to change it.
            ScaleTransition(
              scale: _avatarIn,
              child: FadeTransition(
                opacity: _avatarIn,
                child: Center(
                  child: GestureDetector(
                    onTap: _changePhoto,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        GroupAvatar(imageUrl: _photoUrl, radius: 64),
                        Positioned(
                          right: 0,
                          bottom: 0,
                          child: CircleAvatar(
                            radius: 16,
                            backgroundColor: scheme.primary,
                            child: Icon(
                              Icons.camera_alt_rounded,
                              size: 16,
                              color: scheme.onPrimary,
                            ),
                          ),
                        ),
                      ],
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
                    // Pinned messages (v1.6.23): a row with the
                    // count — tap opens the modal listing this
                    // group's pins; tapping one jumps the chat to it.
                    ListTile(
                      leading: const Icon(Icons.push_pin_rounded),
                      title: const Text('Pinned messages'),
                      subtitle: Text(
                        pinnedCount == 0
                            ? 'No pinned messages'
                            : '$pinnedCount pinned',
                      ),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: _showPinned,
                    ),
                    SwitchListTile(
                      title: const Text('Mute notifications'),
                      value: _meta?.muted ?? false,
                      onChanged: (v) async {
                        await _meta!.setMuted(v);
                        if (mounted) setState(() {});
                      },
                    ),
                    // Every member may change the name, add
                    // members, change the photo and copy the invite
                    // link (v1.8.9) — no admin gate on any of these.
                    ListTile(
                      leading: const Icon(Icons.edit_rounded),
                      title: const Text('Change group name'),
                      onTap: _rename,
                    ),
                    ListTile(
                      leading: const Icon(Icons.person_add_rounded),
                      title: const Text('Add member'),
                      onTap: _addMembers,
                    ),
                    ListTile(
                      leading: const Icon(Icons.photo_camera_rounded),
                      title: const Text('Change group photo'),
                      onTap: _changePhoto,
                    ),
                    ListTile(
                      leading: const Icon(Icons.link_rounded),
                      title: const Text('Invite link'),
                      subtitle: Text(
                        _inviteLink ?? 'Loading…',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: const Icon(Icons.copy_rounded),
                      onTap: _copyInviteLink,
                    ),
                    const Divider(),
                    // Media and Files (v1.6.23): Photos | Videos |
                    // Documents | Links for this group, grouped by
                    // date — behind this card's modal now, instead
                    // of the old inline grid.
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.perm_media_rounded),
                        title: const Text('Media and Files'),
                        subtitle: const Text(
                          'Photos, videos, documents & links',
                        ),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: _showMediaFiles,
                      ),
                    ),
                    const Divider(),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        'Members (${_members.length})',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                    // v1.8.9 — one clean row per member: photo,
                    // name, role pill, and a ⋮ menu with every
                    // member action for everyone (no admin gate).
                    // Tapping a member's photo opens their profile
                    // modal (same design as the profile view).
                    Card(
                      margin: EdgeInsets.zero,
                      child: Column(
                        children: [
                          for (final u in _members)
                            ListTile(
                              leading: GestureDetector(
                                onTap: () => showMemberProfileModal(
                                  context,
                                  username: u,
                                ),
                                child: UserAvatar(
                                  name: _meta?.nicknames[u] ?? u,
                                  color: Colors.teal,
                                  imageUrl: ApiClient().avatarUrl(u),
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
                                  if (u != _me)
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
                                  else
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
                    // v1.7.0: the shared pill component — danger,
                    // large, full width. (Was scheme.error bright
                    // red; the pill's dark red matches Delete.)
                    BuraqPillButton(
                      icon: Icons.exit_to_app_rounded,
                      label: 'Leave group',
                      onPressed: _leave,
                      variant: BuraqPillVariant.danger,
                      fullWidth: true,
                      large: true,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Name, photo, members and nicknames sync to all members.',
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
                  // v1.7.0: shared pill — primary, expanded.
                  BuraqPillButton(
                    label: 'Add (${_picked.length})',
                    onPressed: () => Navigator.pop(context, _picked.toList()),
                    variant: BuraqPillVariant.primary,
                    expanded: true,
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
        color: selected ? scheme.primaryContainer : scheme.surfaceContainerHigh,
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
                Checkbox(value: selected, onChanged: (_) => _toggle(u)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
