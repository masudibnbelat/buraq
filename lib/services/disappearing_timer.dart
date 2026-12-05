// Location: lib/services/disappearing_timer.dart
import 'package:flutter/foundation.dart';

/// Auto-delete (disappearing message) timer per chat, shared live
/// between the screens that show it (v2.0.6).
///
/// The timer value itself lives in SharedPreferences under
/// `chat_disappearing_secs_<chatId>` (chat_screen writes it, the
/// profile page changes it, the peer's change arrives over the
/// socket). That alone left the Home chat list blind: it never
/// re-read the prefs, so a tag on the Home row would go stale.
/// This notifier is the live copy — chat_screen seeds it when a
/// chat opens and updates it whenever the value changes (locally
/// or from the peer), and Home rebuilds its rows from it, so the
/// small tag on a Home row updates in real time without a reload.
class DisappearingTimers {
  DisappearingTimers._();

  static final ValueNotifier<Map<String, int>> notifier =
      ValueNotifier<Map<String, int>>({});

  static int get(String chatId) => notifier.value[chatId] ?? 0;

  static void set(String chatId, int seconds) {
    if (chatId.isEmpty) return;
    final current = Map<String, int>.of(notifier.value);
    if (seconds <= 0) {
      if (!current.containsKey(chatId)) return;
      current.remove(chatId);
    } else {
      if (current[chatId] == seconds) return;
      current[chatId] = seconds;
    }
    notifier.value = current;
  }

  static void seed(Map<String, int> all) {
    notifier.value = Map<String, int>.of(all);
  }
}
