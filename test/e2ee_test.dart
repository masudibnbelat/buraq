// Location: test/e2ee_test.dart
// E2EE protocol test (v2.0.9) — validates the exact crypto the
// E2eeService uses (X25519 ECDH + HKDF-SHA256 + AES-256-GCM),
// including the wire format `e2ee1.<nonce>.<ct>.<mac>`.
// This runs the cryptography package itself, not the service
// (the service also needs secure storage + the server, which
// only a phone test can exercise).
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

const _hkdfInfo = 'tabut-e2ee-v1';
const _wirePrefix = 'e2ee1.';

Future<SecretKey> sharedAesKey(
  SimpleKeyPair mine,
  SimplePublicKey peer,
) async {
  final shared = await X25519().sharedSecretKey(
    keyPair: mine,
    remotePublicKey: peer,
  );
  return Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
    secretKey: shared,
    info: utf8.encode(_hkdfInfo),
  );
}

String pack(SecretBox box) =>
    '$_wirePrefix${base64Url.encode(box.nonce)}.'
    '${base64Url.encode(box.cipherText)}.'
    '${base64Url.encode(box.mac.bytes)}';

Future<String> unpackAndDecrypt(String wire, SecretKey key) async {
  final parts = wire.substring(_wirePrefix.length).split('.');
  final box = SecretBox(
    base64Url.decode(parts[1]),
    nonce: base64Url.decode(parts[0]),
    mac: Mac(base64Url.decode(parts[2])),
  );
  final clear = await AesGcm.with256bits().decrypt(box, secretKey: key);
  return utf8.decode(clear);
}

