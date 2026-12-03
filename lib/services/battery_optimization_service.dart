// Location: lib/services/battery_optimization_service.dart
import 'package:flutter/services.dart';

/// Battery-optimisation exemption (v1.6.0, item 10).
///
/// WHY THIS EXISTS: a live call's foreground service
/// (phoneCall|camera|microphone, START_STICKY) survives a Recents
/// swipe on stock Android — but on realme/ColorOS and other
/// aggressive OEMs, Doze + app-standby + the OEM task killer stop
/// the process and its service anyway once the app is backgrounded,
/// exemption or not is the difference between "the call keeps
/// going" and "the call dies in my pocket". The user explicitly
/// allowed asking for this exemption. It is requested once, when
/// the first call connects (main.dart), never on every launch.
///
/// The native side is MainActivity's "burak/battery" channel:
/// `isIgnoringBatteryOptimizations` reads
/// PowerManager.isIgnoringBatteryOptimizations, and
/// `requestIgnoreBatteryOptimizations` fires
/// Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS for this
/// package (needs REQUEST_IGNORE_BATTERY_OPTIMIZATIONS in the
/// manifest). The app is sideloaded, not on Play, so Play's
/// restricted-permission policy for that permission does not
/// apply here.
///
/// FAIL-OPEN: when the channel is missing (an old build) or the
/// check errors, [isExempt] returns true so no prompt is ever
/// shown for an exemption the build cannot request — a dead-end
/// dialog is worse than no dialog.
class BatteryOptimizationService {
  BatteryOptimizationService._();
  static final BatteryOptimizationService instance =
      BatteryOptimizationService._();

  static const _channel = MethodChannel('burak/battery');

  /// True when Android already lets Buraq run unrestricted in the
  /// background (user granted the exemption, or the check could
  /// not run and there is nothing useful to ask for).
  Future<bool> isExempt() async {
    try {
      final exempt = await _channel.invokeMethod<bool>(
        'isIgnoringBatteryOptimizations',
      );
      return exempt ?? false;
    } catch (_) {
      return true;
    }
  }

  /// Open the system exemption page for Buraq (Android's own
  /// "Don't optimise" prompt). Best-effort: never throws.
  Future<void> requestExemption() async {
    try {
      await _channel.invokeMethod<bool>(
        'requestIgnoreBatteryOptimizations',
      );
    } catch (_) {}
  }
}
