import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The app's OWN lock — a custom password set inside the app.
///
/// NEVER the phone's screen lock, NEVER device lock, NEVER
/// biometrics, NO fingerprint option at all. Only this password
/// opens the app; the login password does not, the phone lock
/// does not.
///
/// Storage: ONLY a salted SHA-256 hash + salt, in SharedPreferences.
/// The password itself is NEVER stored, never in plaintext, never
/// logged. Verify = hash(salt + entered) == stored hash.
///
/// Lockout: 5 wrong tries in a row locks the screen for 30 seconds.
class AppLockService {
  AppLockService._();
  static final AppLockService instance = AppLockService._();

  static const _enabledKey = 'app_lock_enabled';
  static const _hashKey = 'app_lock_hash';
  static const _saltKey = 'app_lock_salt';
  static const _failsKey = 'app_lock_fails';
  static const _lockedUntilKey = 'app_lock_until_ms';
  static const _delayKey = 'app_lock_delay_secs';

  /// Length of the PIN, ONLY the length — never the PIN itself.
  /// Lets the lock screen auto-verify the instant the last digit is
  /// typed, instead of guessing "complete" from a typing pause.
  /// 0 = unknown (PIN set before this version stored a length).
  static const _pinLenKey = 'app_lock_pin_len';

  /// Lock delay after leaving the app, in seconds. 0 = lock at once.
  /// Options: 0 (Immediately), 30, 60, 300 (5 minutes).
  static const List<int> delayOptions = [0, 30, 60, 300];

  static String delayLabel(int seconds) {
    if (seconds <= 0) return 'Immediately';
    if (seconds < 60) return '$seconds seconds';
    if (seconds == 60) return '1 minute';
    return '${seconds ~/ 60} minutes';
  }

  static const int maxFails = 5;
  static const Duration lockoutDuration = Duration(seconds: 30);

  bool enabled = false;
  int lockDelaySeconds = 0;
  String? _hash;
  String? _salt;
  int _fails = 0;
  DateTime? _lockedUntil;

  /// Stored PIN length (0 = unknown). The lock screen submits the
  /// moment the typed length equals this — no pause, no Done press.
  int _pinLength = 0;
  int get pinLength => _pinLength;

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    enabled = prefs.getBool(_enabledKey) ?? false;
    lockDelaySeconds = prefs.getInt(_delayKey) ?? 0;
    if (!delayOptions.contains(lockDelaySeconds)) lockDelaySeconds = 0;
    _hash = prefs.getString(_hashKey);
    _salt = prefs.getString(_saltKey);
    _pinLength = prefs.getInt(_pinLenKey) ?? 0;
    _fails = prefs.getInt(_failsKey) ?? 0;
    final untilMs = prefs.getInt(_lockedUntilKey);
    _lockedUntil = untilMs == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(untilMs);
    // A hash without the flag (or vice versa) is corrupt — treat as off.
    if (enabled && (_hash == null || _salt == null)) enabled = false;
  }

  bool get isLockedOut =>
      _lockedUntil != null && DateTime.now().isBefore(_lockedUntil!);

  int get lockoutSecondsLeft {
    if (!isLockedOut) return 0;
    return _lockedUntil!.difference(DateTime.now()).inSeconds + 1;
  }

  int get failsLeft => maxFails - _fails;

  String _hashPassword(String salt, String password) =>
      sha256.convert(utf8.encode('$salt:$password')).toString();

  String _newSalt() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return base64Encode(bytes);
  }

  Future<void> setLockDelay(int seconds) async {
    lockDelaySeconds = delayOptions.contains(seconds) ? seconds : 0;
    await _save();
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
    await prefs.setInt(_delayKey, lockDelaySeconds);
    if (_hash != null) {
      await prefs.setString(_hashKey, _hash!);
    } else {
      await prefs.remove(_hashKey);
    }
    if (_salt != null) {
      await prefs.setString(_saltKey, _salt!);
    } else {
      await prefs.remove(_saltKey);
    }
    if (_pinLength > 0) {
      await prefs.setInt(_pinLenKey, _pinLength);
    } else {
      await prefs.remove(_pinLenKey);
    }
    await prefs.setInt(_failsKey, _fails);
    if (_lockedUntil != null) {
      await prefs.setInt(_lockedUntilKey, _lockedUntil!.millisecondsSinceEpoch);
    } else {
      await prefs.remove(_lockedUntilKey);
    }
  }

  /// Set (or change) the app-lock password. NUMBERS ONLY, EXACTLY 4
  /// digits (v1.1.18 — was min 4, no max), enforced here as well as
  /// in the UI — any non-digit is rejected, so an old letter
  /// password can never be set.
  static final _digitsOnly = RegExp(r'^[0-9]+$');

  Future<bool> setPassword(String password) async {
    if (password.length != 4 || !_digitsOnly.hasMatch(password)) {
      return false;
    }
    _salt = _newSalt();
    _hash = _hashPassword(_salt!, password);
    _pinLength = password.length;
    enabled = true;
    _fails = 0;
    _lockedUntil = null;
    await _save();
    return true;
  }

  /// Check an entered password. True opens the app. False stays
  /// locked; after 5 wrong tries the screen locks for 30 seconds.
  Future<bool> verify(String password) async {
    if (!enabled || _hash == null || _salt == null) return false;
    if (isLockedOut) return false;
    if (_hashPassword(_salt!, password) == _hash) {
      _fails = 0;
      _lockedUntil = null;
      await _save();
      return true;
    }
    _fails += 1;
    if (_fails >= maxFails) {
      _lockedUntil = DateTime.now().add(lockoutDuration);
      _fails = 0;
    }
    await _save();
    return false;
  }

  /// Turn the lock off entirely (caller must verify first).
  Future<void> disable() async {
    enabled = false;
    _hash = null;
    _salt = null;
    _pinLength = 0;
    _fails = 0;
    _lockedUntil = null;
    await _save();
  }
}
