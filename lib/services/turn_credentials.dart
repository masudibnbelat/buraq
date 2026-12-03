import 'dart:convert';

import 'package:crypto/crypto.dart';

/// ICE servers shared by 1-1 calls, group calls and screen share.
///
/// WHY THIS EXISTS (v1.4.39): video AND audio calls rang fine but
/// stuck on "Connecting…" after accept and then failed — local
/// camera worked, the remote stream never arrived. Signalling was
/// fine (offer/answer/ICE all relay); the failure was ICE pairing:
/// on mobile data / carrier NAT there is no direct candidate pair,
/// so the call lives or dies by the TURN relay. The old list used
/// only the static `openrelayproject` / `openrelayproject`
/// credentials on openrelay.metered.ca — Metered's own docs no
/// longer list those credentials at all (the Open Relay page now
/// requires a free signup + API key for the REST path). The
/// no-signup path Metered still documents is STATIC AUTH on
/// `staticauth.openrelay.metered.ca` with the shared secret
/// `openrelayprojectsecret` (the same scheme Nextcloud Talk and
/// Matrix use): the client computes a time-limited username +
/// credential itself, so no account or API key is needed.
///
/// Static-auth credential (coturn `auth-secret` scheme):
///   username   = expiry unix timestamp (seconds, now + 24 h)
///   credential = base64(HMAC-SHA1(secret, username))
/// v1.6.7: the no-signup TURNs above NEVER allocate a relay — proven
/// by Trickle ICE tests on the user's phone on both mobile data and
/// Wi-Fi (only host + srflx candidates, no relay, Chrome error 701).
/// The PRIMARY relay is now the user's own Metered account TURN
/// (free TURN TRIAL GLOBAL 500MB/mo, no card). Its credential is
/// baked into this file: DO NOT publish this file / this project to
/// a public repo — anyone with the credential can burn the account's
/// 500MB monthly quota. The no-signup entries stay below as
/// fallbacks only.
class TurnCredentials {
  static const _staticAuthHost = 'staticauth.openrelay.metered.ca';
  static const _staticAuthSecret = 'openrelayprojectsecret';

  // v1.6.7 — user's own Metered account TURN (primary).
  static const _meteredUsername = '453755685b2f035dad2875af';
  static const _meteredCredential = 'XVv2n5fSV34HRjBN';

  /// Builds the full ICE server list. Called fresh at every call /
  /// share setup so the static-auth credential is never stale
  /// (24 h TTL, generated at setup time).
  static List<Map<String, dynamic>> iceServers() {
    final expiry =
        (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 24 * 60 * 60;
    final username = expiry.toString();
    final credential = base64Encode(
      Hmac(
        sha1,
        utf8.encode(_staticAuthSecret),
      ).convert(utf8.encode(username)).bytes,
    );
    Map<String, dynamic> turn(String urls) => {
          'urls': urls,
          'username': username,
          'credential': credential,
        };
    Map<String, dynamic> freeTurn(String urls) => {
          'urls': urls,
          'username': 'free',
          'credential': 'free',
        };
    Map<String, dynamic> meteredTurn(String urls) => {
          'urls': urls,
          'username': _meteredUsername,
          'credential': _meteredCredential,
        };
    Map<String, dynamic> legacyTurn(String urls) => {
          'urls': urls,
          'username': 'openrelayproject',
          'credential': 'openrelayproject',
        };
    return <Map<String, dynamic>>[
      // v1.6.7 PRIMARY — user's own Metered account TURN. Verified
      // 2026-12-03 by Trickle ICE on the user's phone (Wi-Fi):
      // two relay candidates on turns:global.relay.metered.ca:443
      // in 0.358s. Metered STUN first, then the four TURN entries
      // in the order Metered lists them.
      {'urls': 'stun:stun.relay.metered.ca:80'},
      meteredTurn('turn:global.relay.metered.ca:80'),
      meteredTurn('turn:global.relay.metered.ca:80?transport=tcp'),
      meteredTurn('turn:global.relay.metered.ca:443'),
      meteredTurn('turns:global.relay.metered.ca:443?transport=tcp'),
      {'urls': 'stun:stun.l.google.com:19302'},
      {'urls': 'stun:stun.cloudflare.com:3478'},
      {'urls': 'stun:stun1.l.google.com:19302'},
      // Static-auth TURN, TLS/TCP FIRST (v1.6.0): mobile carriers
      // often block or shape UDP, so a UDP relay allocation is
      // gathered last, not first — the TLS (turns:443) and TCP
      // (turn:443/80?transport=tcp) relays, which look like web
      // traffic, are allocated up front. UDP entries stay: on
      // networks where UDP works they are still gathered and
      // usable, and libwebrtc still prefers a working UDP relay
      // pair in its checks. Same order for the legacy fallback.
      turn('turns:$_staticAuthHost:443'),
      turn('turn:$_staticAuthHost:443?transport=tcp'),
      turn('turn:$_staticAuthHost:80?transport=tcp'),
      turn('turn:$_staticAuthHost:443'),
      turn('turn:$_staticAuthHost:80'),
      // Second independent relay (v1.6.6): freeturn.net is the
      // other no-signup free TURN (public demo credentials
      // free/free — see e.g. Mozilla's TURN/TLS test reports
      // using turns:freeturn.net:5349 with free/free). It sits
      // AFTER Metered, so Metered stays primary: if Metered
      // refuses an allocation or is unreachable on a carrier,
      // the gather still has a relay to fall back to. Same
      // order — TLS/TCP first, UDP last. If it ever refuses,
      // libwebrtc just skips those candidates; a dead backup
      // costs a few allocation round-trips, never the call.
      freeTurn('turns:freeturn.net:5349'),
      freeTurn('turn:freeturn.net:3478?transport=tcp'),
      freeTurn('turn:freeturn.net:3478'),
      // Legacy OpenRelay entries as a fallback.
      legacyTurn('turns:openrelay.metered.ca:443'),
      legacyTurn('turn:openrelay.metered.ca:443?transport=tcp'),
      legacyTurn('turn:openrelay.metered.ca:80?transport=tcp'),
      legacyTurn('turn:openrelay.metered.ca:443'),
      legacyTurn('turn:openrelay.metered.ca:80'),
    ];
  }
}
