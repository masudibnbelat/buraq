// Location: lib/services/e2ee_service.dart
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api_client.dart';
import 'auth_service.dart';

/// 1-1 message E2EE (v2.0.9) — X25519 ECDH + AES-256-GCM, client-side only.
/// Group E2EE (v2.1.0) + media E2EE (v2.1.0) live here too — see the
/// section comments below for how each one works and its limits.
/// Ratchet (v2.2.0): every message gets a fresh key, and the keys
/// rotate like Signal's Double Ratchet — see the ratchet section.
/// X3DH prekeys (v2.4.0): the FIRST message is rooted in the
/// receiver's prekey bundle, not just the static key — see the
/// prekey section below.
///
/// HOW IT WORKS
/// * Every phone generates one X25519 identity keypair. The private
///   key lives in the Android Keystore (FlutterSecureStorage) and
///   NEVER leaves the phone. The public key is uploaded once to the
///   server (POST /keys, server 1.1.4) — the server is only a
///   directory for public keys.
/// * To send to a peer, this phone fetches the peer's public key
///   (GET /keys/:username), runs ECDH with its own private key, and
///   derives one AES-256 key per peer via HKDF-SHA256
///   (info 'tabut-e2ee-v1'). The message text (and the reply quote)
///   is encrypted with AES-256-GCM under that key, one fresh random
///   nonce per message, and the wire string rides the normal opaque
///   envelope — the server forwards it without ever seeing
///   plaintext. The receiver derives the same shared secret from
///   ITS private key + the sender's public key and decrypts.
/// * Decrypted messages are stored PLAINTEXT in the local SQLite
///   history (same as before) — the phone's own storage is trusted,
///   the server is not.
///
/// HONEST LIMITS — read before extending:
/// * 1-1 text (kinds 'message' and 'edit', incl. captions and
///   reply quotes), group text (per-member map, v2.1.0) and media
///   files (per-file key in the envelope, v2.1.0) are encrypted.
///   Stories and group events (rename/add/remove) are NOT.
/// * Ratchet (v2.2.0): every message gets a fresh key and the DH
///   key rotates like Signal's Double Ratchet — but no X3DH
///   prekeys, so the FIRST message each way is rooted in the
///   static shared secret (recoverable if the static key is
///   stolen AND that first message was recorded); from the first
///   DH exchange onward, old keys cannot be re-derived. Not
///   byte-compatible with Signal, not audited.
/// * X3DH (v2.4.0): the first message IS rooted in the receiver's
///   prekey bundle (signed prekey + one one-time prekey) — a
///   stolen static key can no longer open a recorded first
///   message, because the one-time prekey's private half is
///   deleted after one use. No SPK signature in v1 (X25519 cannot
///   sign; an Ed25519 signing identity is the future step), so
///   the bundle is trusted via the same server trust as the
///   /keys directory.
/// * If the peer reinstalls (new keypair), messages encrypted to
///   the OLD key cannot be decrypted — the receiver shows
///   "couldn't decrypt" and the sender re-sends. The peer key is
///   re-fetched after 24h and once more on decrypt failure, so the
///   window is at most one stale message.
/// * A lost phone means a lost private key — but history is already
///   plaintext locally, so nothing already received is lost.
class E2eeService {
  E2eeService._();
  static final E2eeService instance = E2eeService._();

  /// Wire prefix for an encrypted text field:
  /// `e2ee1.<base64url nonce>.<base64url ciphertext>.<base64url mac>`
  static const String wirePrefix = 'e2ee1.';
  /// An E2EE envelope — v1 (`e2ee1.`, static key), v2 (`e2ee2.`,
  /// ratcheted key) or v3 (`e2ee3.`, ratcheted + X3DH first
  /// message). v1 is only still read, never written.
  static bool isEncrypted(String text) =>
      text.startsWith(wirePrefix) ||
      text.startsWith(wirePrefixV2) ||
      text.startsWith(wirePrefixV3);
  static bool isRatcheted(String text) =>
      text.startsWith(wirePrefixV2) || text.startsWith(wirePrefixV3);
  static bool isX3dh(String text) => text.startsWith(wirePrefixV3);

  static const _privKeyStorageKey = 'e2ee_privkey_v1';
  static const _uploadedFlagKey = 'e2ee_pubkey_uploaded_v1';
  static const _peerKeysPrefsKey = 'e2ee_peer_keys_v1';
  static const _peerKeyMaxAge = Duration(hours: 24);

  static final _x25519 = X25519();
  static final _aesGcm = AesGcm.with256bits();
  static final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  static final _hkdfInfo = utf8.encode('tabut-e2ee-v1');
  static final _secureRandom = math.Random.secure();

  // Ratchet (v2.2.0) — Signal-style Double Ratchet, simplified:
  // no X3DH prekeys (the first chain comes from the static shared
  // secret); everything else follows Signal's construction.
  static const String wirePrefixV2 = 'e2ee2.';
  static const _ratchetRootInfo = 'tabut-ratchet-root-v2';
  static const _ratchetPairInfo = 'tabut-ratchet-v2';
  static const _ratchetStorePrefix = 'e2ee_ratchet_v2_';
  static const _maxSkippedKeys = 100;
  static final _hkdf64 = Hkdf(hmac: Hmac.sha256(), outputLength: 64);
  static final _hmac = Hmac.sha256();

  // X3DH prekeys (v2.4.0) — Signal's first-message handshake.
  // Wire v3: `e2ee3.<spkId>.<opkId>.<dhPub>.<counter>.<nonce>.
  // <ct>.<mac>` — the first message of a session carries the
  // prekey ids the receiver needs to re-derive the session root.
  static const String wirePrefixV3 = 'e2ee3.';
  static const _x3dhInfo = 'tabut-x3dh-v1';
  static const _prekeyStoreKey = 'e2ee_prekeys_v1';
  static const _prekeyCheckPrefsKey = 'e2ee_prekey_check_at_v1';
  static const _prekeyTopupPrefsKey = 'e2ee_prekey_topup_at_v1';
  static const _prekeyTargetCount = 50;
  static const _prekeyLowWatermark = 10;

  final _secureStorage = const FlutterSecureStorage();

  SimpleKeyPair? _ownKeyPair;
  String? _ownPublicKeyBase64;
  bool _pubkeyUploaded = false;
  bool _ownKeyReady = false;

  /// username (lowercased) -> (public key base64, fetchedAtMs).
  final Map<String, _PeerKey> _peerKeys = {};
  bool _peerCacheLoaded = false;
  final Map<String, Future<String?>> _peerFetches = {};
  final Map<String, SecretKey> _sharedAesKeys = {};

  /// My X3DH prekeys (v2.4.0): one long-lived signed prekey +
  /// one-time prekeys, stored as 32-byte SEEDS in secure storage
  /// (the public key is derived from the seed on demand). The
  /// private halves never leave this phone.
  int? _spkId;
  List<int>? _spkSeed;
  final Map<int, List<int>> _opkSeeds = {};
  int _nextOpkId = 1;
  bool _prekeysLoaded = false;
  Future<void>? _prekeyEnsureInFlight;

  Future<void> _loadPrekeys() async {
    if (_prekeysLoaded) return;
    _prekeysLoaded = true;
    try {
      final raw = await _secureStorage.read(key: _prekeyStoreKey);
      if (raw == null || raw.isEmpty) return;
      final j = jsonDecode(raw) as Map<String, dynamic>;
      _spkId = (j['spkId'] as num?)?.toInt();
      final spkSeed = j['spkSeed'] as String?;
      if (spkSeed != null && spkSeed.isNotEmpty) {
        _spkSeed = base64Decode(spkSeed);
      }
      _nextOpkId = (j['nextOpkId'] as num?)?.toInt() ?? 1;
      final opks = j['opks'] as Map<String, dynamic>?;
      if (opks != null) {
        for (final e in opks.entries) {
          final id = int.tryParse(e.key);
          if (id != null && e.value is String) {
            _opkSeeds[id] = base64Decode(e.value as String);
          }
        }
      }
    } catch (_) {
      // Corrupt store: drop it — ensurePrekeys() regenerates.
      _spkId = null;
      _spkSeed = null;
      _opkSeeds.clear();
      _nextOpkId = 1;
    }
  }

  Future<void> _savePrekeys() async {
    try {
      await _secureStorage.write(
        key: _prekeyStoreKey,
        value: jsonEncode({
          'spkId': _spkId,
          'spkSeed':
              _spkSeed == null ? null : base64Encode(_spkSeed!),
          'nextOpkId': _nextOpkId,
          'opks': {
            for (final e in _opkSeeds.entries)
              '${e.key}': base64Encode(e.value),
          },
        }),
      );
    } catch (e) {
      debugPrint('Tabut E2EE: prekey store save failed: $e');
    }
  }

  List<int> _randomSeed() =>
      List<int>.generate(32, (_) => _secureRandom.nextInt(256));

  Future<SimplePublicKey> _pubFromSeed(List<int> seed) async {
    final pair = await _x25519.newKeyPairFromSeed(seed);
    return pair.extractPublicKey();
  }

