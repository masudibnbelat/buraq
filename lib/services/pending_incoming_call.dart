// Location: lib/services/pending_incoming_call.dart
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// A pending incoming call that arrived while the app was closed
/// (v1.6.0, items 9 + 10).
///
/// WHY THIS EXISTS: the server stores the pending call and wakes a
/// killed app with an FCM `call` push (server 0.6.0 push-to-ring),
/// but the app itself kept NOTHING — the offer SDP only exists in
/// memory once the socket forwards it. A tap on the notification
/// therefore landed on Home with no call to join, and the green
/// Receive button on CallScreen had no offer to answer. This store
/// is the bridge: the FCM background handler (main.dart), the
/// foreground FCM path (FcmService) and the cold-start tap drain
/// (main.dart `_drainInitialMessage`) all save the same record —
/// caller, call id, video or voice, when the push arrived — and
/// [CallService.adoptPendingIncomingCall] turns it into a ringing
/// incoming call that the forwarded offer then completes. The
/// record is single-slot: the server holds at most one pending
/// call per callee, so one record is enough.
///
/// LIFETIME: the server's pending call lives 30 s from the offer.
/// The record expires 30 s after the push arrived, so an adopted
/// call can never outlive the server-side offer it is waiting for.
/// A stale record is treated as absent everywhere.
class PendingIncomingCall {
  PendingIncomingCall({
    required this.callerUsername,
    required this.callerName,
    required this.isVideo,
    required this.callId,
    required this.receivedAt,
  });

  static const _key = 'pending_incoming_call_v1';

  /// The server's 30 s pending-call lifetime (ws.rs), measured
  /// from when the push arrived here (the push is sent at once
  /// when the offer is stored, so receipt ≈ store time).
  static const pendingLifetime = Duration(seconds: 30);

  final String callerUsername;
  final String callerName;
  final bool isVideo;

  /// The server's call id from the FCM `call_id` field (ws.rs).
  /// The forwarded offer itself carries no call id, so this is
  /// only used to tell one push apart from another in logs — the
  /// offer is matched by caller + freshness, never by this id.
  final String callId;
  final DateTime receivedAt;

  bool get isExpired =>
      DateTime.now().difference(receivedAt) > pendingLifetime;

  /// Time left in the server's 30 s window, or zero when expired.
  Duration get remaining {
    final left = pendingLifetime - DateTime.now().difference(receivedAt);
    return left.isNegative ? Duration.zero : left;
  }

  Map<String, dynamic> _toJson() => {
    'callerUsername': callerUsername,
    'callerName': callerName,
    'isVideo': isVideo,
    'callId': callId,
    'receivedAtMs': receivedAt.millisecondsSinceEpoch,
  };

  static PendingIncomingCall? _fromJson(Map<String, dynamic> json) {
    final caller = json['callerUsername'] as String? ?? '';
    if (caller.isEmpty) return null;
    return PendingIncomingCall(
      callerUsername: caller,
      callerName: json['callerName'] as String? ?? caller,
      isVideo: json['isVideo'] as bool? ?? true,
      callId: json['callId'] as String? ?? '',
      receivedAt: DateTime.fromMillisecondsSinceEpoch(
        (json['receivedAtMs'] as num?)?.toInt() ?? 0,
      ),
    );
  }

  static Future<void> save({
    required String callerUsername,
    required String callerName,
    required bool isVideo,
    required String callId,
    DateTime? receivedAt,
  }) async {
    if (callerUsername.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final record = PendingIncomingCall(
        callerUsername: callerUsername,
        callerName: callerName.isEmpty ? callerUsername : callerName,
        isVideo: isVideo,
        callId: callId,
        receivedAt: receivedAt ?? DateTime.now(),
      );
      await prefs.setString(_key, jsonEncode(record._toJson()));
    } catch (_) {}
  }

  /// The fresh stored record, or null when there is none / it
  /// expired (an expired record is cleared so it can never be
  /// adopted later by mistake).
  static Future<PendingIncomingCall?> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null) return null;
      final record =
          _fromJson(jsonDecode(raw) as Map<String, dynamic>);
      if (record == null || record.isExpired) {
        await prefs.remove(_key);
        return null;
      }
      return record;
    } catch (_) {
      return null;
    }
  }

  /// Load the fresh record for [callerUsername] and delete it, or
  /// null when there is none / it expired / it is for someone
  /// else. The consume step: once the record is adopted (or the
  /// tap is handled another way) it must not be adopted again on
  /// the next launch.
  static Future<PendingIncomingCall?> consumeFor(String callerUsername) async {
    final record = await load();
    if (record == null || record.callerUsername != callerUsername) {
      return null;
    }
    await clear();
    return record;
  }

  static Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key);
    } catch (_) {}
  }

  /// Clear the stored record, but only when it is for [username].
  /// The live offer handler calls this when the real offer
  /// arrives: the store has served its purpose and a later launch
  /// must not re-adopt a call that already rang.
  static Future<void> clearIfCaller(String username) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null) return;
      final record =
          _fromJson(jsonDecode(raw) as Map<String, dynamic>);
      if (record != null && record.callerUsername == username) {
        await prefs.remove(_key);
      }
    } catch (_) {}
  }

  // -- queued decline (notification Decline action, v1.6.0) --------

  static const _declineKey = 'queued_call_decline_v1';

  /// A Decline tapped on the notification before the offer ever
  /// arrived (or before the socket was up to send it): the caller
  /// must still hear "declined", not ring for 30 s. The offer
  /// handler checks this when the forwarded offer lands and
  /// declines it there instead of ringing.
  ///
  /// [rowWritten] is true when the decline already wrote the
  /// callee-side missed-call row (declineIncoming does that): the
  /// offer path must then NOT write a second row for the same
  /// call. False when the decline was tapped with no live call
  /// state (app woken only by the action): the offer path writes
  /// the row, because nobody else will.
  static Future<void> saveQueuedDecline({
    required String callerUsername,
    required String callId,
    required bool rowWritten,
  }) async {
    if (callerUsername.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _declineKey,
        jsonEncode({
          'callerUsername': callerUsername,
          'callId': callId,
          'rowWritten': rowWritten,
          'savedAtMs': DateTime.now().millisecondsSinceEpoch,
        }),
      );
    } catch (_) {}
  }

  /// The fresh queued decline for [callerUsername], or null. A
  /// decline older than the 30 s pending-call window can never
  /// meet its offer (the server already expired it), so it is
  /// dropped — otherwise a redial from the same caller a minute
  /// later would be wrongly declined.
  static Future<QueuedDecline?> loadQueuedDeclineFor(
    String callerUsername,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_declineKey);
      if (raw == null) return null;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      if ((map['callerUsername'] as String? ?? '') != callerUsername) {
        return null;
      }
      final savedAt = DateTime.fromMillisecondsSinceEpoch(
        (map['savedAtMs'] as num?)?.toInt() ?? 0,
      );
      if (DateTime.now().difference(savedAt) > pendingLifetime) {
        await prefs.remove(_declineKey);
        return null;
      }
      return QueuedDecline(
        callerUsername: callerUsername,
        callId: map['callId'] as String? ?? '',
        rowWritten: map['rowWritten'] as bool? ?? false,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> clearQueuedDecline() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_declineKey);
    } catch (_) {}
  }
}

/// A queued notification-decline (see [PendingIncomingCall]).
class QueuedDecline {
  QueuedDecline({
    required this.callerUsername,
    required this.callId,
    required this.rowWritten,
  });

  final String callerUsername;
  final String callId;
  final bool rowWritten;
}