void main() {
  test('Alice and Bob derive the same AES key both ways', () async {
    final alice = await X25519().newKeyPair();
    final bob = await X25519().newKeyPair();
    final alicePub = await alice.extractPublicKey();
    final bobPub = await bob.extractPublicKey();

    final aliceKey = await sharedAesKey(alice, bobPub);
    final bobKey = await sharedAesKey(bob, alicePub);

    const plain = 'hello from Alice — E2EE test 123';
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(plain),
      secretKey: aliceKey,
    );
    final wire = pack(box);
    expect(wire.startsWith(_wirePrefix), isTrue);
    final back = await unpackAndDecrypt(wire, bobKey);
    expect(back, plain);
  });

  test('tampered ciphertext fails to decrypt', () async {
    final alice = await X25519().newKeyPair();
    final bob = await X25519().newKeyPair();
    final bobPub = await bob.extractPublicKey();
    final alicePub = await alice.extractPublicKey();
    final aliceKey = await sharedAesKey(alice, bobPub);
    final bobKey = await sharedAesKey(bob, alicePub);

    final box = await AesGcm.with256bits().encrypt(
      utf8.encode('secret'),
      secretKey: aliceKey,
    );
    final wire = pack(box);
    // Flip one character in the ciphertext segment.
    final parts = wire.split('.');
    final tamperedCt = parts[2].replaceFirst(RegExp('[A-Za-z0-9]'), 'A');
    final tampered = '${parts[0]}.${parts[1]}.$tamperedCt.${parts[3]}';
    expect(
      () async => unpackAndDecrypt(tampered, bobKey),
      throwsA(anything),
    );
  });

  test('a third peer cannot decrypt the message', () async {
    final alice = await X25519().newKeyPair();
    final bob = await X25519().newKeyPair();
    final eve = await X25519().newKeyPair();
    final bobPub = await bob.extractPublicKey();
    final alicePub = await alice.extractPublicKey();
    final aliceKey = await sharedAesKey(alice, bobPub);
    // Eve derives a key with Alice's public key — NOT the shared secret.
    final eveKey = await sharedAesKey(eve, alicePub);

    final box = await AesGcm.with256bits().encrypt(
      utf8.encode('for Bob only'),
      secretKey: aliceKey,
    );
    final wire = pack(box);
    expect(
      () async => unpackAndDecrypt(wire, eveKey),
      throwsA(anything),
    );
  });

  test('each message gets a fresh nonce (same plaintext differs)', () async {
    final alice = await X25519().newKeyPair();
    final bob = await X25519().newKeyPair();
    final bobPub = await bob.extractPublicKey();
    final key = await sharedAesKey(alice, bobPub);
    final aes = AesGcm.with256bits();
    final box1 = await aes.encrypt(utf8.encode('same text'), secretKey: key);
    final box2 = await aes.encrypt(utf8.encode('same text'), secretKey: key);
    expect(pack(box1), isNot(pack(box2)));
  });

  // ---------------------------------------------------------------
  // Group E2EE (v2.1.0) — per-member encryption, one map.
  // ---------------------------------------------------------------

  test('group map: each member decrypts only their own entry', () async {
    final alice = await X25519().newKeyPair();
    final bob = await X25519().newKeyPair();
    final carol = await X25519().newKeyPair();
    final alicePub = await alice.extractPublicKey();
    final bobPub = await bob.extractPublicKey();
    final carolPub = await carol.extractPublicKey();

    // Alice encrypts the same text once per member.
    const plain = 'hello group — E2EE test';
    final entries = <String, Map<String, String>>{};
    for (final entry in {'bob': bobPub, 'carol': carolPub}.entries) {
      final key = await sharedAesKey(alice, entry.value);
      final box = await AesGcm.with256bits().encrypt(
        utf8.encode(plain),
        secretKey: key,
      );
      entries[entry.key] = {'t': pack(box)};
    }
    final wire =
        'e2eeg1.${base64Url.encode(utf8.encode(jsonEncode(entries)))}';

    // Bob takes his entry, Carol takes hers.
    final map =
        jsonDecode(
              utf8.decode(base64Url.decode(wire.substring('e2eeg1.'.length))),
            )
            as Map<String, dynamic>;
    final bobKey = await sharedAesKey(bob, alicePub);
    final bobWire = (map['bob'] as Map<String, dynamic>)['t'] as String;
    expect(await unpackAndDecrypt(bobWire, bobKey), plain);
    final carolKey = await sharedAesKey(carol, alicePub);
    final carolWire = (map['carol'] as Map<String, dynamic>)['t'] as String;
    expect(await unpackAndDecrypt(carolWire, carolKey), plain);

    // Dave is not a member — there is no entry for him at all.
    expect(map.containsKey('dave'), isFalse);
    // And Bob's entry does not open with Carol's key.
    expect(
      () async => unpackAndDecrypt(bobWire, carolKey),
      throwsA(anything),
    );
  });

  test('group map carries the media key per member', () async {
    final alice = await X25519().newKeyPair();
    final bob = await X25519().newKeyPair();
    final alicePub = await alice.extractPublicKey();
    final bobPub = await bob.extractPublicKey();

    // The per-file media key material, encrypted for Bob inside
    // his map entry's "m" — exactly how the app sends it.
    const material = 'eyJrIjoia2V5IiwibiI6Im5vbmNlIn0';
    final aliceKey = await sharedAesKey(alice, bobPub);
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(material),
      secretKey: aliceKey,
    );
    final entries = {
      'bob': {'t': pack(box), 'm': pack(box)},
    };
    final wire =
        'e2eeg1.${base64Url.encode(utf8.encode(jsonEncode(entries)))}';
    final map =
        jsonDecode(
              utf8.decode(base64Url.decode(wire.substring('e2eeg1.'.length))),
            )
            as Map<String, dynamic>;
    final bobKey = await sharedAesKey(bob, alicePub);
    final wireMedia = (map['bob'] as Map<String, dynamic>)['m'] as String;
    expect(await unpackAndDecrypt(wireMedia, bobKey), material);
  });

  // ---------------------------------------------------------------
  // Media E2EE (v2.1.0) — per-file key, nonce || ct || mac.
  // ---------------------------------------------------------------

  test('media file round-trip: nonce || ciphertext || mac', () async {
    final aes = AesGcm.with256bits();
    final keyBytes = List<int>.generate(32, (i) => i * 7 % 256);
    final nonceBytes = List<int>.generate(12, (i) => i * 11 % 256);
    final key = SecretKey(keyBytes);
    final original = utf8.encode('fake photo bytes 1234567890' * 10);

    final box = await aes.encrypt(
      original,
      secretKey: key,
      nonce: nonceBytes,
    );
    final stored = [...box.nonce, ...box.cipherText, ...box.mac.bytes];
    expect(stored.length, original.length + 12 + 16);

    final read = SecretBox(
      stored.sublist(12, stored.length - 16),
      nonce: stored.sublist(0, 12),
      mac: Mac(stored.sublist(stored.length - 16)),
    );
    final back = await aes.decrypt(read, secretKey: key);
    expect(back, original);
  });

  test('tampered media file fails to decrypt', () async {
    final aes = AesGcm.with256bits();
    final key = SecretKey(List<int>.generate(32, (i) => i));
    final original = utf8.encode('fake video bytes');
    final box = await aes.encrypt(original, secretKey: key);
    final stored = [...box.nonce, ...box.cipherText, ...box.mac.bytes];
    // Flip one byte in the ciphertext body.
    stored[20] ^= 0xFF;
    final read = SecretBox(
      stored.sublist(12, stored.length - 16),
      nonce: stored.sublist(0, 12),
      mac: Mac(stored.sublist(stored.length - 16)),
    );
    expect(() async => aes.decrypt(read, secretKey: key), throwsA(anything));
  });

  // Ratchet tests (v2.2.0) — registered here so `flutter test`
  // runs them; the cases live in mainRatchetTests() below.
  mainRatchetTests();
}