  /// Load or generate my identity keypair; upload the public key
  /// when it has not been uploaded yet. Never throws — returns
  /// false when there is no usable keypair. Safe to call often:
  /// after the first run it is one flag check (+ one upload retry
  /// while the public key is not yet on the server).
  Future<bool> ensureOwnKey() async {
    if (_ownKeyReady && _ownKeyPair != null) {
      if (!_pubkeyUploaded) await _uploadOwnKey();
      // Prekeys ride along (fire-and-forget): a first message TO
      // me needs my bundle on the server, but the sender falls
      // back to the static root when it is not there yet.
      unawaited(ensurePrekeys());
      return true;
    }
    try {
      final stored = await _secureStorage.read(key: _privKeyStorageKey);
      var generated = false;
      if (stored != null && stored.isNotEmpty) {
        try {
          final seed = base64Decode(stored);
          if (seed.length == 32) {
            _ownKeyPair = await _x25519.newKeyPairFromSeed(seed);
          }
        } catch (_) {
          _ownKeyPair = null;
        }
      }
      if (_ownKeyPair == null) {
        _ownKeyPair = await _x25519.newKeyPair();
        generated = true;
        final priv = await _ownKeyPair!.extractPrivateKeyBytes();
        await _secureStorage.write(
          key: _privKeyStorageKey,
          value: base64Encode(priv),
        );
      }
      final pub = await _ownKeyPair!.extractPublicKey();
      _ownPublicKeyBase64 = base64Encode(pub.bytes);
      _ownKeyReady = true;
      final prefs = await SharedPreferences.getInstance();
      // A freshly generated keypair was never uploaded — the old
      // flag belongs to the previous keypair.
      if (generated) await prefs.setBool(_uploadedFlagKey, false);
      _pubkeyUploaded = generated
          ? false
          : (prefs.getBool(_uploadedFlagKey) ?? false);
      if (!_pubkeyUploaded) await _uploadOwnKey();
      // Prekeys ride along (fire-and-forget): a first message TO
      // me needs my bundle on the server, but the sender falls
      // back to the static root when it is not there yet.
      unawaited(ensurePrekeys());
      return true;
    } catch (e) {
      debugPrint('Tabut E2EE: own key failed: $e');
      return false;
    }
  }

