// Location: lib/screens/group_info_screen.dart
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/api_config.dart';
import '../models/models.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/black_hole_service.dart';
import '../services/builtin_avatar.dart';
import '../services/chat_pins.dart';
import '../services/e2ee_service.dart';
import '../services/friend_requests.dart';
import '../services/group_meta.dart';
import '../services/local_db.dart';
import '../services/media_convert.dart';
import '../services/photo_key_service.dart';
import '../widgets/chat_sheets.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import 'avatar_picker_sheet.dart';
import 'avatar_viewer.dart';
import 'group_call_screen.dart';
import 'media_gallery_panel.dart';
import 'photo_editor_screen.dart';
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

  /// First-paint photo (v1.9.9): _photoUrl is null until
  /// _refreshFromServer lands, and GroupAvatar with a null URL
  /// paints the built-in illustration — which flashed the OLD
  /// photo on open (group "fucklore": the heart first, then the
  /// party popper once the fetch returned, while the chat list
  /// already showed the party popper). The ChatItem Home built
  /// already carries the photo URL from the prefs cache
  /// (`group_photo_<id>` / `group_photo_v_<id>`) — the same value
  /// the list paints — so seed the first paint from it. The
  /// server refresh still wins when it lands: it overwrites
  /// _photoUrl, and the same URL means no rebuild flicker.
  String? get _effectivePhotoUrl => _photoUrl ?? widget.chat.avatarUrl;

  /// Stable invite code for this group (v1.8.9) — one per group,
  /// fetched once on open so the QR modal never waits on the
  /// network when opened.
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
      // Keep the shared photo cache current (v1.9.9): Home paints
      // the chat list from these prefs keys, and this screen's
      // first paint seeds from the ChatItem built on them — so a
      // photo changed here must land in the cache at once, not
      // only on Home's next poll, or the next open flashes the
      // old photo again.
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool('group_photo_$_groupId', hasPhoto);
        await prefs.setInt('group_photo_v_$_groupId', version);
      } catch (_) {}
      if (_meta != null) await _meta!.syncNicknames(nicks);
      if (!mounted) return;
      setState(() {
        _serverName = data['name'] as String?;
        _serverMembers = members;
        _photoUrl = hasPhoto
            ? ApiClient().groupPhotoUrl(_groupId, version)
            : null;
      });
      // Photo E2EE (v2.3.0): make sure the group photo key is
      // held — if not, members are asked for it.
      if (hasPhoto) {
        unawaited(
          PhotoKeyService.instance.ensureGroupPhotoKey(_groupId, members),
        );
      }
    } catch (_) {
      // Offline: the ChatItem values stay as the fallback.
    }
    // The invite code (stable per group) — fetched once, so the
    // QR modal never waits on the network when opened.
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
    // v1.9.0: the modern sheet, not the plain dialog.
    final name = await _showEditTextSheet(
      title: 'Group name',
      subtitle: 'This name shows for everyone in the group.',
      label: 'Group name',
      icon: Icons.group_rounded,
      initial: _displayName,
      saveLabel: 'Save',
      maxLength: 32,
      emptyError: 'Enter a group name.',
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
    // Black Hole (v2.7.2): the add-member picker is a contacts
    // list — a hidden contact shows NOWHERE, so they cannot be
    // picked back into the group from here either.
    final hidden = await BlackHoleService.loadHiddenChatIds();
    final friends = FriendRequestStore.instance.accepted
        .where(
          (u) =>
              u != _me &&
              !_members.contains(u) &&
              !BlackHoleService.isUsernameHidden(hidden, u),
        )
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
        // Photo E2EE (v2.3.0): a new member cannot see the group
        // photo until they hold its key — push it to them now (if
        // I have it). Otherwise they request it when the group
        // loads, which also works.
        final key = await E2eeService.instance.groupPhotoKeyFor(_groupId);
        if (key != null) {
          unawaited(
            PhotoKeyService.instance.pushGroupPhotoKeyTo(_groupId, u, key),
          );
        }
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
    // v1.9.0: the same modern sheet as the group name.
    final nick = await _showEditTextSheet(
      title: 'Nickname for @$username',
      subtitle: 'Leave empty to use the username.',
      label: 'Nickname',
      icon: Icons.edit_rounded,
      initial: _meta?.nicknames[username] ?? '',
      saveLabel: 'Save',
      maxLength: 32,
      allowEmpty: true,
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

  /// Modern text-edit sheet (v1.9.0): the app's modern sheet
  /// language (Black Hole / recovery-words sheets) — lifted
  /// surfaceContainerHigh sheet, drag handle, filled rounded
  /// field with no underline, primary pill. Replaces the old
  /// plain AlertDialog for the group name and nicknames.
  /// Returns the trimmed text, or null on dismiss.
  Future<String?> _showEditTextSheet({
    required String title,
    required String subtitle,
    required String label,
    required IconData icon,
    required String initial,
    required String saveLabel,
    required int maxLength,
    bool allowEmpty = false,
    String? emptyError,
  }) {
    return showModalBottomSheet<String?>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => _EditTextSheet(
        title: title,
        subtitle: subtitle,
        label: label,
        icon: icon,
        initial: initial,
        saveLabel: saveLabel,
        maxLength: maxLength,
        allowEmpty: allowEmpty,
        emptyError: emptyError,
      ),
    );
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

  /// Change the group photo (v1.8.9): any member may do it.
  /// v1.9.0: the source sheet is the big-tile sheet from the
  /// profile photo flow, and the gallery is the SHARED photo
  /// manager grid (MediaGalleryPanel, single-pick — newest
  /// first, album switcher), not the plain system picker.
  /// The camera still uses image_picker, and the upload path
  /// below (resize to 512 px WebP, JPEG fallback, server
  /// version bump) is unchanged — the new photo still shows
  /// in the chat list, the inbox header and here at once.
  Future<void> _changePhoto() async {
    final choice = await _showPhotoSourceSheet();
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
    // Gallery: the shared inbox panel (single-pick, newest
    // first). Camera: image_picker as before. Avatar: one of
    // the 12 built-in illustrations, rasterized to PNG here so
    // it goes through the same convert + upload path as a real
    // photo (v1.9.3) — the server stores it as the group
    // photo, so every member sees it. Either way the bytes
    // below go through the same convert + upload path.
    Uint8List bytes;
    if (choice == 'avatar') {
      final asset = await showBuiltinAvatarPicker(
        context,
        // Pre-select the illustration this group already
        // shows when it has no photo.
        currentAsset: _effectivePhotoUrl == null
            ? builtinAvatarAssetFor(_groupId)
            : null,
      );
      if (asset == null || !mounted) return;
      final png = await renderBuiltinAvatarPng(asset);
      if (png == null) {
        if (mounted) {
          showInfoSnack(context, 'Could not read that avatar. Try again.');
        }
        return;
      }
      bytes = png;
    } else if (choice == 'gallery') {
      final entity = await _pickGroupPhotoFromGallery();
      if (entity == null || !mounted) return;
      final file = await entity.loadFile();
      if (file == null || !mounted) return;
      // Square-crop step (v2.6.1): open photo editor locked to 1:1
      // so the group photo is always a square, same as profile photos.
      final edited = await Navigator.push<PhotoEditResult?>(
        context,
        MaterialPageRoute(
          builder: (_) => PhotoEditorScreen(
            imagePath: file.path,
            title: 'Crop photo',
            squareCropOnly: true,
          ),
        ),
      );
      if (edited == null || !mounted) return;
      bytes = await File(edited.path).readAsBytes();
    } else {
      final picked = await ImagePicker().pickImage(
        source: ImageSource.camera,
        maxWidth: 1024,
        maxHeight: 1024,
      );
      if (picked == null || !mounted) return;
      bytes = await picked.readAsBytes();
    }
    final converted = await MediaConvert.convertAvatarForUpload(bytes);
    if (converted == null) {
      if (mounted) {
        showInfoSnack(context, 'Could not read that photo. Try another one.');
      }
      return;
    }
    try {
      // Photo E2EE (v2.3.0): every group photo gets a FRESH key —
      // whoever changes the photo generates it, encrypts the bytes,
      // and pushes the key 1-1 to every current member after the
      // upload succeeds (an ex-member keeps the old key, which
      // only opens the old photo). A pre-1.1.6 server rejects the
      // opaque bytes — the plaintext upload below runs instead.
      String? freshKey;
      var uploadedEncrypted = false;
      try {
        freshKey = E2eeService.newPhotoKey();
        final encrypted = await E2eeService.encryptPhotoBytes(
          converted.bytes,
          freshKey,
        );
        await ApiClient().uploadGroupPhoto(
          token,
          _groupId,
          encrypted,
          'application/octet-stream',
        );
        uploadedEncrypted = true;
      } on ApiException catch (e) {
        if (!e.isEncryptedPhotoRejected) rethrow;
        freshKey = null;
      }
      if (uploadedEncrypted && freshKey != null) {
        await E2eeService.instance.storeGroupPhotoKey(_groupId, freshKey);
        unawaited(
          PhotoKeyService.instance.pushGroupPhotoKey(
            _groupId,
            _members,
            freshKey,
          ),
        );
      } else {
        // WebP first (server 1.0.4). An old server 400s WebP —
        // retry once as JPEG instead of showing a failure (same
        // pattern as the profile photo).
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

  /// Photo source sheet (v1.9.0): big tiles in the New chat
  /// sheet's language — was plain ListTiles (Choose from
  /// gallery / Take a photo). Same return contract as the old
  /// sheet: 'gallery' | 'camera' | 'avatar' (v1.9.3: pick one
  /// of the 12 built-in illustrations) | 'remove' (only when
  /// a photo is set), null on dismiss.
  Future<String?> _showPhotoSourceSheet() {
    return showModalBottomSheet<String>(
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
                'Change group photo',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  color: Theme.of(ctx).colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Pick a new photo for this group.',
                style: TextStyle(
                  fontSize: 14,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              SlideFadeIn(
                delay: const Duration(milliseconds: 40),
                child: _photoSourceTile(
                  ctx,
                  icon: Icons.photo_rounded,
                  title: 'Choose from gallery',
                  subtitle: 'Latest photos first',
                  onTap: () => Navigator.pop(ctx, 'gallery'),
                ),
              ),
              const SizedBox(height: 12),
              SlideFadeIn(
                delay: const Duration(milliseconds: 80),
                child: _photoSourceTile(
                  ctx,
                  icon: Icons.camera_alt_rounded,
                  title: 'Take a photo',
                  subtitle: 'Use the camera',
                  onTap: () => Navigator.pop(ctx, 'camera'),
                ),
              ),
              const SizedBox(height: 12),
              SlideFadeIn(
                delay: const Duration(milliseconds: 100),
                child: _photoSourceTile(
                  ctx,
                  icon: Icons.face_rounded,
                  title: 'Choose an avatar',
                  subtitle: 'Built-in illustrations',
                  onTap: () => Navigator.pop(ctx, 'avatar'),
                ),
              ),
              if (_effectivePhotoUrl != null) ...[
                const SizedBox(height: 12),
                SlideFadeIn(
                  delay: const Duration(milliseconds: 120),
                  child: _photoSourceTile(
                    ctx,
                    icon: Icons.delete_rounded,
                    title: 'Remove photo',
                    subtitle: 'Back to the built-in avatar',
                    danger: true,
                    onTap: () => Navigator.pop(ctx, 'remove'),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// One big tile for the photo source sheet — the New chat
  /// sheet tile (home_screen _newSheetTile), same as the
  /// profile photo sheet (settings _avatarSheetTile): tinted
  /// rounded icon tile, title + subtitle, chevron. % sizes
  /// with the same caps. `danger` tints it red for Remove.
  Widget _photoSourceTile(
    BuildContext ctx, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    bool danger = false,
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
                    color: danger
                        ? scheme.errorContainer
                        : scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(
                    icon,
                    size: math.min(Responsive.wPct(ctx, 0.067), 26.0),
                    color: danger
                        ? scheme.onErrorContainer
                        : scheme.onPrimaryContainer,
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

  /// Group-photo gallery (v1.9.0): the inbox gallery panel in
  /// single-pick mode — the SAME picker as the profile photo
  /// (settings _pickAvatarFromGallery) — a taller sheet (3/4
  /// of the screen) with the Recents grid, newest first, and
  /// an album switcher. Tapping a photo pops the sheet with
  /// that asset; dismissing returns null and nothing changes.
  Future<AssetEntity?> _pickGroupPhotoFromGallery() {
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
                  embeddedImage: const AssetImage('assets/app_logo_qr.png'),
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

  /// Mute bell (v1.9.6): the 4th round button under the group
  /// name — the ONLY mute control (the 'Mute notifications'
  /// card row was removed in v1.9.8 — the bell above already
  /// does it). Toggles GroupMeta.muted and rebuilds the
  /// screen so the bell's filled/slashed state follows.
  Future<void> _toggleMute() async {
    final meta = _meta;
    if (meta == null) return;
    await meta.setMuted(!meta.muted);
    if (mounted) setState(() {});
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
            // the inbox header use (v1.8.9). Tap the photo to
            // open it full screen (v1.9.4) — Back + Save; the
            // camera badge still changes the photo (v2.0.4:
            // the 'Change group photo' row below is gone —
            // the badge is the only photo control now).
            ScaleTransition(
              scale: _avatarIn,
              child: FadeTransition(
                opacity: _avatarIn,
                child: Center(
                  child: GestureDetector(
                    onTap: () => openProfilePhotoViewer(
                      context,
                      displayName: _displayName,
                      imageUrl: _effectivePhotoUrl,
                      avatarKey: _groupId,
                    ),
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        GroupAvatar(
                          imageUrl: _effectivePhotoUrl,
                          radius: 64,
                          avatarKey: _groupId,
                        ),
                        Positioned(
                          right: 0,
                          bottom: 0,
                          child: GestureDetector(
                            onTap: _changePhoto,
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
                    const SizedBox(width: 20),
                    // Mute bell (v1.9.6): 4th round button —
                    // same GroupMeta.muted as the card row.
                    // Muted = filled primary + bell-off;
                    // unmuted = plain bell. 4 x 56 + 3 x 20 =
                    // 284 px, fits a 360 px phone.
                    _RoundAction(
                      icon: (_meta?.muted ?? false)
                          ? Icons.notifications_off_rounded
                          : Icons.notifications_rounded,
                      tooltip: (_meta?.muted ?? false)
                          ? 'Unmute notifications'
                          : 'Mute notifications',
                      filled: _meta?.muted ?? false,
                      delay: 3,
                      onTap: _toggleMute,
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
                    // v1.9.0: the actions above Media and Files
                    // live in ONE bordered card — the same Card
                    // as the Members card below — so the page
                    // reads as neat sections instead of bare
                    // rows. (The separate Invite link row is
                    // gone: the AppBar QR icon + its modal
                    // already show the link with Copy/Share.)
                    Card(
                      margin: EdgeInsets.zero,
                      child: Column(
                        children: [
                          // Pinned messages (v1.6.23): a row with
                          // the count — tap opens the modal
                          // listing this group's pins; tapping
                          // one jumps the chat to it.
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
                          // Every member may change the name, add
                          // members and change the photo (v1.8.9)
                          // — no admin gate on any of these.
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
                          // v2.0.4: the 'Change group photo' row is
                          // gone — the camera badge on the photo
                          // above opens the same sheet (gallery /
                          // camera / avatar / Remove photo).
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    // Media and Files (v1.6.23): Photos | Videos |
                    // Documents | Links for this group, grouped by
                    // date — behind this card's modal now, instead
                    // of the old inline grid.
                    Card(
                      margin: EdgeInsets.zero,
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
                    const SizedBox(height: 12),
                    // v2.0.4: more air around the Members
                    // section — the header's vertical padding is
                    // 12 (was 8), matching the 12 px section
                    // gaps used elsewhere on this page.
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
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
                                  avatarKey: u,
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
                    // v2.0.4: more air below the members card
                    // before Leave group (was 16).
                    const SizedBox(height: 24),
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

/// One text field on the modern sheet (v1.9.0): drag handle,
/// title + subtitle, filled rounded field, error line, and a
/// full-width primary pill. The counter is hidden
/// (counterText: '') — the old dialog's "5/32" is gone.
class _EditTextSheet extends StatefulWidget {
  const _EditTextSheet({
    required this.title,
    required this.subtitle,
    required this.label,
    required this.icon,
    required this.initial,
    required this.saveLabel,
    required this.maxLength,
    required this.allowEmpty,
    required this.emptyError,
  });
  final String title;
  final String subtitle;
  final String label;
  final IconData icon;
  final String initial;
  final String saveLabel;
  final int maxLength;
  final bool allowEmpty;
  final String? emptyError;

  @override
  State<_EditTextSheet> createState() => _EditTextSheetState();
}

class _EditTextSheetState extends State<_EditTextSheet> {
  late final TextEditingController _ctrl = TextEditingController(
    text: widget.initial,
  );
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _ctrl.text.trim();
    if (text.isEmpty && !widget.allowEmpty) {
      setState(() => _error = widget.emptyError ?? 'Enter a name.');
      return;
    }
    Navigator.pop(context, text);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          Responsive.wPct(context, 0.05),
          Responsive.hPct(context, 0.012),
          Responsive.wPct(context, 0.05),
          MediaQuery.of(context).viewInsets.bottom +
              Responsive.hPct(context, 0.025),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: math.min(Responsive.wPct(context, 0.11), 40.0),
                height: math.max(Responsive.hPct(context, 0.006), 4.0),
                decoration: BoxDecoration(
                  color: scheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.018)),
            Text(
              widget.title,
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.05), 20.0),
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.006)),
            Text(
              widget.subtitle,
              style: TextStyle(
                fontSize: math.min(Responsive.wPct(context, 0.036), 14.0),
                color: scheme.onSurfaceVariant,
              ),
            ),
            SizedBox(height: Responsive.hPct(context, 0.02)),
            TextField(
              controller: _ctrl,
              autofocus: true,
              maxLength: widget.maxLength,
              decoration: _editFieldDecoration(
                label: widget.label,
                icon: widget.icon,
              ),
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
            ),
            if (_error != null) ...[
              SizedBox(height: Responsive.hPct(context, 0.012)),
              Row(
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    size: 16,
                    color: scheme.error,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _error!,
                      style: TextStyle(fontSize: 13, color: scheme.error),
                    ),
                  ),
                ],
              ),
            ],
            SizedBox(height: Responsive.hPct(context, 0.02)),
            BuraqPillButton(
              label: widget.saveLabel,
              onPressed: _submit,
              variant: BuraqPillVariant.primary,
              fullWidth: true,
              large: true,
            ),
          ],
        ),
      ),
    );
  }
}

/// Filled input decoration — the app's modern input language
/// (same as the Black Hole / recovery-words sheets): a filled
/// rounded box with no underline, so the field lifts off the
/// sheet background.
InputDecoration _editFieldDecoration({required String label, IconData? icon}) {
  return InputDecoration(
    labelText: label,
    prefixIcon: icon == null ? null : Icon(icon),
    filled: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(16),
      borderSide: BorderSide.none,
    ),
    counterText: '',
  );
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
                  avatarKey: u,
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
