// Location: lib/screens/qr_scan_screen.dart
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../models/models.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../widgets/common.dart';
import 'black_hole_screen.dart';
import 'chat_screen.dart';
import 'profile_screen.dart';
import 'qr_view_screen.dart';

/// Scan a Buraq QR code to find someone (v1.4.12): opens the in-app
/// camera, reads the code, and opens that person's profile (the
/// normal friend-request flow from there).
///
/// Accepted codes:
/// * `buraq://user/<username>` — what Buraq QR codes encode now
///   (see [parseBuraqUserLink]).
/// * A bare username (typed or from another code).
/// * An old `https://…/invite/<username>` link — the username is
///   taken from the last path segment.
/// * A group invite (v1.8.9): `buraq://group-invite/<code>` or
///   `https://…/invite-group/<code>` — joins the group and opens
///   its chat (see [parseGroupInviteLink]).
///
/// Invalid codes, my own code, and unknown usernames show a plain
/// message instead of crashing or opening a dead chat.
class QrScanScreen extends StatefulWidget {
  const QrScanScreen({super.key});

  @override
  State<QrScanScreen> createState() => _QrScanScreenState();
}

class _QrScanScreenState extends State<QrScanScreen> {
  bool _handled = false;
  bool _checking = false;

  String? _usernameFromScan(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    final fromLink = parseBuraqUserLink(text);
    if (fromLink != null) return fromLink;
    // Old https invite link: take the last path segment.
    final invite = RegExp(r'/invite/([A-Za-z0-9._-]+)').firstMatch(text);
    if (invite != null) return invite.group(1);
    // Bare username.
    if (RegExp(r'^[A-Za-z0-9._-]{4,32}$').hasMatch(text)) return text;
    return null;
  }

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_handled || _checking) return;
    final raw = capture.barcodes.firstOrNull?.rawValue;
    if (raw == null || raw.isEmpty) return;
    // Group invite first (v1.8.9): a group QR / link joins the
    // group and opens its chat.
    final groupCode = parseGroupInviteLink(raw);
    if (groupCode != null) {
      _handled = true;
      setState(() => _checking = true);
      final token = AuthService.instance.token;
      if (token == null) {
        if (!mounted) return;
        setState(() => _checking = false);
        showInfoSnack(context, 'Log in first, then scan the code again.');
        setState(() => _handled = false);
        return;
      }
      try {
        final group = await ApiClient().joinGroupViaInvite(token, groupCode);
        if (!mounted) return;
        setState(() => _checking = false);
        final groupId = group['group_id'] as String? ?? '';
        if (groupId.isEmpty) {
          showInfoSnack(context, 'Could not join that group.');
          setState(() => _handled = false);
          return;
        }
        final members = (group['members'] as List? ?? [])
            .map((e) => e.toString())
            .toList();
        final hasPhoto = group['has_photo'] as bool? ?? false;
        final photoVersion = (group['photo_version'] as num?)?.toInt() ?? 0;
        final chat = ChatItem(
          id: 'group-$groupId',
          name: group['name'] as String? ?? 'Group',
          username: '',
          lastMessage: '',
          time: DateTime.now(),
          avatarColor: Colors.teal,
          isGroup: true,
          groupId: groupId,
          members: members,
          avatarUrl: hasPhoto
              ? ApiClient().groupPhotoUrl(groupId, photoVersion)
              : null,
        );
        // Black Hole (v2.7.2): joining a group by QR is a route
        // into that group chat — a hidden group goes through the
        // PIN gate instead of opening straight in.
        await openChatWithHiddenGate(
          context,
          chat,
          open: (c) async {
            await Navigator.pushReplacement(
              context,
              MaterialPageRoute(builder: (_) => ChatScreen(chat: c)),
            );
          },
        );
        if (mounted) setState(() => _handled = false);
      } on ApiException catch (e) {
        if (!mounted) return;
        setState(() => _checking = false);
        showInfoSnack(context, e.message);
        setState(() => _handled = false);
      } catch (_) {
        if (!mounted) return;
        setState(() => _checking = false);
        showInfoSnack(context, 'Could not join that group. Try again.');
        setState(() => _handled = false);
      }
      return;
    }
    final username = _usernameFromScan(raw);
    if (username == null) {
      if (!mounted) return;
      showInfoSnack(context, 'That is not a Tabut code. Try again.');
      return;
    }
    if (username.toLowerCase() ==
        (AuthService.instance.username ?? '').toLowerCase()) {
      if (!mounted) return;
      showInfoSnack(context, 'That is your own code.');
      return;
    }
    _handled = true;
    setState(() => _checking = true);
    bool exists = false;
    try {
      exists = await ApiClient().userExists(username);
    } catch (_) {
      exists = false;
    }
    if (!mounted) return;
    setState(() => _checking = false);
    if (!exists) {
      showInfoSnack(context, 'No user named @$username.');
      setState(() => _handled = false);
      return;
    }
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (_) => ProfileScreen(username: username)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Scan QR code')),
      body: Stack(
        children: [
          MobileScanner(onDetect: _onDetect),
          Align(
            alignment: Alignment.center,
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white, width: 2),
                borderRadius: BorderRadius.circular(16),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 32,
            child: Center(
              child: Text(
                _checking ? 'Checking…' : 'Point the camera at a Tabut QR code',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  shadows: [Shadow(blurRadius: 6, color: Colors.black)],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