  Future<void> _uploadOwnKey() async {
    final token = AuthService.instance.token;
    final pub = _ownPublicKeyBase64;
    if (token == null || token.isEmpty || pub == null) return;
    try {
      await ApiClient().uploadIdentityKey(token, pub);
      _pubkeyUploaded = true;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_uploadedFlagKey, true);
    } catch (e) {
      debugPrint('Tabut E2EE: public key upload failed: $e');
    }
  }

  // ---------------------------------------------------------------
  // X3DH prekeys (v2.4.0) — the first message, Signal-style.
  //
  // The ratchet's root key used to come from the static shared
  // secret alone — a stolen static key + a recorded first message
  // opened that message. X3DH mixes four DH outputs into the
  // session secret SK:
  //   DH1 = DH(my identity, peer's signed prekey)
  //   DH2 = DH(my ephemeral, peer's identity)
  //   DH3 = DH(my ephemeral, peer's signed prekey)
  //   DH4 = DH(my ephemeral, peer's one-time prekey) — when one
  //         is left; without it the bundle still works (DH1..3).
  //   SK  = HKDF(DH1||DH2||DH3||DH4, info 'tabut-x3dh-v1')
  //   root = HKDF(SK, info 'tabut-ratchet-root-v2') — the SAME
  //   root derivation as v2, only the input secret changed.
  // The receiver re-derives SK from ITS private halves + the
  // sender's ephemeral public key (the wire's DH field) + the
  // prekey ids (the wire's v3 fields), then DELETES the one-time
  // prekey — so even a later static-key theft cannot re-derive
  // the first message's key: DH2 needed the ephemeral (deleted
  // on the sender's ratchet step) and DH4 needed the one-time
  // key (deleted on receipt).
  //
  // Honest limits: no SPK signature in v1 — X25519 cannot sign,
  // and Tabut has no Ed25519 signing identity yet, so the bundle
  // is trusted via the same server trust as the /keys directory.
  // The signed prekey is long-lived (id 1, never rotated in v1);
  // its theft alone does not open a first message (DH2/DH4 still
  // need deleted keys). A peer with no prekeys (old app / old
  // server) falls back to the v2 static root — the message still
  // sends, just without the prekey protection.
  // ---------------------------------------------------------------

  /// Make sure my prekeys exist on the server: generate the signed
  /// prekey + a batch of one-time prekeys on first setup, and top
  /// the pool back up to [_prekeyTargetCount] whenever it runs low.
  /// Never throws. Concurrent callers share one run; the network
  /// check is at most once an hour unless [force] (after an OPK
  /// was consumed). Safe to call often.
  Future<void> ensurePrekeys({bool force = false}) async {
    // NOTE (v2.5.2): this guard only works because
    // _ensurePrekeysInner() can no longer synchronously call back
    // into ensureOwnKey()/ensurePrekeys() — its first await is
    // _loadPrekeys(), so control returns here and the assignment
    // below runs before any nested call can arrive.
    if (_prekeyEnsureInFlight != null) {
      await _prekeyEnsureInFlight;
      return;
    }
    final fut = _ensurePrekeysInner(force: force);
    _prekeyEnsureInFlight = fut;
    try {
      await fut;
    } finally {
      if (_prekeyEnsureInFlight == fut) _prekeyEnsureInFlight = null;
    }
  }

  Future<void> _ensurePrekeysInner({required bool force}) async {
    // v2.5.2 — NEVER call ensureOwnKey() here. It caused a Stack
    // Overflow that killed the app on every launch (logcat
    // 2026-12-06 09:51: `Unhandled Exception: Stack Overflow`,
    // ~34,000 frames, UI isolate dead -> ANR -> system kills the
    // process ~1 s after start, on both phones, even in airplane
    // mode). The cycle, three functions, no await between them:
    //   ensureOwnKey() -> ensurePrekeys() -> _ensurePrekeysInner()
    //   -> ensureOwnKey() -> ...
    // ensureOwnKey()'s fast path (key already loaded) calls
    // ensurePrekeys() synchronously, and ensurePrekeys() only
    // sets its _prekeyEnsureInFlight guard AFTER
    // _ensurePrekeysInner() suspends — but _ensurePrekeysInner()
    // awaited ensureOwnKey() on its FIRST line, so the nested
    // call re-entered ensurePrekeys() while the guard was still
    // null, forever. Every caller of ensurePrekeys() already has
    // the identity key ready (both sites are inside ensureOwnKey
    // itself, after the key is loaded; the third is
    // _consumeOwnOneTimePrekey, after a decrypt), so a direct
    // state check is enough — and it breaks the cycle for good.
    if (!_ownKeyReady || _ownKeyPair == null) return;
    final token = AuthService.instance.token;
    if (token == null || token.isEmpty) return;
    await _loadPrekeys();
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now().millisecondsSinceEpoch;
      final lastCheck = prefs.getInt(_prekeyCheckPrefsKey) ?? 0;
      final hasSpk = _spkId != null && _spkSeed != null;
      if (!force &&
          hasSpk &&
          now - lastCheck < const Duration(hours: 1).inMilliseconds) {
        return;
      }
      await prefs.setInt(_prekeyCheckPrefsKey, now);
      if (!hasSpk) {
        // First setup (or a wiped store): new signed prekey + a
        // full batch. The signed prekey in the body makes the
        // server REPLACE the old set — the old one-time keys are
        // dead anyway (their private halves are gone).
        _spkId = 1;
        _spkSeed = _randomSeed();
        _opkSeeds.clear();
        _nextOpkId = 1;
        final uploads = <Map<String, dynamic>>[];
        for (var i = 0; i < _prekeyTargetCount; i++) {
          final id = _nextOpkId++;
          final seed = _randomSeed();
          _opkSeeds[id] = seed;
          final pub = await _pubFromSeed(seed);
          uploads.add({
            'id': id,
            'public_key': base64Encode(pub.bytes),
          });
        }
        await _savePrekeys();
        final spkPub = await _pubFromSeed(_spkSeed!);
        await ApiClient().uploadPrekeys(
          token,
          signedPrekey: {
            'id': _spkId,
            'public_key': base64Encode(spkPub.bytes),
          },
          oneTimePrekeys: uploads,
        );
        return;
      }
      // Top-up: ask the server how many I have left, and only
      // fill back to the target when the pool ran low.
      final mine = await ApiClient().myPrekeys(token);
      if (mine == null) return;
      if (mine.onetimeCount >= _prekeyLowWatermark) return;
      final shortfall = _prekeyTargetCount - mine.onetimeCount;
      if (shortfall <= 0) return;
      final uploads = <Map<String, dynamic>>[];
      for (var i = 0; i < shortfall; i++) {
        final id = _nextOpkId++;
        final seed = _randomSeed();
        _opkSeeds[id] = seed;
        final pub = await _pubFromSeed(seed);
        uploads.add({'id': id, 'public_key': base64Encode(pub.bytes)});
      }
      await _savePrekeys();
      await ApiClient().uploadPrekeys(token, oneTimePrekeys: uploads);
    } catch (e) {
      debugPrint('Tabut E2EE: prekey ensure failed: $e');
    }
  }

  /// Delete one of MY one-time prekeys after it was used to open a
  /// first message, then top the pool back up (fire-and-forget,
  /// rate-limited to once per 10 minutes).
  Future<void> _consumeOwnOneTimePrekey(int opkId) async {
    await _loadPrekeys();
    if (!_opkSeeds.containsKey(opkId)) return;
    _opkSeeds.remove(opkId);
    await _savePrekeys();
    final prefs = await SharedPreferences.getInstance();
    final now = DateTime.now().millisecondsSinceEpoch;
    final lastTopup = prefs.getInt(_prekeyTopupPrefsKey) ?? 0;
    if (now - lastTopup < const Duration(minutes: 10).inMilliseconds) {
      return;
    }
    await prefs.setInt(_prekeyTopupPrefsKey, now);
    unawaited(ensurePrekeys(force: true));
  }

  /// X3DH for a first message to [peer]: fetch the peer's prekey
  /// bundle, mix the four DH outputs into SK, derive the session
  /// root from it. Returns the root + the ephemeral keypair (which
  /// BECOMES the ratchet's DH key for the first step) + the
  /// signed prekey (the first step's DH partner) + the ids the
  /// wire must carry. Null when the peer has no prekeys — the
  /// caller then falls back to the v2 static root.
  Future<
      ({
        List<int> root,
        List<int> ekPriv,
        List<int> ekPub,
        List<int> spkPub,
        int spkId,
        int opkId,
      })?> _tryX3dhInit(String peer, String peerKeyB64) async {
    final token = AuthService.instance.token;
    if (token == null || token.isEmpty) return null;
    if (_ownKeyPair == null) return null;
    PrekeyBundle? bundle;
    try {
      bundle = await ApiClient().fetchPrekeyBundle(token, peer);
    } catch (e) {
      debugPrint('Tabut E2EE: prekey bundle fetch failed for $peer: $e');
      return null;
    }
    if (bundle == null) return null;
    try {
      final peerIdentity = SimplePublicKey(
        base64Decode(peerKeyB64),
        type: KeyPairType.x25519,
      );
      final spkPub = SimplePublicKey(
        base64Decode(bundle.signedPrekey),
        type: KeyPairType.x25519,
      );
      final ekPair = await _x25519.newKeyPair();
      final ekPriv = await ekPair.extractPrivateKeyBytes();
      final ekPub = (await ekPair.extractPublicKey()).bytes;
      final dh = <List<int>>[];
      // DH1 = DH(my identity, peer's signed prekey).
      dh.add(await _ecdh(_ownKeyPair!, spkPub));
      // DH2 = DH(my ephemeral, peer's identity).
      dh.add(await _ecdh(ekPair, peerIdentity));
      // DH3 = DH(my ephemeral, peer's signed prekey).
      dh.add(await _ecdh(ekPair, spkPub));
      // DH4 = DH(my ephemeral, peer's one-time prekey).
      if (bundle.oneTimePrekey != null) {
        dh.add(await _ecdh(
          ekPair,
          SimplePublicKey(
            base64Decode(bundle.oneTimePrekey!),
            type: KeyPairType.x25519,
          ),
        ));
      }
      final ikm = dh.expand((b) => b).toList();
      final sk = await _hkdf.deriveKey(
        secretKey: SecretKey(ikm),
        info: utf8.encode(_x3dhInfo),
      );
      final root = await _hkdf
          .deriveKey(secretKey: sk, info: utf8.encode(_ratchetRootInfo))
          .then((k) => k.extractBytes());
      return (
        root: root,
        ekPriv: ekPriv,
        ekPub: ekPub,
        spkPub: spkPub.bytes,
        spkId: bundle.signedPrekeyId,
        opkId: bundle.oneTimePrekeyId ?? 0,
      );
    } catch (e) {
      debugPrint('Tabut E2EE: X3DH init failed for $peer: $e');
      return null;
    }
  }

  /// The receiver's half of X3DH: re-derive SK from MY private
  /// halves (identity + signed prekey + one-time prekey) and the
  /// sender's identity + ephemeral public keys. Returns (SK bytes,
  /// the DH3 shared secret) — DH3 is also the first chain's DH
  /// input, so it is returned to avoid recomputing it. Throws when
  /// a needed private key is missing (e.g. the one-time key was
  /// already used) — the caller then shows "couldn't decrypt".
  Future<(List<int>, List<int>)> _x3dhReceiverSecret({
    required String senderIdentityB64,
    required List<int> senderDhPub,
    required int spkId,
    required int opkId,
  }) async {
    await _loadPrekeys();
    if (_ownKeyPair == null) {
      throw const FormatException('x3dh: no own key');
    }
    if (_spkId != spkId || _spkSeed == null) {
      throw const FormatException('x3dh: unknown signed prekey');
    }
    final spkPair = await _x25519.newKeyPairFromSeed(_spkSeed!);
    final senderIdentity = SimplePublicKey(
      base64Decode(senderIdentityB64),
      type: KeyPairType.x25519,
    );
    final senderDh = SimplePublicKey(senderDhPub, type: KeyPairType.x25519);
    final dh = <List<int>>[];
    // DH1 = DH(my signed prekey, sender's identity).
    dh.add(await _ecdh(spkPair, senderIdentity));
    // DH2 = DH(my identity, sender's ephemeral).
    dh.add(await _ecdh(_ownKeyPair!, senderDh));
    // DH3 = DH(my signed prekey, sender's ephemeral).
    final dh3 = await _ecdh(spkPair, senderDh);
    dh.add(dh3);
    // DH4 = DH(my one-time prekey, sender's ephemeral).
    if (opkId != 0) {
      final seed = _opkSeeds[opkId];
      if (seed == null) {
        throw const FormatException('x3dh: one-time prekey already used');
      }
      final opkPair = await _x25519.newKeyPairFromSeed(seed);
      dh.add(await _ecdh(opkPair, senderDh));
    }
    final ikm = dh.expand((b) => b).toList();
    final sk = await _hkdf.deriveKey(
      secretKey: SecretKey(ikm),
      info: utf8.encode(_x3dhInfo),
    );
    return (await sk.extractBytes(), dh3);
  }

  /// One X25519 ECDH, returning the raw 32-byte shared secret.
  Future<List<int>> _ecdh(
    SimpleKeyPair keyPair,
    SimplePublicKey remote,
  ) async {
    final shared = await _x25519.sharedSecretKey(
      keyPair: keyPair,
      remotePublicKey: remote,
    );
    return shared.extractBytes();
  }

  /// Synchronous readiness check for the send-time lock icon: my
  /// keypair is loaded, my public key is on the server, and the
  /// peer's public key is cached. The async send path encrypts
  /// exactly when this is true.
  bool isReadyFor(String peerUsername) {
    final peer = peerUsername.toLowerCase();
    return _ownKeyReady &&
        _ownKeyPair != null &&
        _pubkeyUploaded &&
        _peerKeys.containsKey(peer);
  }

  /// Warm the peer-key cache in the background — call when a 1-1
  /// chat opens, so the first message can already be encrypted.
  void warmPeerKey(String peerUsername) {
    final peer = peerUsername.toLowerCase();
    if (peer.isEmpty) return;
    unawaited(peerPublicKey(peer));
  }

  Future<void> _loadPeerCache() async {
    if (_peerCacheLoaded) return;
    _peerCacheLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_peerKeysPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      for (final entry in map.entries) {
        final v = entry.value;
        if (v is Map) {
          final key = v['key'] as String?;
          final at = (v['at'] as num?)?.toInt() ?? 0;
          if (key != null && key.isNotEmpty) {
            _peerKeys[entry.key.toLowerCase()] = _PeerKey(key, at);
          }
        }
      }
    } catch (_) {
      // Corrupt cache: drop it — the server is the source of truth.
    }
  }

  Future<void> _savePeerCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final map = <String, dynamic>{};
      _peerKeys.forEach((username, v) {
        map[username] = {'key': v.key, 'at': v.fetchedAtMs};
      });
      await prefs.setString(_peerKeysPrefsKey, jsonEncode(map));
    } catch (_) {}
  }

  /// The peer's public key (base64), from cache or the server.
  /// Null when the peer has no key (old app version) or the fetch
  /// failed and nothing is cached. Concurrent callers share one
  /// fetch; a stale cached key is returned on fetch failure.
  Future<String?> peerPublicKey(String username) async {
    final peer = username.toLowerCase();
    if (peer.isEmpty) return null;
    await _loadPeerCache();
    final cached = _peerKeys[peer];
    final now = DateTime.now().millisecondsSinceEpoch;
    if (cached != null &&
        now - cached.fetchedAtMs < _peerKeyMaxAge.inMilliseconds) {
      return cached.key;
    }
    final inFlight = _peerFetches[peer];
    if (inFlight != null) return inFlight;
    final fut = _fetchPeerKey(peer);
    _peerFetches[peer] = fut;
    try {
      return await fut;
    } finally {
      _peerFetches.remove(peer);
    }
  }

  /// Raw fetch from the server — always hits the network. Used by
  /// [peerPublicKey] and once more on decrypt failure (the peer
  /// may have a new keypair after a reinstall).
  Future<String?> _fetchPeerKey(String peer) async {
    final token = AuthService.instance.token;
    if (token == null || token.isEmpty) return _peerKeys[peer]?.key;
    try {
      final key = await ApiClient().fetchIdentityKey(token, peer);
      if (key != null && key.isNotEmpty) {
        final old = _peerKeys[peer];
        _peerKeys[peer] = _PeerKey(
          key,
          DateTime.now().millisecondsSinceEpoch,
        );
        if (old?.key != key) _sharedAesKeys.remove(peer);
        unawaited(_savePeerCache());
        return key;
      }
      return _peerKeys[peer]?.key;
    } catch (_) {
      return _peerKeys[peer]?.key;
    }
  }

  Future<SecretKey?> _sharedKey(String peer, String peerPublicKeyBase64) async {
    final cached = _sharedAesKeys[peer];
    if (cached != null) return cached;
    if (!await ensureOwnKey()) return null;
    try {
      final peerBytes = base64Decode(peerPublicKeyBase64);
      if (peerBytes.length != 32) return null;
      final remote = SimplePublicKey(peerBytes, type: KeyPairType.x25519);
      final shared = await _x25519.sharedSecretKey(
        keyPair: _ownKeyPair!,
        remotePublicKey: remote,
      );
      final aesKey = await _hkdf.deriveKey(
        secretKey: shared,
        info: _hkdfInfo,
      );
      _sharedAesKeys[peer] = aesKey;
      return aesKey;
    } catch (e) {
      debugPrint('Tabut E2EE: shared key failed for $peer: $e');
      return null;
    }
  }

  /// Encrypt [plaintext] (and the reply quote) for [peerUsername].
  /// Returns the wire strings, or null when E2EE is not available
  /// for this peer (no key yet, offline, own key not uploaded) —
  /// the caller then sends plaintext.
  Future<({String text, String? replyTo})?> encryptFor(
    String peerUsername,
    String plaintext, {
    String? replyTo,
  }) async {
    if (plaintext.isEmpty) return null;
    final peer = peerUsername.toLowerCase();
    if (peer.isEmpty) return null;
    String? wireReplyTo;
    if (replyTo != null && replyTo.isNotEmpty) {
      // A quote that fails to encrypt must not drop the message —
      // it goes out without a quote instead.
      wireReplyTo = await _encryptString(peer, replyTo);
    }
    final wireText = await _encryptString(peer, plaintext);
    if (wireText == null) return null;
    return (text: wireText, replyTo: wireReplyTo);
  }

  /// Shared core: encrypt one string for [peerUsername] with the
  /// per-peer RATCHET (v2.2.0) — a fresh message key every time.
  /// Null when E2EE is unavailable for the peer. Used for message
  /// text, reply quotes and media keys alike (group map entries
  /// and media keys flow through here, so they ratchet too).
  Future<String?> _encryptString(String peer, String plaintext) async {
    if (plaintext.isEmpty) return null;
    if (!await ensureOwnKey()) return null;
    // Without my public key on the server the peer cannot fetch
    // it to decrypt — encrypting now would only produce an
    // unreadable message.
    if (!_pubkeyUploaded) return null;
    final peerKey = await peerPublicKey(peer);
    if (peerKey == null) return null;
    final staticKey = await _sharedKey(peer, peerKey);
    if (staticKey == null) return null;
    try {
      return await _withPeerLock(peer, () async {
        final state = await _ratchetState(
          peer,
          staticKey,
          peerKeyB64: peerKey,
          forSend: true,
        );
        final step = await _ratchetSendStep(
          state,
          SimplePublicKey(
            base64Decode(peerKey),
            type: KeyPairType.x25519,
          ),
        );
        final box = await _aesGcm.encrypt(
          utf8.encode(plaintext),
          secretKey: step.$1,
        );
        await _saveRatchetState(peer, state);
        // The session's first message rides v3 when it was rooted
        // in X3DH — the wire carries the prekey ids the receiver
        // needs to re-derive the root.
        if (step.$3 != 0) {
          return _packV3(box, state.myDhPubB64, step.$2, step.$3, step.$4);
        }
        return _packV2(box, state.myDhPubB64, step.$2);
      });
    } catch (e) {
      debugPrint('Tabut E2EE: encrypt failed for $peer: $e');
      return null;
    }
  }

  /// Shared core: decrypt one wire string from [senderUsername].
  /// Returns the plaintext, or null when the string is not an E2EE
  /// envelope. Throws when the envelope IS E2EE but cannot be
  /// decrypted.
  Future<String?> _decryptString(String senderUsername, String wire) async {
    if (!isEncrypted(wire)) return null;
    final peer = senderUsername.toLowerCase();
    if (peer.isEmpty) throw const FormatException('e2ee: no sender');
    // v1 (static key) is still read — messages sent by 2.0.9/2.1.0
    // before the upgrade, and in-flight ones during it.
    if (!isRatcheted(wire)) {
      try {
        return await _decryptWithCurrentKey(peer, wire);
      } catch (_) {
        // The sender may have a new keypair (reinstall) — refresh
        // the peer key once and retry. If it still fails, the
        // message was encrypted to a key we no longer share.
        final fresh = await _fetchPeerKey(peer);
        if (fresh == null) rethrow;
        return await _decryptWithCurrentKey(peer, wire);
      }
    }
    try {
      return await _ratchetDecrypt(peer, wire);
    } catch (_) {
      // Same one-retry rule as v1: the sender may have
      // reinstalled, so their static key changed — refresh once
      // and retry (the ratchet re-inits from the new static key).
      final fresh = await _fetchPeerKey(peer);
      if (fresh == null) rethrow;
      _sharedAesKeys.remove(peer);
      return await _ratchetDecrypt(peer, wire);
    }
  }

  /// v2 wire: `e2ee2.<myDhPub>.<counter>.<nonce>.<ct>.<mac>` — the
  /// sender's current DH public key + the message's chain counter
  /// ride along so the receiver can ratchet and find the key.
  String _packV2(SecretBox box, String dhPubB64, int counter) =>
      '$wirePrefixV2$dhPubB64.$counter.'
      '${base64Url.encode(box.nonce)}.'
      '${base64Url.encode(box.cipherText)}.'
      '${base64Url.encode(box.mac.bytes)}';

  /// v3 wire: `e2ee3.<spkId>.<opkId>.<myDhPub>.<counter>.<nonce>.<ct>.<mac>`
  /// — the session's FIRST message, rooted in X3DH (v2.4.0). The
  /// prekey ids ride along so the receiver can re-derive the
  /// session root; `opkId` is 0 when the peer had no one-time
  /// prekey left.
  String _packV3(
    SecretBox box,
    String dhPubB64,
    int counter,
    int spkId,
    int opkId,
  ) =>
      '$wirePrefixV3$spkId.$opkId.$dhPubB64.$counter.'
      '${base64Url.encode(box.nonce)}.'
      '${base64Url.encode(box.cipherText)}.'
      '${base64Url.encode(box.mac.bytes)}';

  // ---------------------------------------------------------------
  // Ratchet (v2.2.0) — Signal-style Double Ratchet, simplified.
  //
  // Every message gets a FRESH key: a symmetric chain step
  // (HMAC) derives the message key and the next chain key, and
  // the message key is deleted after use — a leaked chain key
  // exposes future messages, never past ones. A DH ratchet step
  // (new ephemeral X25519 keypair, exchanged in the wire's DH
  // field) re-roots the chain whenever the peer's DH key changes
  // — so even a stolen static private key cannot re-derive old
  // message keys: they also needed ephemeral private keys that
  // were deleted after the step. Out-of-order messages are
  // covered by skipped keys (up to 100 per chain), and the
  // previous receiving chain is kept for late messages from the
  // old DH step.
  //
  // Honest limits (not Signal-identical): X3DH prekeys (v2.4.0)
  // root the FIRST message in the receiver's prekey bundle, but
  // there is no SPK signature (X25519 cannot sign) and no
  // prekey-bundle authentication beyond the /keys directory's
  // server trust. Not byte-compatible with Signal, not audited.
  // ---------------------------------------------------------------

  /// One peer's ratchet state. Persisted per peer in secure
  /// storage (the chain keys are as sensitive as the private
  /// key) and cached in memory; the state is written back
  /// (awaited) on every send/receive, BEFORE the message is
  /// considered sent/delivered — a crash between the send and
  /// the write would otherwise reuse a counter and desync.
  final Map<String, _RatchetState> _ratchetStates = {};

  /// In-flight ratchet operation per peer — encrypt/decrypt for
  /// one peer never run concurrently (two interleaved decrypts
  /// could both advance the same chain and one would overwrite
  /// the other's persisted state).
  final Map<String, Future<void>> _ratchetLocks = {};

  Future<T> _withPeerLock<T>(String peer, Future<T> Function() fn) async {
    final prev = _ratchetLocks[peer] ?? Future.value();
    final gate = Completer<void>();
    _ratchetLocks[peer] = gate.future;
    await prev;
    try {
      return await fn();
    } finally {
      gate.complete();
      if (_ratchetLocks[peer] == gate.future) _ratchetLocks.remove(peer);
    }
  }

  Future<_RatchetState> _ratchetState(
    String peer,
    SecretKey staticKey, {
    required String peerKeyB64,
    bool forSend = false,
  }) async {
    final cached = _ratchetStates[peer];
    if (cached != null) return cached;
    _RatchetState? loaded;
    try {
      final raw = await _secureStorage.read(
        key: '$_ratchetStorePrefix$peer',
      );
      if (raw != null) loaded = _RatchetState.fromJson(raw);
    } catch (_) {
      loaded = null;
    }
    if (loaded != null) {
      _ratchetStates[peer] = loaded;
      return loaded;
    }
    // Fresh state: X3DH first (v2.4.0) when SENDING — root the
    // session in the peer's prekey bundle, so a stolen static key
    // cannot open the first message. Without prekeys (old app /
    // old server) the root comes from the static shared secret,
    // as in v2.2.0. A RECEIVING fresh state never does X3DH here:
    // its root comes from the incoming v3 message itself (see
    // _ratchetDecrypt), and fetching the sender's bundle would
    // wrongly consume one of the SENDER's one-time keys.
    // A corrupt stored state re-inits the same way — self-healing,
    // because the new DH public key triggers a fresh chain on the
    // peer.
    List<int> rootBytes;
    List<int> dhPriv;
    List<int> dhPub;
    List<int>? x3dhSpkPub;
    var x3dhSpkId = 0;
    var x3dhOpkId = 0;
    final x3dh = forSend ? await _tryX3dhInit(peer, peerKeyB64) : null;
    if (x3dh != null) {
      rootBytes = x3dh.root;
      // The DH keypair IS the X3DH ephemeral — the receiver needs
      // its public key in the wire to compute DH2..DH4.
      dhPriv = x3dh.ekPriv;
      dhPub = x3dh.ekPub;
      x3dhSpkPub = x3dh.spkPub;
      x3dhSpkId = x3dh.spkId;
      x3dhOpkId = x3dh.opkId;
    } else {
      rootBytes = await _hkdf.deriveKey(
        secretKey: staticKey,
        info: utf8.encode(_ratchetRootInfo),
      ).then((k) => k.extractBytes());
      final dh = await _x25519.newKeyPair();
      dhPriv = await dh.extractPrivateKeyBytes();
      dhPub = (await dh.extractPublicKey()).bytes;
    }
    final state = _RatchetState(
      rootKey: rootBytes,
      myDhPriv: dhPriv,
      myDhPub: dhPub,
      x3dhSpkPub: x3dhSpkPub,
      x3dhSpkId: x3dhSpkId,
      x3dhOpkId: x3dhOpkId,
    );
    _ratchetStates[peer] = state;
    await _saveRatchetState(peer, state);
    return state;
  }

  Future<void> _saveRatchetState(String peer, _RatchetState state) async {
    _ratchetStates[peer] = state;
    try {
      await _secureStorage.write(
        key: '$_ratchetStorePrefix$peer',
        value: state.toJson(),
      );
    } catch (e) {
      debugPrint('Tabut E2EE: ratchet state save failed for $peer: $e');
    }
  }

  /// Root-chain KDF (Signal's construction): HKDF-64 with the old
  /// root key as salt and the DH output as input — the first 32
  /// bytes are the new root key, the last 32 the new chain key.
  Future<(List<int>, List<int>)> _kdfRoot(
    List<int> oldRoot,
    SecretKey dhShared,
  ) async {
    final out = await _hkdf64.deriveKey(
      secretKey: dhShared,
      nonce: oldRoot,
      info: utf8.encode(_ratchetPairInfo),
    );
    final bytes = await out.extractBytes();
    return (bytes.sublist(0, 32), bytes.sublist(32, 64));
  }

  /// Chain step (Signal's construction): HMAC with 0x01 gives
  /// the message key, HMAC with 0x02 the next chain key.
  Future<(List<int>, List<int>)> _chainStep(List<int> chainKey) async {
    final key = SecretKey(chainKey);
    final msg = await _hmac.calculateMac(
      const [0x01],
      secretKey: key,
    );
    final next = await _hmac.calculateMac(
      const [0x02],
      secretKey: key,
    );
    return (msg.bytes, next.bytes);
  }

  /// One sending step: ratchet the DH key when the peer sent a
  /// new DH public key (or on the very first message, when the
  /// peer's STATIC public key is the DH partner), then derive
  /// this message's key from the sending chain. Returns the
  /// message key, the counter, and the X3DH prekey ids (0, 0
  /// unless this message is the session's first one, rooted in
  /// X3DH — the wire must then be v3 so the receiver can
  /// re-derive the root).
  Future<(SecretKey, int, int, int)> _ratchetSendStep(
    _RatchetState state,
    SimplePublicKey peerStaticPub,
  ) async {
    var x3dhSpkId = 0;
    var x3dhOpkId = 0;
    if (state.needsRatchet || state.sendChain == null) {
      if (state.x3dhSpkPub != null) {
        // X3DH first step (v2.4.0): the DH key is the X3DH
        // ephemeral (already the state's DH key — the receiver
        // needs ITS public key in the wire to compute DH2..DH4),
        // and the partner is the peer's SIGNED prekey (the
        // receiver's DH3 partner). After this step the session is
        // an ordinary ratchet.
        final shared = await _x25519.sharedSecretKey(
          keyPair: SimpleKeyPairData(
            state.myDhPriv,
            publicKey: SimplePublicKey(
              state.myDhPub,
              type: KeyPairType.x25519,
            ),
            type: KeyPairType.x25519,
          ),
          remotePublicKey: SimplePublicKey(
            state.x3dhSpkPub!,
            type: KeyPairType.x25519,
          ),
        );
        final pair = await _kdfRoot(state.rootKey, shared);
        state.rootKey = pair.$1;
        state.sendChain = pair.$2;
        state.sendCounter = 0;
        state.needsRatchet = false;
        x3dhSpkId = state.x3dhSpkId;
        x3dhOpkId = state.x3dhOpkId;
        state.x3dhSpkPub = null;
        state.x3dhSpkId = 0;
        state.x3dhOpkId = 0;
      } else {
        final partner = state.peerDhPub != null
            ? SimplePublicKey(state.peerDhPub!, type: KeyPairType.x25519)
            : peerStaticPub;
        final fresh = await _x25519.newKeyPair();
        final freshPriv = await fresh.extractPrivateKeyBytes();
        final shared = await _x25519.sharedSecretKey(
          keyPair: SimpleKeyPairData(
            freshPriv,
            publicKey: await fresh.extractPublicKey(),
            type: KeyPairType.x25519,
          ),
          remotePublicKey: partner,
        );
        final pair = await _kdfRoot(state.rootKey, shared);
        state.rootKey = pair.$1;
        state.sendChain = pair.$2;
        state.sendCounter = 0;
        state.needsRatchet = false;
        state.myDhPriv = freshPriv;
        state.myDhPub = (await fresh.extractPublicKey()).bytes;
      }
    }
    final step = await _chainStep(state.sendChain!);
    state.sendChain = step.$2;
    final counter = state.sendCounter;
    state.sendCounter++;
    return (SecretKey(step.$1), counter, x3dhSpkId, x3dhOpkId);
  }

  /// One receiving step: parse the v2/v3 wire, ratchet when the
  /// sender's DH key is new (previous chain kept for late
  /// messages), find this message's key (skipped keys cover
  /// out-of-order delivery), decrypt, persist the state.
  Future<String> _ratchetDecrypt(String peer, String wire) async {
    final isV3 = wire.startsWith(wirePrefixV3);
    final prefix = isV3 ? wirePrefixV3 : wirePrefixV2;
    final parts = wire.substring(prefix.length).split('.');
    if (parts.length != (isV3 ? 7 : 5)) {
      throw FormatException(
        isV3 ? 'e2ee3: bad envelope' : 'e2ee2: bad envelope',
      );
    }
    final spkId = isV3 ? int.tryParse(parts[0]) : null;
    final opkId = isV3 ? int.tryParse(parts[1]) : null;
    if (isV3 &&
        (spkId == null || spkId <= 0 || opkId == null || opkId < 0)) {
      throw const FormatException('e2ee3: bad prekey ids');
    }
    final senderDhPub = base64Url.decode(isV3 ? parts[2] : parts[0]);
    final counter = int.tryParse(isV3 ? parts[3] : parts[1]);
    if (counter == null || counter < 0) {
      throw FormatException(
        isV3 ? 'e2ee3: bad counter' : 'e2ee2: bad counter',
      );
    }
    if (!await ensureOwnKey()) {
      throw const FormatException('e2ee: no own key');
    }
    final peerKey = await peerPublicKey(peer);
    if (peerKey == null) {
      throw const FormatException('e2ee: no sender key');
    }
    final staticKey = await _sharedKey(peer, peerKey);
    if (staticKey == null) {
      throw const FormatException('e2ee: no shared key');
    }
    // X3DH first message (v2.4.0): re-derive the session root from
    // MY private halves + the sender's keys, BEFORE the lock — the
    // DH step inside the lock then uses this root (not the stored
    // one). The one-time key is deleted only after a successful
    // decrypt below, so a failed message does not burn it.
    List<int>? x3dhRoot;
    List<int>? x3dhDh3;
    if (isV3) {
      final (sk, dh3) = await _x3dhReceiverSecret(
        senderIdentityB64: peerKey,
        senderDhPub: senderDhPub,
        spkId: spkId!,
        opkId: opkId!,
      );
      x3dhRoot = await _hkdf
          .deriveKey(secretKey: SecretKey(sk), info: utf8.encode(_ratchetRootInfo))
          .then((k) => k.extractBytes());
      x3dhDh3 = dh3;
    }
    return _withPeerLock(peer, () async {
      final state = await _ratchetState(
        peer,
        staticKey,
        peerKeyB64: peerKey,
      );
      // Which receiving chain? Current DH key, previous DH key
      // (late message from the old step), or a brand-new one.
      var chain = state.recvChain;
      var chainCounter = state.recvCounter;
      var skipped = state.skipped;
      var isPrev = false;
      if (state.peerDhPub != null &&
          _bytesEqual(senderDhPub, state.peerDhPub!)) {
        // Current chain — nothing to ratchet.
      } else if (state.prevRecvDhPub != null &&
          _bytesEqual(senderDhPub, state.prevRecvDhPub!)) {
        chain = state.prevRecvChain;
        chainCounter = state.prevRecvCounter;
        skipped = state.prevSkipped;
        isPrev = true;
      } else {
        // New DH key from the sender — ratchet. The DH partner
        // is my last-sent ephemeral key when I have sent before,
        // else my STATIC private key (the sender used my static
        // public key for their very first message).
        if (state.recvChain != null) {
          state.prevRecvChain = state.recvChain;
          state.prevRecvCounter = state.recvCounter;
          state.prevRecvDhPub = state.peerDhPub;
          state.prevSkipped = state.skipped;
        }
        List<int> newRoot;
        List<int> newChain;
        if (isV3 && x3dhRoot != null && x3dhDh3 != null) {
          // X3DH first message (v2.4.0): the session RE-ROOTS in
          // the prekey secret, and the first chain's DH input is
          // DH3 (my signed prekey x sender's ephemeral) — the
          // same value the sender used for their first sending
          // chain. The old session's chains are kept as the
          // previous chain above, so late messages from it still
          // decrypt — this also heals a sender reinstall (a v3
          // message starts a fresh session even when a state
          // already exists).
          final pair = await _kdfRoot(x3dhRoot, SecretKey(x3dhDh3));
          newRoot = pair.$1;
          newChain = pair.$2;
        } else {
          final partnerPriv = state.sendChain == null
              ? _ownKeyPair!
              : SimpleKeyPairData(
                  state.myDhPriv,
                  publicKey: SimplePublicKey(
                    state.myDhPub,
                    type: KeyPairType.x25519,
                  ),
                  type: KeyPairType.x25519,
                );
          final shared = await _x25519.sharedSecretKey(
            keyPair: partnerPriv,
            remotePublicKey: SimplePublicKey(
              senderDhPub,
              type: KeyPairType.x25519,
            ),
          );
          final pair = await _kdfRoot(state.rootKey, shared);
          newRoot = pair.$1;
          newChain = pair.$2;
        }
        state.rootKey = newRoot;
        state.recvChain = newChain;
        state.recvCounter = 0;
        state.skipped = {};
        state.peerDhPub = senderDhPub;
        state.needsRatchet = true;
        chain = state.recvChain;
        chainCounter = 0;
        skipped = state.skipped;
      }
      if (chain == null) {
        throw const FormatException('e2ee2: no receiving chain');
      }
      // Find this message's key: a skipped key (already seen
      // out of order), the current counter, or derive-and-store
      // skipped keys up to it.
      List<int> msgKey;
      if (counter < chainCounter) {
        final saved = skipped.remove(counter);
        if (saved == null) {
          throw const FormatException('e2ee2: key already used or too old');
        }
        msgKey = saved;
      } else {
        var working = chain;
        var workingCounter = chainCounter;
        while (workingCounter < counter) {
          if (skipped.length >= _maxSkippedKeys) {
            throw const FormatException('e2ee2: too many skipped messages');
          }
          final step = await _chainStep(working);
          skipped[workingCounter] = step.$1;
          working = step.$2;
          workingCounter++;
        }
        final step = await _chainStep(working);
        msgKey = step.$1;
        if (isPrev) {
          state.prevRecvChain = step.$2;
          state.prevRecvCounter = counter + 1;
        } else {
          state.recvChain = step.$2;
          state.recvCounter = counter + 1;
        }
      }
      final (nonceB64, ctB64, macB64) = isV3
          ? (parts[4], parts[5], parts[6])
          : (parts[2], parts[3], parts[4]);
      final box = SecretBox(
        base64Url.decode(ctB64),
        nonce: base64Url.decode(nonceB64),
        mac: Mac(base64Url.decode(macB64)),
      );
      final clear = await _aesGcm.decrypt(
        box,
        secretKey: SecretKey(msgKey),
      );
      await _saveRatchetState(peer, state);
      if (isV3 && opkId != null && opkId != 0) {
        // The one-time prekey is spent — delete it so it can never
        // be reused, and top the pool back up.
        unawaited(_consumeOwnOneTimePrekey(opkId));
      }
      return utf8.decode(clear);
    });
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Decrypt a wire string from [senderUsername]. Returns the
  /// plaintext, or null when the string is not an E2EE envelope.
  /// Throws when the envelope IS E2EE but cannot be decrypted
  /// (wrong key, tampered, sender key missing) — the caller shows
  /// "couldn't decrypt" instead of the ciphertext.
  Future<String?> decryptText(String senderUsername, String wire) =>
      _decryptString(senderUsername, wire);

  // ---------------------------------------------------------------
  // Group E2EE (v2.1.0) — per-member encryption, no shared group
  // key, no server change.
  //
  // The sender encrypts the text (and the reply quote / media key)
  // ONCE PER MEMBER with that member's 1-1 shared key, and packs
  // the results into one map:
  //   `e2eeg1.<base64url JSON {username: {"t": wire, "r"?: wire,
  //   "m"?: wire}}>`
  // The server fans that one map to every member (same envelope,
  // opaque to the server); each member takes its own entry and
  // decrypts it with the normal 1-1 path. A member without a key
  // (old app version) gets no entry and sees "couldn't decrypt".
  // Removing a member just stops encrypting for them — future
  // messages are unreadable to them with no key rotation needed.
  // ---------------------------------------------------------------

  /// Wire prefix for a group envelope map.
  static const String groupWirePrefix = 'e2eeg1.';
  static bool isGroupEncrypted(String text) =>
      text.startsWith(groupWirePrefix);

  /// Synchronous readiness check for a group send: my keypair is
  /// loaded, my public key is on the server, and at least one
  /// member's public key is cached. The async build encrypts
  /// exactly for the cached members.
  bool isGroupReady(List<String> memberUsernames) {
    if (!_ownKeyReady || _ownKeyPair == null || !_pubkeyUploaded) {
      return false;
    }
    return memberUsernames.any(
      (u) => _peerKeys.containsKey(u.toLowerCase()),
    );
  }

  /// Warm every member's public key in the background — call when
  /// a group chat opens, so the first message can already be
  /// encrypted for everyone.
  void warmGroupKeys(List<String> memberUsernames) {
    for (final u in memberUsernames) {
      warmPeerKey(u);
    }
  }

  /// Build the group envelope map for [memberUsernames] (the sender
  /// is excluded by the caller). Returns the wire string + how many
  /// members got an entry, or null when NOBODY could be encrypted
  /// (no keys yet / offline) — the caller then sends plaintext.
  /// [mediaKeyMaterial] is the per-file media key (see below); when
  /// present it is encrypted per member into each entry's "m".
  Future<({String map, int encryptedCount})?> encryptGroupEnvelope(
    List<String> memberUsernames,
    String text, {
    String? replyTo,
    String? mediaKeyMaterial,
  }) async {
    final entries = <String, Map<String, String>>{};
    for (final raw in memberUsernames) {
      final member = raw.toLowerCase();
      if (member.isEmpty) continue;
      final wireText = text.isEmpty
          ? null
          : await _encryptString(member, text);
      if (wireText == null && text.isNotEmpty) continue;
      final entry = <String, String>{};
      if (wireText != null) entry['t'] = wireText;
      if (replyTo != null && replyTo.isNotEmpty) {
        final wireReply = await _encryptString(member, replyTo);
        if (wireReply != null) entry['r'] = wireReply;
      }
      if (mediaKeyMaterial != null && mediaKeyMaterial.isNotEmpty) {
        final wireMedia = await _encryptString(member, mediaKeyMaterial);
        if (wireMedia != null) entry['m'] = wireMedia;
      }
      if (entry.isNotEmpty) entries[member] = entry;
    }
    if (entries.isEmpty) return null;
    final json = jsonEncode(entries);
    return (
      map: groupWirePrefix + base64Url.encode(utf8.encode(json)),
      encryptedCount: entries.length,
    );
  }

  /// Decrypt my entry of a group envelope map. [myUsername] picks
  /// my entry out of the map; [senderUsername] supplies the public
  /// key (the entry was encrypted with my public key + the sender's
  /// private key — the same 1-1 shared secret). Returns the text,
  /// reply quote and media-key material (any of them null when the
  /// entry did not carry it). Returns null when [wire] is not a
  /// group envelope. Throws when the envelope IS for me but cannot
  /// be decrypted (my entry missing, wrong key, tampered).
  Future<({String text, String? replyTo, String? mediaKeyMaterial})?>
  decryptGroupEnvelope({
    required String myUsername,
    required String senderUsername,
    required String wire,
  }) async {
    if (!isGroupEncrypted(wire)) return null;
    final me = myUsername.toLowerCase();
    final sender = senderUsername.toLowerCase();
    if (me.isEmpty) throw const FormatException('e2ee group: no self');
    if (sender.isEmpty) {
      throw const FormatException('e2ee group: no sender');
    }
    Map<String, dynamic> map;
    try {
      final json = utf8.decode(
        base64Url.decode(wire.substring(groupWirePrefix.length)),
      );
      map = jsonDecode(json) as Map<String, dynamic>;
    } catch (_) {
      throw const FormatException('e2ee group: bad map');
    }
    final entry = map[me];
    if (entry is! Map) {
      throw const FormatException('e2ee group: no entry for me');
    }
    final wireText = entry['t'] as String?;
    String text;
    if (wireText == null || wireText.isEmpty) {
      // Media-only message (uncaptioned photo/video/voice): the
      // entry carries only the media key ("m"), no text.
      text = '';
    } else {
      final clear = await _decryptString(sender, wireText);
      if (clear == null) {
        throw const FormatException('e2ee group: bad text');
      }
      text = clear;
    }
    String? replyTo;
    final wireReply = entry['r'] as String?;
    if (wireReply != null && wireReply.isNotEmpty) {
      try {
        replyTo = await _decryptString(sender, wireReply);
      } catch (_) {
        replyTo = null;
      }
    }
    String? mediaKeyMaterial;
    final wireMedia = entry['m'] as String?;
    if (wireMedia != null && wireMedia.isNotEmpty) {
      try {
        mediaKeyMaterial = await _decryptString(sender, wireMedia);
      } catch (_) {
        mediaKeyMaterial = null;
      }
    }
    return (text: text, replyTo: replyTo, mediaKeyMaterial: mediaKeyMaterial);
  }

  // ---------------------------------------------------------------
  // Media E2EE (v2.1.0) — per-file AES-256-GCM key.
  //
  // The file bytes are encrypted BEFORE upload with a fresh random
  // 32-byte key + 12-byte nonce (the "media key material"). The
  // server stores ciphertext only. The material itself travels
  // inside the E2EE envelope — 1-1 as the envelope's `media_key`
  // field, group as each map entry's "m" — encrypted with the
  // same per-peer / per-member shared key as the text. The stored
  // file is `nonce || ciphertext || mac` (12 + N + 16 bytes), so
  // the file carries its own nonce and the key is the only secret.
  // The local file (sender + receiver after download) is plaintext
  // — the phone's own storage is trusted, the server is not.
  // ---------------------------------------------------------------

  /// Fresh media key material: base64url JSON
  /// `{"k": "<base64 32-byte key>", "n": "<base64 12-byte nonce>"}`.
  static Future<String> generateMediaKeyMaterial() async {
    final random = _secureRandom;
    final key = List<int>.generate(32, (_) => random.nextInt(256));
    final nonce = List<int>.generate(12, (_) => random.nextInt(256));
    return base64Url.encode(
      utf8.encode(
        jsonEncode({
          'k': base64Encode(key),
          'n': base64Encode(nonce),
        }),
      ),
    );
  }

  /// Encrypt file bytes with [material] (see above). Returns
  /// `nonce || ciphertext || mac`.
  static Future<List<int>> encryptMediaBytes(
    List<int> bytes,
    String material,
  ) async {
    final parsed = _parseMediaKeyMaterial(material);
    final box = await _aesGcm.encrypt(
      bytes,
      secretKey: SecretKey(parsed.$1),
      nonce: parsed.$2,
    );
    return [...box.nonce, ...box.cipherText, ...box.mac.bytes];
  }

  /// Decrypt file bytes with [material]. Throws on tamper / wrong key.
  static Future<List<int>> decryptMediaBytes(
    List<int> bytes,
    String material,
  ) async {
    if (bytes.length < 12 + 16) {
      throw const FormatException('e2ee media: file too short');
    }
    final parsed = _parseMediaKeyMaterial(material);
    final box = SecretBox(
      bytes.sublist(12, bytes.length - 16),
      nonce: bytes.sublist(0, 12),
      mac: Mac(bytes.sublist(bytes.length - 16)),
    );
    return _aesGcm.decrypt(box, secretKey: SecretKey(parsed.$1));
  }

  static (List<int>, List<int>) _parseMediaKeyMaterial(String material) {
    final json = jsonDecode(utf8.decode(base64Url.decode(material)));
    if (json is! Map) throw const FormatException('e2ee media: bad key');
    final key = base64Decode(json['k'] as String? ?? '');
    final nonce = base64Decode(json['n'] as String? ?? '');
    if (key.length != 32 || nonce.length != 12) {
      throw const FormatException('e2ee media: bad key length');
    }
    return (key, nonce);
  }

  /// Encrypt the media key material for one 1-1 peer (the envelope's
  /// `media_key` field). Null when E2EE is unavailable — the caller
  /// then uploads the file as plaintext instead.
  Future<String?> encryptMediaKeyFor(
    String peerUsername,
    String material,
  ) async {
    final peer = peerUsername.toLowerCase();
    if (peer.isEmpty || material.isEmpty) return null;
    return _encryptString(peer, material);
  }

  /// Decrypt the envelope's `media_key` field from [senderUsername].
  /// Throws when it cannot be decrypted.
  Future<String> decryptMediaKeyFrom(
    String senderUsername,
    String wire,
  ) async {
    final clear = await _decryptString(senderUsername, wire);
    if (clear == null) throw const FormatException('e2ee media: bad key');
    return clear;
  }

  // ---------------------------------------------------------------
  // Photo E2EE (v2.3.0) — profile + group photos.
  //
  // The photo BYTES are encrypted with a photo key and the server
  // stores ciphertext only (server 1.1.6 accepts the opaque
  // `application/octet-stream` upload with the "TPE1" magic — the
  // old JPEG/PNG/WebP validation would 400 it). The phone's own
  // storage keeps the PLAINTEXT photo (like chat media) — the
  // server is not trusted, the phone is.
  //
  // * PROFILE photo: ONE long-lived key per owner (secure storage).
  //   The photo is public to Tabut users (as before — anyone could
  //   fetch the URL), so the key goes to ANYONE who asks, through
  //   an E2EE 1-1 frame (PhotoKeyService) — the server never sees
  //   it. A photo change re-uses the same key, so viewers never
  //   have to re-fetch.
  // * GROUP photo: a FRESH key per photo change (whoever changes
  //   the photo generates it). The changer pushes it 1-1 to every
  //   current member (PhotoKeyService); a member who joins later
  //   gets it from the adder, or requests it from members. An
  //   ex-member keeps the OLD key — it only opens the OLD photo.
  //
  // Honest limits: the server still sees THAT a photo exists, its
  // size, and when it changes. Anyone who ever held a key keeps
  // it (a profile key is long-lived by design). Photos uploaded
  // before 2.3.0 stay plaintext on the server until re-uploaded.
  // ---------------------------------------------------------------

  /// Magic header of an encrypted photo file: "TPE1" + nonce(12)
  /// + ciphertext + mac(16). Same layout as media files, plus the
  /// magic so a downloader can tell ciphertext from a JPEG.
  static const List<int> photoMagic = [0x54, 0x50, 0x45, 0x31]; // "TPE1"

  static const _ownProfileKeyStorageKey = 'e2ee_profile_key_v1';
  static const _peerProfileKeyPrefix = 'e2ee_profile_key_v1_';
  static const _groupPhotoKeyPrefix = 'e2ee_group_photo_key_v1_';

  static bool isEncryptedPhoto(List<int> bytes) {
    if (bytes.length < photoMagic.length) return false;
    for (var i = 0; i < photoMagic.length; i++) {
      if (bytes[i] != photoMagic[i]) return false;
    }
    return true;
  }

  /// Image extension from the magic bytes of a PLAINTEXT photo
  /// (after decryption), for saving the local file with the right
  /// name. Null when the bytes are not a JPEG/PNG/WebP.
  static String? imageExtForBytes(List<int> bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'jpg';
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'webp';
    }
    return null;
  }

  /// Encrypt photo bytes with a 32-byte [keyB64] (base64url).
  /// Returns `TPE1 || nonce || ciphertext || mac`.
  static Future<List<int>> encryptPhotoBytes(
    List<int> bytes,
    String keyB64,
  ) async {
    final key = base64Url.decode(keyB64);
    if (key.length != 32) {
      throw const FormatException('e2ee photo: bad key length');
    }
    final box = await _aesGcm.encrypt(bytes, secretKey: SecretKey(key));
    return [...photoMagic, ...box.nonce, ...box.cipherText, ...box.mac.bytes];
  }

  /// Decrypt photo bytes with a 32-byte [keyB64] (base64url).
  /// Throws when the bytes are not an encrypted photo, the key is
  /// wrong, or the bytes were tampered with.
  static Future<List<int>> decryptPhotoBytes(
    List<int> bytes,
    String keyB64,
  ) async {
    if (!isEncryptedPhoto(bytes) || bytes.length < 4 + 12 + 16) {
      throw const FormatException('e2ee photo: not an encrypted photo');
    }
    final key = base64Url.decode(keyB64);
    if (key.length != 32) {
      throw const FormatException('e2ee photo: bad key length');
    }
    final body = bytes.sublist(4);
    final box = SecretBox(
      body.sublist(12, body.length - 16),
      nonce: body.sublist(0, 12),
      mac: Mac(body.sublist(body.length - 16)),
    );
    return _aesGcm.decrypt(box, secretKey: SecretKey(key));
  }

  /// My long-lived profile photo key — generated once and kept in
  /// secure storage (like the identity key). A photo change never
  /// rotates it (viewers keep working); it only changes if I
  /// delete it (a future "rotate" action, not in v1).
  Future<String> ownProfileKey() async {
    final stored = await _secureStorage.read(key: _ownProfileKeyStorageKey);
    if (stored != null) {
      try {
        if (base64Url.decode(stored).length == 32) return stored;
      } catch (_) {}
    }
    final key = base64Url.encode(
      List<int>.generate(32, (_) => _secureRandom.nextInt(256)),
    );
    await _secureStorage.write(key: _ownProfileKeyStorageKey, value: key);
    return key;
  }

  /// The profile key for [username] — my own key when it is me,
  /// else the key a peer sent me (null when never received).
  Future<String?> profileKeyFor(String username) async {
    final peer = username.toLowerCase();
    if (peer.isEmpty) return null;
    if (peer == (AuthService.instance.username ?? '').toLowerCase()) {
      return ownProfileKey();
    }
    try {
      final stored = await _secureStorage.read(
        key: '$_peerProfileKeyPrefix$peer',
      );
      if (stored != null && base64Url.decode(stored).length == 32) {
        return stored;
      }
    } catch (_) {}
    return null;
  }

  Future<void> storeProfileKey(String username, String keyB64) async {
    final peer = username.toLowerCase();
    if (peer.isEmpty) return;
    try {
      if (base64Url.decode(keyB64).length != 32) return;
    } catch (_) {
      return;
    }
    await _secureStorage.write(
      key: '$_peerProfileKeyPrefix$peer',
      value: keyB64,
    );
  }

  /// The group photo key for [groupId] (null when never received
  /// or not a member). Fresh per photo change — see the section
  /// header.
  Future<String?> groupPhotoKeyFor(String groupId) async {
    if (groupId.isEmpty) return null;
    try {
      final stored = await _secureStorage.read(
        key: '$_groupPhotoKeyPrefix$groupId',
      );
      if (stored != null && base64Url.decode(stored).length == 32) {
        return stored;
      }
    } catch (_) {}
    return null;
  }

  Future<void> storeGroupPhotoKey(String groupId, String keyB64) async {
    if (groupId.isEmpty) return;
    try {
      if (base64Url.decode(keyB64).length != 32) return;
    } catch (_) {
      return;
    }
    await _secureStorage.write(
      key: '$_groupPhotoKeyPrefix$groupId',
      value: keyB64,
    );
  }

  /// A fresh random 32-byte photo key (base64url) — for a group
  /// photo change, where every photo gets its own key.
  static String newPhotoKey() => base64Url.encode(
        List<int>.generate(32, (_) => _secureRandom.nextInt(256)),
      );

  /// Wrap a photo key for one 1-1 peer with the ratchet — the
  /// signal channel is PLAINTEXT, so the raw key must never ride
  /// it directly. Returns the e2ee2 wire string, or null when
  /// E2EE is unavailable for the peer.
  Future<String?> wrapPhotoKey(String peerUsername, String keyB64) async {
    final peer = peerUsername.toLowerCase();
    if (peer.isEmpty || keyB64.isEmpty) return null;
    return _encryptString(peer, keyB64);
  }

  /// Unwrap a photo key from [senderUsername]. Throws when it
  /// cannot be decrypted.
  Future<String> unwrapPhotoKey(String senderUsername, String wire) async {
    final clear = await _decryptString(senderUsername, wire);
    if (clear == null || clear.isEmpty) {
      throw const FormatException('e2ee photo: bad key');
    }
    return clear;
  }

  Future<String> _decryptWithCurrentKey(String peer, String wire) async {
    final parts = wire.substring(wirePrefix.length).split('.');
    if (parts.length != 3) throw const FormatException('e2ee: bad envelope');
    final peerKey = await peerPublicKey(peer);
    if (peerKey == null) throw const FormatException('e2ee: no sender key');
    final aesKey = await _sharedKey(peer, peerKey);
    if (aesKey == null) throw const FormatException('e2ee: no shared key');
    final box = SecretBox(
      base64Url.decode(parts[1]),
      nonce: base64Url.decode(parts[0]),
      mac: Mac(base64Url.decode(parts[2])),
    );
    final clear = await _aesGcm.decrypt(box, secretKey: aesKey);
    return utf8.decode(clear);
  }
}

