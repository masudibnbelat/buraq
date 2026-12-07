// Location: lib/services/black_hole_service.dart
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Black Hole PIN (v1.7.10) — the lock for the hidden-chats vault.
///
/// COMPLETELY separate from the app lock: its own PIN, its own
/// salted hash, its own keys, its own lockout. The app-lock
/// password never opens Black Hole, and the Black Hole PIN never
/// opens the app lock. There is NO recovery: a forgotten PIN can
/// only be cleared by clearing the app's data (which also wipes
/// the local chats — the vault is local-only, like everything
/// else in this app).
///
/// PIN rules (same shape as the app lock, different store):
/// exactly 4 digits, numbers only. 5 wrong tries in a row lock
/// entry for 30 seconds — a 4-digit PIN with unlimited free
/// tries would fall to guessing, and the vault holds the chats
/// the user most wants hidden.
class BlackHoleService {
  BlackHoleService._();
  static final BlackHoleService instance = BlackHoleService._();

  static const _hashKey = 'black_hole_pin_hash_v1';
  static const _saltKey = 'black_hole_pin_salt_v1';
  static const _failsKey = 'black_hole_pin_fails_v1';
  static const _lockedUntilKey = 'black_hole_pin_locked_until_v1';

  static const maxFails = 5;
  static const lockoutDuration = Duration(seconds: 30);

  static final _digitsOnly = RegExp(r'^[0-9]+$');

  String? _hash;
  String? _salt;
  int _fails = 0;
  DateTime? _lockedUntil;
  bool _loaded = false;

  /// True once a PIN has been set (first double-tap on the eye
  /// opens setup instead of the vault).
  bool get isPinSet => _hash != null && _salt != null;

  /// The lock screen reads these through [PinLockBackend]
  /// (v1.8.1): the Black Hole PIN is always exactly 4 digits.
  int get pinLength => 4;

  /// Wrong tries left before the 30-second lockout.
  int get failsLeft => maxFails - _fails;

  bool get isLockedOut =>
      _lockedUntil != null && DateTime.now().isBefore(_lockedUntil!);

  /// Seconds left on the lockout (0 when not locked out).
  int get lockoutLeftSeconds {
    if (!isLockedOut) return 0;
    return _lockedUntil!.difference(DateTime.now()).inSeconds + 1;
  }

  /// Load the stored hash/salt once (the screen calls this so it
  /// can read [isPinSet] without awaiting a verify first).
  Future<void> ensureLoaded() async => _ensureLoaded();

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    final prefs = await SharedPreferences.getInstance();
    _hash = prefs.getString(_hashKey);
    _salt = prefs.getString(_saltKey);
    _fails = prefs.getInt(_failsKey) ?? 0;
    final lockedMs = prefs.getInt(_lockedUntilKey);
    _lockedUntil = lockedMs == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(lockedMs);
    _loaded = true;
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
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
    await prefs.setInt(_failsKey, _fails);
    if (_lockedUntil != null) {
      await prefs.setInt(_lockedUntilKey, _lockedUntil!.millisecondsSinceEpoch);
    } else {
      await prefs.remove(_lockedUntilKey);
    }
  }

  String _hashPin(String salt, String pin) =>
      sha256.convert(utf8.encode('$salt:$pin')).toString();

  String _newSalt() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return base64Encode(bytes);
  }

  /// First-time setup (and the only way a PIN comes into being).
  /// Returns false when the PIN is not exactly 4 digits.
  Future<bool> setPin(String pin) async {
    await _ensureLoaded();
    if (pin.length != 4 || !_digitsOnly.hasMatch(pin)) return false;
    _salt = _newSalt();
    _hash = _hashPin(_salt!, pin);
    _fails = 0;
    _lockedUntil = null;
    await _save();
    return true;
  }

  /// Check an entered PIN. True opens the vault. False stays
  /// shut; after [maxFails] wrong tries entry locks for
  /// [lockoutDuration].
  Future<bool> verify(String pin) async {
    await _ensureLoaded();
    if (!isPinSet || isLockedOut) return false;
    if (_hashPin(_salt!, pin) == _hash) {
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

  /// Change the PIN from inside the vault (caller verifies the
  /// current PIN first). Returns false when the old PIN is wrong
  /// or the new PIN is not exactly 4 digits.
  Future<bool> changePin(String oldPin, String newPin) async {
    await _ensureLoaded();
    if (!isPinSet || isLockedOut) return false;
    if (_hashPin(_salt!, oldPin) != _hash) return false;
    if (newPin.length != 4 || !_digitsOnly.hasMatch(newPin)) return false;
    _salt = _newSalt();
    _hash = _hashPin(_salt!, newPin);
    _fails = 0;
    _lockedUntil = null;
    await _save();
    return true;
  }

  /// Wipe the vault state (account deletion only): PIN hash/salt,
  /// fail count and lockout go, in memory and in prefs — the
  /// vault never opens again for this (deleted) account.
  Future<void> clear() async {
    await _ensureLoaded();
    _hash = null;
    _salt = null;
    _fails = 0;
    _lockedUntil = null;
    await _save();
  }

  /// The hidden-chat list (v2.7.2) — the same `hidden_chats_v1`
  /// set Home already keeps: chat ids (`live-<username>` for
  /// 1-1, `group-<id>` for groups). The PIN service owns the
  /// lookups so every screen asks the same question the same
  /// way, instead of each re-reading the prefs key.
  static const hiddenChatsKey = 'hidden_chats_v1';

  static Future<Set<String>> loadHiddenChatIds() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(hiddenChatsKey) ?? const <String>[])
        .toSet();
  }

  static Future<bool> isChatHidden(String chatId) async =>
      (await loadHiddenChatIds()).contains(chatId);

  static bool isUsernameHidden(Set<String> hiddenIds, String username) =>
      hiddenIds.contains('live-$username');
}
