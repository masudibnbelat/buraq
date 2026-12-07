// Location: lib/screens/group_create_screen.dart
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/black_hole_service.dart';
import '../services/builtin_avatar.dart';
import '../services/e2ee_service.dart';
import '../services/friend_requests.dart';
import '../services/group_meta.dart';
import '../services/media_convert.dart';
import '../services/photo_key_service.dart';
import '../widgets/common.dart';
import '../widgets/pill_button.dart';
import '../widgets/responsive.dart';
import 'avatar_picker_sheet.dart';

/// Create a group: a name + optional members.
/// 0 members is allowed (a group of just me), 1 member is allowed,
/// and so is any number after that.
///
/// v1.4.16 — there is NO username input on this page at all.
/// Members are picked ONLY from the buddies list below (accepted
/// contacts, search + multi-select checkboxes). The old "type a
/// username + tap +" flow (live `userExists` check) is deleted:
/// it hung/failed on a waking/slow server and looked dead, and
/// the user asked for it to be gone completely.
///
/// v2.0.6 — group avatar: tap the circle to pick a photo (gallery
/// / camera / built-in avatar). The group does not exist yet, so
/// the photo is uploaded right after the group is created.
/// The Create button is pinned to the bottom (it used to flow
/// right after the member list), and the member list scrolls
/// under it.
class GroupCreateScreen extends StatefulWidget {
  const GroupCreateScreen({super.key});

  @override
  State<GroupCreateScreen> createState() => _GroupCreateScreenState();
}

class _GroupCreateScreenState extends State<GroupCreateScreen> {
  final _nameCtrl = TextEditingController();
  final _searchCtrl = TextEditingController();
  final _members = <String>[];
  List<String> _friends = [];
  bool _creating = false;

  /// Group photo picked before creation, already converted to the
  /// upload size (512 px WebP). [_photoRawBytes] is kept for the
  /// JPEG fallback when an old server rejects WebP.
  Uint8List? _photoBytes;
  String? _photoContentType;
  Uint8List? _photoRawBytes;

  String get _me => AuthService.instance.username ?? '';

  @override
  void initState() {
    super.initState();
    _loadFriends();
  }