class _PeerKey {
  const _PeerKey(this.key, this.fetchedAtMs);
  final String key;
  final int fetchedAtMs;
}

/// One peer's Double Ratchet state (v2.2.0). All byte fields are
/// 32-byte keys; the JSON form stores them base64. The DH private
/// key is the ephemeral seed — deleting it (on the next ratchet
/// step) is what makes old message keys unrecoverable.
class _RatchetState {
  _RatchetState({
    required this.rootKey,
    required this.myDhPriv,
    required this.myDhPub,
    this.sendChain,
    this.recvChain,
    this.sendCounter = 0,
    this.recvCounter = 0,
    this.peerDhPub,
    this.needsRatchet = false,
    Map<int, List<int>>? skipped,
    this.prevRecvChain,
    this.prevRecvCounter = 0,
    this.prevRecvDhPub,
    Map<int, List<int>>? prevSkipped,
    this.x3dhSpkPub,
    this.x3dhSpkId = 0,
    this.x3dhOpkId = 0,
  })  : skipped = skipped ?? {},
        prevSkipped = prevSkipped ?? {};

  List<int> rootKey;
  List<int>? sendChain;
  List<int>? recvChain;
  int sendCounter;
  int recvCounter;
  List<int> myDhPriv;
  List<int> myDhPub;
  List<int>? peerDhPub;
  bool needsRatchet;
  Map<int, List<int>> skipped;
  List<int>? prevRecvChain;
  int prevRecvCounter;
  List<int>? prevRecvDhPub;
  Map<int, List<int>> prevSkipped;

