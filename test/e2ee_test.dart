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
}