  Future<void> _loadFriends() async {
    await FriendRequestStore.instance.load();
    // Black Hole (v2.7.2): the member picker is a contacts list
    // — a hidden contact shows NOWHERE, so they cannot be
    // picked into a new group from here either.
    final hidden = await BlackHoleService.loadHiddenChatIds();
    if (!mounted) return;
    setState(() {
      _friends =
          FriendRequestStore.instance.accepted
              .where(
                (u) =>
                    u != _me &&
                    !BlackHoleService.isUsernameHidden(hidden, u),
              )
              .toList()
            ..sort();
    });
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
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

  /// Pick the group photo: gallery, camera, or a built-in avatar.
  /// The bytes are converted (512 px WebP) now and uploaded only
  /// after the group exists.
  Future<void> _pickPhoto() async {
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
              leading: const Icon(Icons.photo_rounded),
              title: const Text('Choose from gallery'),
              onTap: () => Navigator.pop(ctx, 'gallery'),
            ),
            ListTile(
              leading: const Icon(Icons.camera_alt_rounded),
              title: const Text('Take a photo'),
              onTap: () => Navigator.pop(ctx, 'camera'),
            ),
            ListTile(
              leading: const Icon(Icons.face_rounded),
              title: const Text('Choose an avatar'),
              subtitle: const Text('Built-in illustrations'),
              onTap: () => Navigator.pop(ctx, 'avatar'),
            ),
            if (_photoBytes != null)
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
    if (choice == 'remove') {
      setState(() {
        _photoBytes = null;
        _photoContentType = null;
        _photoRawBytes = null;
      });
      return;
    }
    Uint8List bytes;
    if (choice == 'avatar') {
      final asset = await showBuiltinAvatarPicker(context);
      if (asset == null || !mounted) return;
      final png = await renderBuiltinAvatarPng(asset);
      if (png == null) {
        if (mounted) {
          showInfoSnack(context, 'Could not read that avatar. Try again.');
        }
        return;
      }
      bytes = png;
    } else {
      final picked = await ImagePicker().pickImage(
        source: choice == 'camera' ? ImageSource.camera : ImageSource.gallery,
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
    if (!mounted) return;
    setState(() {
      _photoBytes = Uint8List.fromList(converted.bytes);
      _photoContentType = converted.contentType;
      _photoRawBytes = bytes;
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
      // Photo picked before creation: upload it now that the
      // group exists. A failed upload must not lose the group —
      // it just tells the user the photo did not go up.
      var photoFailed = false;
      if (groupId != null &&
          groupId.isNotEmpty &&
          _photoBytes != null &&
          _photoContentType != null) {
        // Photo E2EE (v2.3.0): a fresh key for this first photo —
        // encrypt, upload, then push the key to the members I
        // just added. A pre-1.1.6 server rejects the opaque bytes
        // and the plaintext upload below runs instead.
        final freshKey = E2eeService.newPhotoKey();
        var uploadedEncrypted = false;
        try {
          final encrypted = await E2eeService.encryptPhotoBytes(
            _photoBytes!,
            freshKey,
          );
          await ApiClient().uploadGroupPhoto(
            token,
            groupId,
            encrypted,
            'application/octet-stream',
          );
          uploadedEncrypted = true;
        } on ApiException catch (e) {
          if (!e.isEncryptedPhotoRejected) photoFailed = true;
        } catch (_) {
          photoFailed = true;
        }
        if (uploadedEncrypted) {
          await E2eeService.instance.storeGroupPhotoKey(groupId, freshKey);
          unawaited(
            PhotoKeyService.instance.pushGroupPhotoKey(
              groupId,
              _members,
              freshKey,
            ),
          );
        } else if (!photoFailed) {
          try {
            await ApiClient().uploadGroupPhoto(
              token,
              groupId,
              _photoBytes!,
              _photoContentType!,
            );
          } on ApiException catch (e) {
            if (e.isAvatarFormatRejected && _photoRawBytes != null) {
              final jpeg = await MediaConvert.convertAvatarForUpload(
                _photoRawBytes!,
                webp: false,
              );
              if (jpeg != null) {
                try {
                  await ApiClient().uploadGroupPhoto(
                    token,
                    groupId,
                    jpeg.bytes,
                    jpeg.contentType,
                  );
                } catch (_) {
                  photoFailed = true;
                }
              } else {
                photoFailed = true;
              }
            } else {
              photoFailed = true;
            }
          } catch (_) {
            photoFailed = true;
          }
        }
      }
      if (!mounted) return;
      if (photoFailed) {
        showInfoSnack(
          context,
          'Group created — the photo could not be uploaded. Change it from Group Info.',
        );
      }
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
        // v2.0.6: the list scrolls, the Create button stays fixed
        // at the bottom — it used to sit right under the list and
        // scroll away with a long buddy list.
        child: Column(
          children: [
            Expanded(
              child: ListView(
                padding: EdgeInsets.all(pad),
                children: [
                  SlideFadeIn(
                    delay: Duration.zero,
                    child: Center(
                      child: GestureDetector(
                        onTap: _pickPhoto,
                        child: Stack(
                          alignment: Alignment.bottomRight,
                          children: [
                            CircleAvatar(
                              radius: 40,
                              backgroundColor: scheme.primaryContainer,
                              backgroundImage: _photoBytes != null
                                  ? MemoryImage(_photoBytes!)
                                  : null,
                              child: _photoBytes != null
                                  ? null
                                  : name.isEmpty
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
                            Container(
                              padding: const EdgeInsets.all(6),
                              decoration: BoxDecoration(
                                color: scheme.primary,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: scheme.surface,
                                  width: 2,
                                ),
                              ),
                              child: Icon(
                                Icons.camera_alt_rounded,
                                size: 16,
                                color: scheme.onPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Center(
                    child: Text(
                      'Tap the photo to change it',
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        fontSize: 12,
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
                    delay: const Duration(milliseconds: 160),
                    child: Text(
                      '${_members.length} member${_members.length == 1 ? '' : 's'} — '
                      '0 is fine, the group is just you.',
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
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
                                deleteIcon: const Icon(
                                  Icons.close_rounded,
                                  size: 18,
                                ),
                                onDeleted: () =>
                                    setState(() => _members.remove(m)),
                              ),
                            ),
                          )
                          .toList(),
                    ),
                  SizedBox(height: Responsive.hPct(context, 0.02)),
                  // Buddy list (v1.4.12, only way to add members
                  // since v1.4.16): real buddies with search +
                  // multi-select checkboxes — no username typing
                  // anywhere on this page.
                  Text(
                    'Buddies',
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
                      labelText: 'Search buddies',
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
                      child: Text('No buddies yet.'),
                    )
                  else if (shownFriends.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text('No buddies match.'),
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
                ],
              ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  pad,
                  8,
                  pad,
                  Responsive.hPct(context, 0.015),
                ),
                child: BuraqPillButton(
                  label: 'Create group',
                  onPressed: _creating ? null : _create,
                  variant: BuraqPillVariant.primary,
                  fullWidth: true,
                  large: true,
                  busy: _creating,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