  /// Pending X3DH first step (v2.4.0): the signed prekey public
  /// key (the first step's DH partner) + the ids the first
  /// message's wire must carry. Set only on a fresh state that
  /// was rooted in X3DH; cleared by the first send step.
  List<int>? x3dhSpkPub;
  int x3dhSpkId;
  int x3dhOpkId;

  String get myDhPubB64 => base64Url.encode(myDhPub);

  String toJson() => jsonEncode({
        'root': base64Encode(rootKey),
        'sendChain': sendChain == null ? null : base64Encode(sendChain!),
        'recvChain': recvChain == null ? null : base64Encode(recvChain!),
        'sendCounter': sendCounter,
        'recvCounter': recvCounter,
        'myDhPriv': base64Encode(myDhPriv),
        'myDhPub': base64Encode(myDhPub),
        'peerDhPub': peerDhPub == null ? null : base64Encode(peerDhPub!),
        'needsRatchet': needsRatchet,
        'skipped': {
          for (final e in skipped.entries) '${e.key}': base64Encode(e.value),
        },
        'prevRecvChain':
            prevRecvChain == null ? null : base64Encode(prevRecvChain!),
        'prevRecvCounter': prevRecvCounter,
        'prevRecvDhPub':
            prevRecvDhPub == null ? null : base64Encode(prevRecvDhPub!),
        'prevSkipped': {
          for (final e in prevSkipped.entries)
            '${e.key}': base64Encode(e.value),
        },
        'x3dhSpkPub':
            x3dhSpkPub == null ? null : base64Encode(x3dhSpkPub!),
        'x3dhSpkId': x3dhSpkId,
        'x3dhOpkId': x3dhOpkId,
      });

