// Location: lib/services/deep_link_service.dart
import 'package:flutter/services.dart';

/// Deep links into Tabut (v1.8.9): the browser group-invite page's
/// "Open in Tabut" button (tabut://group-invite/<code>) and any
/// tabut:// / buraq:// group-invite link. Android delivers the URI
/// to MainActivity, which holds it until Dart reads it — see the
/// "burak/deeplink" channel there.
///
/// The link is PEEKED, not consumed, on read: a link that arrives
/// while the app is locked or logged out stays pending until the
/// app is unlocked / logged in, so it is never lost. The caller
/// clears it once the link has been handled (or is not a group
/// invite at all).
class DeepLinkService {
  static const _channel = MethodChannel('burak/deeplink');

  /// The pending link, or null when none arrived. Does not clear it.
  static Future<String?> pendingLink() async {
    try {
      return await _channel.invokeMethod<String>('getPendingLink');
    } catch (_) {
      return null;
    }
  }

  /// Drop the pending link (handled, or not a link we understand).
  static Future<void> clearPendingLink() async {
    try {
      await _channel.invokeMethod<void>('clearPendingLink');
    } catch (_) {}
  }

  /// The username in a user deep link, or null. Accepted:
  /// `tabut://user/<username>` (invite page "Open in Tabut"),
  /// `buraq://user/<username>` (old QR), and the https invite
  /// link `https://<host>/invite/<username>`.
  static String? userLinkUsername(String link) {
    final text = link.trim();
    for (final scheme in ['tabut://user/', 'buraq://user/']) {
      if (text.startsWith(scheme)) {
        final name = text.substring(scheme.length).trim().toLowerCase();
        if (name.isNotEmpty) return name;
        return null;
      }
    }
    final invite = RegExp(r'/invite/([A-Za-z0-9._-]+)/?$').firstMatch(text);
    if (invite != null) return invite.group(1)!.toLowerCase();
    return null;
  }

  /// The invite code in a group-invite deep link, or null.
  static String? groupInviteCode(String link) {
    final text = link.trim();
    for (final scheme in ['tabut://group-invite/', 'buraq://group-invite/']) {
      if (text.startsWith(scheme)) {
        final code = text.substring(scheme.length).trim();
        if (code.isNotEmpty) return code;
      }
    }
    return null;
  }
}
