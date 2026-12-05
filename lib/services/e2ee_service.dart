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
/// HONEST LIMITS (v1) — read before extending:
/// * 1-1 text only (kinds 'message' and 'edit', incl. captions and
///   reply quotes). Group messages are NOT encrypted (group key
///   distribution needs sender keys — a later phase). Media bytes
///   are NOT encrypted (the file still sits on the server); only
///   the caption text is.
/// * NO forward secrecy / no ratchet: one static keypair per phone,
///   one shared secret per peer. If a private key ever leaks, past
///   messages to that peer can be decrypted. Signal-grade per-message
///   ratcheting is a later phase.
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
  static bool isEncrypted(String text) => text.startsWith(wirePrefix);

  static const _privKeyStorageKey = 'e2ee_privkey_v1';
  static const _uploadedFlagKey = 'e2ee_pubkey_uploaded_v1';
  static const _peerKeysPrefsKey = 'e2ee_peer_keys_v1';
  static const _peerKeyMaxAge = Duration(hours: 24);

  static final _x25519 = X25519();
  static final _aesGcm = AesGcm.with256bits();
  static final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  static final _hkdfInfo = utf8.encode('tabut-e2ee-v1');
  static final _secureRandom = math.Random.secure();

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

  /// Load or generate my identity keypair; upload the public key
  /// when it has not been uploaded yet. Never throws — returns
  /// false when there is no usable keypair. Safe to call often:
  /// after the first run it is one flag check (+ one upload retry
  /// while the public key is not yet on the server).
  Future<bool> ensureOwnKey() async {
    if (_ownKeyReady && _ownKeyPair != null) {
      if (!_pubkeyUploaded) await _uploadOwnKey();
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
  /// per-peer AES key. Null when E2EE is unavailable for the peer.
  /// Used for message text, reply quotes and media keys alike.
  Future<String?> _encryptString(String peer, String plaintext) async {
    if (plaintext.isEmpty) return null;
    if (!await ensureOwnKey()) return null;
    // Without my public key on the server the peer cannot fetch
    // it to decrypt — encrypting now would only produce an
    // unreadable message.
    if (!_pubkeyUploaded) return null;
    final peerKey = await peerPublicKey(peer);
    if (peerKey == null) return null;
    final aesKey = await _sharedKey(peer, peerKey);
    if (aesKey == null) return null;
    try {
      final box = await _aesGcm.encrypt(
        utf8.encode(plaintext),
        secretKey: aesKey,
      );
      return _pack(box);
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

  String _pack(SecretBox box) =>
      '$wirePrefix${base64Url.encode(box.nonce)}.'
      '${base64Url.encode(box.cipherText)}.'
      '${base64Url.encode(box.mac.bytes)}';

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