// ---------------------------------------------------------------
// Ratchet (v2.2.0) — a test-side mirror of E2eeService's Double
// Ratchet (same KDF steps, same wire format). The service itself
// needs secure storage + the server, so the protocol is proven
// here and the glue is phone-tested.
// ---------------------------------------------------------------

/// One side of a ratchet conversation in the test.
class TestRatchet {
  TestRatchet(this.staticPair, this.peerStaticPub);

  final SimpleKeyPair staticPair;
  final SimplePublicKey peerStaticPub;

  List<int>? _root;
  List<int>? _sendChain;
  List<int>? _recvChain;
  int _sendCounter = 0;
  int _recvCounter = 0;
  SimpleKeyPair? _dh;
  List<int>? _peerDhPub;
  bool _needsRatchet = false;
  final Map<int, List<int>> _skipped = {};
  List<int>? _prevRecvChain;
  int _prevRecvCounter = 0;
  List<int>? _prevRecvDhPub;
  final Map<int, List<int>> _prevSkipped = {};

  /// The DH private key bytes this side has DISCARDED so far
  /// (replaced by a ratchet step) — the test uses them to prove
  /// an attacker without them cannot re-derive old keys.
  final List<List<int>> discardedDhPrivs = [];

  Future<void> _initRoot() async {
    if (_root != null) return;
    final shared = await X25519().sharedSecretKey(
      keyPair: staticPair,
      remotePublicKey: peerStaticPub,
    );
    final out = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: shared,
      info: utf8.encode('tabut-ratchet-root-v2'),
    );
    _root = await out.extractBytes();
    _dh ??= await X25519().newKeyPair();
  }

  Future<(List<int>, List<int>)> _kdfRoot(
    List<int> oldRoot,
    SecretKey dhShared,
  ) async {
    final out = await Hkdf(hmac: Hmac.sha256(), outputLength: 64).deriveKey(
      secretKey: dhShared,
      nonce: oldRoot,
      info: utf8.encode('tabut-ratchet-v2'),
    );
    final bytes = await out.extractBytes();
    return (bytes.sublist(0, 32), bytes.sublist(32, 64));
  }

  Future<(List<int>, List<int>)> _chainStep(List<int> chainKey) async {
    final key = SecretKey(chainKey);
    final msg = await Hmac.sha256().calculateMac(const [0x01], secretKey: key);
    final next = await Hmac.sha256().calculateMac(
      const [0x02],
      secretKey: key,
    );
    return (msg.bytes, next.bytes);
  }

  Future<String> encrypt(String plaintext) async {
    await _initRoot();
    if (_needsRatchet || _sendChain == null) {
      final partner = _peerDhPub != null
          ? SimplePublicKey(_peerDhPub!, type: KeyPairType.x25519)
          : peerStaticPub;
      final fresh = await X25519().newKeyPair();
      if (_dh != null) {
        discardedDhPrivs.add(await _dh!.extractPrivateKeyBytes());
      }
      final freshPriv = await fresh.extractPrivateKeyBytes();
      final shared = await X25519().sharedSecretKey(
        keyPair: SimpleKeyPairData(
          freshPriv,
          publicKey: await fresh.extractPublicKey(),
          type: KeyPairType.x25519,
        ),
        remotePublicKey: partner,
      );
      final pair = await _kdfRoot(_root!, shared);
      _root = pair.$1;
      _sendChain = pair.$2;
      _sendCounter = 0;
      _needsRatchet = false;
      _dh = fresh;
    }
    final step = await _chainStep(_sendChain!);
    _sendChain = step.$2;
    final counter = _sendCounter++;
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(plaintext),
      secretKey: SecretKey(step.$1),
    );
    final dhPub = base64Url.encode((await _dh!.extractPublicKey()).bytes);
    return 'e2ee2.$dhPub.$counter.'
        '${base64Url.encode(box.nonce)}.'
        '${base64Url.encode(box.cipherText)}.'
        '${base64Url.encode(box.mac.bytes)}';
  }

  Future<String> decrypt(String wire) async {
    await _initRoot();
    final parts = wire.substring('e2ee2.'.length).split('.');
    final senderDhPub = base64Url.decode(parts[0]);
    final counter = int.parse(parts[1]);
    List<int>? chain;
    var chainCounter = 0;
    var skipped = _skipped;
    var isPrev = false;
    bool eq(List<int>? a, List<int> b) {
      if (a == null || a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return false;
      }
      return true;
    }

    if (eq(_peerDhPub, senderDhPub)) {
      chain = _recvChain;
      chainCounter = _recvCounter;
    } else if (eq(_prevRecvDhPub, senderDhPub)) {
      chain = _prevRecvChain;
      chainCounter = _prevRecvCounter;
      skipped = _prevSkipped;
      isPrev = true;
    } else {
      if (_recvChain != null) {
        _prevRecvChain = _recvChain;
        _prevRecvCounter = _recvCounter;
        _prevRecvDhPub = _peerDhPub;
        _prevSkipped
          ..clear()
          ..addAll(_skipped);
      }
      final partnerPriv = _sendChain == null
          ? staticPair
          : SimpleKeyPairData(
              await _dh!.extractPrivateKeyBytes(),
              publicKey: await _dh!.extractPublicKey(),
              type: KeyPairType.x25519,
            );
      final shared = await X25519().sharedSecretKey(
        keyPair: partnerPriv,
        remotePublicKey: SimplePublicKey(
          senderDhPub,
          type: KeyPairType.x25519,
        ),
      );
      final pair = await _kdfRoot(_root!, shared);
      _root = pair.$1;
      _recvChain = pair.$2;
      _recvCounter = 0;
      _skipped.clear();
      _peerDhPub = senderDhPub;
      _needsRatchet = true;
      chain = _recvChain;
      chainCounter = 0;
      skipped = _skipped;
    }
    List<int> msgKey;
    if (counter < chainCounter) {
      final saved = skipped.remove(counter);
      if (saved == null) throw StateError('key already used or too old');
      msgKey = saved;
    } else {
      var working = chain!;
      var workingCounter = chainCounter;
      while (workingCounter < counter) {
        final step = await _chainStep(working);
        skipped[workingCounter] = step.$1;
        working = step.$2;
        workingCounter++;
      }
      final step = await _chainStep(working);
      msgKey = step.$1;
      if (isPrev) {
        _prevRecvChain = step.$2;
        _prevRecvCounter = counter + 1;
      } else {
        _recvChain = step.$2;
        _recvCounter = counter + 1;
      }
    }
    final box = SecretBox(
      base64Url.decode(parts[3]),
      nonce: base64Url.decode(parts[2]),
      mac: Mac(base64Url.decode(parts[4])),
    );
    final clear = await AesGcm.with256bits().decrypt(
      box,
      secretKey: SecretKey(msgKey),
    );
    return utf8.decode(clear);
  }
}

