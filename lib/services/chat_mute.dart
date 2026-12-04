// Location: lib/services/chat_mute.dart
import 'package:shared_preferences/shared_preferences.dart';

/// Per-1-1-chat mute (v1.9.3) — the 1-1 twin of GroupMeta.muted:
/// a LOCAL per-chat setting, SharedPreferences-backed, keyed by
/// username. Home gates notifications on it exactly like the
/// group mute; nothing is sent to the server, and muting one
/// chat never affects any other.
class ChatMute {
  static String _key(String username) => 'chat_muted_v1_$username';

  static Future<bool> isMuted(String username) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_key(username)) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setMuted(String username, bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_key(username), value);
    } catch (_) {}
  }
}
