// Location: lib/services/screen_wake_service.dart
import 'dart:async';

import 'package:wakelock_plus/wakelock_plus.dart';

import 'call_service.dart';

/// App-wide keep-screen-on (v1.9.5): while Tabut is in the
/// foreground the screen must NEVER time out — voice recording,
/// messaging, or just using the app — so a 10 s / 30 s phone
/// timeout cannot turn the screen off mid voice-recording and
/// cancel it. When the app goes to the background the normal
/// timeout returns, so the battery is not drained.
///
/// HOW IT WORKS: wakelock_plus is ONE shared on/off switch (no
/// refcounting — the plugin just remembers a bool and sets
/// FLAG_KEEP_SCREEN_ON on the activity window). CallService
/// already owns that switch for live calls (enabled on every
/// call entry, disabled in _cleanup/_resetState on every end
/// path), so this service NEVER keeps its own flag — it reads
/// the shared truth ([WakelockPlus.enabled]) and only toggles
/// when the desired state differs. Desired state:
///   foreground OR live call  =>  on
///   background AND no call   =>  off
/// The call side of the rule is what keeps a live call's screen
/// on when the app is backgrounded (exactly as before — the
/// call owns the wakelock then), and it is also why [refresh]
/// exists: a call ending switches the wakelock OFF, so the
/// foreground rule must be re-asserted on every call-status
/// change, or the screen could time out mid-chat right after a
/// hangup.
///
/// ORDERING (the race that makes the delayed re-assert
/// necessary): CallService._cleanup/_resetState fire
/// `unawaited(_disableWakelock())` and only THEN set status to
/// ended/idle, so a status listener can read the old `enabled`
/// value before the disable lands. [refresh] therefore applies
/// at once AND again 300 ms later — by then the disable has
/// completed, and the re-read sees the true state. The gap is
/// far below any screen timeout, so the screen can never
/// actually turn off in between. Every call is best-effort: a
/// missing platform channel must never break the app.
class ScreenWakeService {
  ScreenWakeService._();

  static final ScreenWakeService instance = ScreenWakeService._();

  /// True while the app is in the foreground (resumed).
  /// Set by the app-level lifecycle observer in main.dart.
  bool _foreground = false;

  /// True while a call is live (calling / connected / incoming)
  /// — same definition main.dart uses for its lock/call guards.
  bool get _callLive {
    final status = CallService.instance.status.value;
    return status == CallStatus.calling ||
        status == CallStatus.connected ||
        status == CallStatus.incoming;
  }

  /// The wakelock SHOULD be on while the app is in the
  /// foreground or a call is live.
  bool get _wantOn => _foreground || _callLive;

  /// Called by the app lifecycle observer in main.dart:
  /// resumed => true; paused / hidden / detached => false.
  /// 'inactive' is deliberately not passed here — like the
  /// existing observer code, it also fires for in-app dialogs,
  /// the image picker and permission sheets, which are not
  /// "leaving the app".
  Future<void> setForeground(bool foreground) async {
    _foreground = foreground;
    await _apply();
  }

  /// Re-assert the desired state. Called on every call-status
  /// change (main.dart listens to CallService.status): a call
  /// ending switches the shared wakelock off, and a call
  /// starting while backgrounded must leave it on. Applies at
  /// once, then once more after 300 ms — see the ordering note
  /// above; both applies are idempotent no-ops when the state
  /// already matches.
  Future<void> refresh() async {
    await _apply();
    unawaited(Future.delayed(const Duration(milliseconds: 300), _apply));
  }

  Future<void> _apply() async {
    try {
      final want = _wantOn;
      final enabled = await WakelockPlus.enabled;
      if (enabled == want) return;
      if (want) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (_) {
      // Best-effort only — never break the app over the screen.
    }
  }
}