void mainRatchetTests() {
  test('ratchet: a full back-and-forth exchange decrypts', () async {
    final aliceKeys = await X25519().newKeyPair();
    final bobKeys = await X25519().newKeyPair();
    final alicePub = await aliceKeys.extractPublicKey();
    final bobPub = await bobKeys.extractPublicKey();
    final alice = TestRatchet(aliceKeys, bobPub);
    final bob = TestRatchet(bobKeys, alicePub);

    // Alice -> Bob x3, Bob -> Alice x3, Alice -> Bob x3.
    for (var i = 0; i < 3; i++) {
      final w = await alice.encrypt('alice $i');
      expect(await bob.decrypt(w), 'alice $i');
    }
    for (var i = 0; i < 3; i++) {
      final w = await bob.encrypt('bob $i');
      expect(await alice.decrypt(w), 'bob $i');
    }
    for (var i = 0; i < 3; i++) {
      final w = await alice.encrypt('alice again $i');
      expect(await bob.decrypt(w), 'alice again $i');
    }
  });

  test('ratchet: out-of-order delivery uses skipped keys', () async {
    final aliceKeys = await X25519().newKeyPair();
    final bobKeys = await X25519().newKeyPair();
    final alicePub = await aliceKeys.extractPublicKey();
    final bobPub = await bobKeys.extractPublicKey();
    final alice = TestRatchet(aliceKeys, bobPub);
    final bob = TestRatchet(bobKeys, alicePub);

    final w0 = await alice.encrypt('first');
    final w1 = await alice.encrypt('second');
    final w2 = await alice.encrypt('third');
    // #3 arrives first (skipped keys for #1 and #2 are stored),
    // then #1 (from the skipped key), then #2.
    expect(await bob.decrypt(w2), 'third');
    expect(await bob.decrypt(w0), 'first');
    expect(await bob.decrypt(w1), 'second');
  });

  test('ratchet: every message uses a different key', () async {
    final aliceKeys = await X25519().newKeyPair();
    final bobKeys = await X25519().newKeyPair();
    final alicePub = await aliceKeys.extractPublicKey();
    final bobPub = await bobKeys.extractPublicKey();
    final alice = TestRatchet(aliceKeys, bobPub);
    final bob = TestRatchet(bobKeys, alicePub);

    final wires = <String>{};
    for (var i = 0; i < 5; i++) {
      final w = await alice.encrypt('same text');
      expect(wires.contains(w), isFalse);
      wires.add(w);
      expect(await bob.decrypt(w), 'same text');
    }
  });

  test('ratchet: the DH key rotates after a reply', () async {
    final aliceKeys = await X25519().newKeyPair();
    final bobKeys = await X25519().newKeyPair();
    final alicePub = await aliceKeys.extractPublicKey();
    final bobPub = await bobKeys.extractPublicKey();
    final alice = TestRatchet(aliceKeys, bobPub);
    final bob = TestRatchet(bobKeys, alicePub);

    final first = await alice.encrypt('hello');
    final firstDh = first.split('.')[1];
    await bob.decrypt(first);
    final reply = await bob.encrypt('hi back');
    // Alice must RECEIVE Bob's reply before her next message —
    // the DH rotation is triggered by the incoming DH key, and
    // until it arrives she has nothing new to ratchet on.
    expect(await alice.decrypt(reply), 'hi back');
    final second = await alice.encrypt('after your reply');
    final secondDh = second.split('.')[1];
    // Alice generated a fresh ephemeral DH key for the message
    // after Bob's reply — the wire's DH field changed.
    expect(secondDh, isNot(firstDh));
    expect(await bob.decrypt(second), 'after your reply');
  });

  test('ratchet: a stolen static key cannot open ratcheted messages',
      () async {
    final aliceKeys = await X25519().newKeyPair();
    final bobKeys = await X25519().newKeyPair();
    final alicePub = await aliceKeys.extractPublicKey();
    final bobPub = await bobKeys.extractPublicKey();
    final alice = TestRatchet(aliceKeys, bobPub);
    final bob = TestRatchet(bobKeys, alicePub);

    final w1 = await alice.encrypt('first message');
    await bob.decrypt(w1);
    await bob.encrypt('reply');
    final w3 = await alice.encrypt('after the exchange');
    await bob.decrypt(w3);

    // The attacker: Alice's STATIC private key + every recorded
    // wire. They can re-derive the static shared secret — but
    // message 3's key also needed Alice's DISCARDED ephemeral DH
    // private key, which no longer exists anywhere.
    // Attack attempt: decrypt w3 using only the static shared
    // secret as the chain (the best the attacker can do).
    final staticShared = await X25519().sharedSecretKey(
      keyPair: aliceKeys,
      remotePublicKey: bobPub,
    );
    final rootOut = await Hkdf(hmac: Hmac.sha256(), outputLength: 32)
        .deriveKey(
      secretKey: staticShared,
      info: utf8.encode('tabut-ratchet-root-v2'),
    );
    final root = await rootOut.extractBytes();
    final attackerMsgKey = await Hmac.sha256().calculateMac(
      const [0x01],
      secretKey: SecretKey(root),
    );
    final parts = w3.substring('e2ee2.'.length).split('.');
    final box = SecretBox(
      base64Url.decode(parts[3]),
      nonce: base64Url.decode(parts[2]),
      mac: Mac(base64Url.decode(parts[4])),
    );
    expect(
      () async => AesGcm.with256bits().decrypt(
        box,
        secretKey: SecretKey(attackerMsgKey.bytes),
      ),
      throwsA(anything),
    );
    // And the discarded ephemeral keys really were discarded:
    // Alice rotated her DH key at least once during the exchange.
    expect(alice.discardedDhPrivs.isNotEmpty, isTrue);
  });
}