  factory _RatchetState.fromJson(String raw) {
    final j = jsonDecode(raw) as Map<String, dynamic>;
    Map<int, List<int>> readSkipped(dynamic v) {
      final out = <int, List<int>>{};
      if (v is Map) {
        for (final e in v.entries) {
          final k = int.tryParse(e.key.toString());
          if (k != null && e.value is String) {
            out[k] = base64Decode(e.value as String);
          }
        }
      }
      return out;
    }

    List<int>? readB64(dynamic v) => v is String ? base64Decode(v) : null;
    return _RatchetState(
      rootKey: base64Decode(j['root'] as String),
      myDhPriv: base64Decode(j['myDhPriv'] as String),
      myDhPub: base64Decode(j['myDhPub'] as String),
      sendChain: readB64(j['sendChain']),
      recvChain: readB64(j['recvChain']),
      sendCounter: (j['sendCounter'] as num?)?.toInt() ?? 0,
      recvCounter: (j['recvCounter'] as num?)?.toInt() ?? 0,
      peerDhPub: readB64(j['peerDhPub']),
      needsRatchet: j['needsRatchet'] as bool? ?? false,
      skipped: readSkipped(j['skipped']),
      prevRecvChain: readB64(j['prevRecvChain']),
      prevRecvCounter: (j['prevRecvCounter'] as num?)?.toInt() ?? 0,
      prevRecvDhPub: readB64(j['prevRecvDhPub']),
      prevSkipped: readSkipped(j['prevSkipped']),
      x3dhSpkPub: readB64(j['x3dhSpkPub']),
      x3dhSpkId: (j['x3dhSpkId'] as num?)?.toInt() ?? 0,
      x3dhOpkId: (j['x3dhOpkId'] as num?)?.toInt() ?? 0,
    );
  }
}
