import 'dart:typed_data';

import 'package:passnote/passnote.dart';
import 'package:passnote_crypto/passnote_crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';

/// In-memory [KeyStore] that also counts writes, so a test can assert a key was
/// generated exactly once.
class _FakeKeyStore implements KeyStore {
  final Map<String, List<int>> _entries = {};
  int writes = 0;

  @override
  Future<List<int>?> getKey(String id) async => _entries[id];

  @override
  Future<void> setKey(String id, List<int> key) async {
    writes++;
    _entries[id] = key;
  }

  @override
  Future<void> clear(String id) async => _entries.remove(id);
}

void main() {
  test('load generates a keypair once and reuses it across restarts', () async {
    final store = _FakeKeyStore();

    final first = await DeviceIdentity.load(keyStore: store);
    // The identity blob and the X-Wing seed next to it.
    expect(store.writes, 2);

    final second = await DeviceIdentity.load(keyStore: store);
    expect(store.writes, 2, reason: 'the second load must not regenerate');
    expect(second.kemPublicKey, first.kemPublicKey);

    expect(second.deviceId, first.deviceId);
    expect(
      (await second.publicKey).toBytes(),
      (await first.publicKey).toBytes(),
    );

    // A third, entirely fresh instance over the same store — simulating a
    // process restart — still lands on the same identity.
    final restarted = await DeviceIdentity.load(keyStore: _copy(store));
    expect(restarted.deviceId, first.deviceId);
  });

  test(
    'wrapFor / unwrap round-trips a 32-byte key between two identities',
    () async {
      final alice = await DeviceIdentity.generate();
      final bob = await DeviceIdentity.generate();
      final key = Uint8List.fromList(List.generate(32, (i) => i * 7 & 0xff));

      final wrapped = await alice.wrapFor(await bob.publicKey, key);
      expect(await bob.unwrap(wrapped), key);

      // The wire encoding round-trips too.
      final decoded = WrappedKey.fromBytes(wrapped.toBytes());
      expect(await bob.unwrap(decoded), key);
    },
  );

  test('a wrap sealed to one device cannot be opened by another', () async {
    final alice = await DeviceIdentity.generate();
    final bob = await DeviceIdentity.generate();
    final mallory = await DeviceIdentity.generate();
    final key = Uint8List.fromList(List.filled(32, 9));

    final wrapped = await alice.wrapFor(await bob.publicKey, key);
    await expectLater(mallory.unwrap(wrapped), throwsStateError);
  });

  test('a low-order key on either side of a wrap is refused', () async {
    // The all-zero point makes the X25519 agreement all zeroes, so a wrap
    // keyed by it would be openable by anyone.
    final alice = await DeviceIdentity.generate();
    final bob = await DeviceIdentity.generate();
    final key = Uint8List.fromList(List.filled(32, 9));
    final lowOrder = DevicePublicKey(
      keyExchange: List<int>.filled(32, 0),
      signing: (await bob.publicKey).signing,
    );
    await expectLater(alice.wrapFor(lowOrder, key), throwsArgumentError);

    final honest = await alice.wrapFor(await bob.publicKey, key);
    final forged = WrappedKey(
      ephemeralPublicKey: List<int>.filled(32, 0),
      nonce: honest.nonce,
      ciphertext: honest.ciphertext,
    );
    await expectLater(bob.unwrap(forged), throwsStateError);
  });

  test('sign output verifies against publicKey.signing', () async {
    final identity = await DeviceIdentity.generate();
    final message = Uint8List.fromList('passnote pairing token'.codeUnits);

    final signature = await identity.sign(message);
    final pub = await identity.publicKey;

    final ok = await Ed25519().verify(
      message,
      signature: Signature(
        signature,
        publicKey: SimplePublicKey(pub.signing, type: KeyPairType.ed25519),
      ),
    );
    expect(ok, isTrue);

    final tampered = Uint8List.fromList(message)..[0] ^= 0x01;
    final bad = await Ed25519().verify(
      tampered,
      signature: Signature(
        signature,
        publicKey: SimplePublicKey(pub.signing, type: KeyPairType.ed25519),
      ),
    );
    expect(bad, isFalse);
  });

  test('verify accepts a genuine signature and rejects a forged one', () async {
    final signer = await DeviceIdentity.generate();
    final other = await DeviceIdentity.generate();
    final message = Uint8List.fromList('roster row payload'.codeUnits);

    final signature = await signer.sign(message);
    final signerPub = await signer.publicKey;
    final otherPub = await other.publicKey;

    expect(
      await other.verify(message, signature: signature, signer: signerPub),
      isTrue,
      reason: 'any identity can verify any other identity signature',
    );
    expect(
      await other.verify(message, signature: signature, signer: otherPub),
      isFalse,
      reason: 'the signature is bound to the signer key',
    );
    final tampered = Uint8List.fromList(message)..[0] ^= 0x01;
    expect(
      await other.verify(tampered, signature: signature, signer: signerPub),
      isFalse,
    );
    expect(
      await other.verify(
        message,
        signature: const [1, 2, 3],
        signer: signerPub,
      ),
      isFalse,
      reason: 'a malformed signature returns false instead of throwing',
    );
  });

  test('deviceId is stable per keypair and unique across keypairs', () async {
    final a = await DeviceIdentity.generate();
    final b = await DeviceIdentity.generate();

    expect(a.deviceId, matches(RegExp(r'^[A-Z2-7]{16}$')));
    expect(a.deviceId, isNot(b.deviceId));

    // Reloading the same stored blob yields the same id.
    final store = _FakeKeyStore();
    final loaded = await DeviceIdentity.load(keyStore: store);
    final reloaded = await DeviceIdentity.load(keyStore: store);
    expect(reloaded.deviceId, loaded.deviceId);
  });

  group('recovery identity', () {
    test('the same phrase and salt always derive the same identity', () async {
      final phrase = generateMnemonic(words: 24).join(' ');
      final first = await DeviceIdentity.fromRecoveryPhrase(
        phrase,
        salt: 'app:v1',
      );
      final again = await DeviceIdentity.fromRecoveryPhrase(
        phrase,
        salt: 'app:v1',
      );
      expect(again.deviceId, first.deviceId);
      expect(
        (await again.publicKey).toBytes(),
        (await first.publicKey).toBytes(),
      );
    });

    test('a different phrase or salt derives a different identity', () async {
      final phrase = generateMnemonic(words: 24).join(' ');
      final other = generateMnemonic(words: 24).join(' ');
      final base = await DeviceIdentity.fromRecoveryPhrase(
        phrase,
        salt: 'app:v1',
      );
      expect(
        (await DeviceIdentity.fromRecoveryPhrase(
          other,
          salt: 'app:v1',
        )).deviceId,
        isNot(base.deviceId),
      );
      expect(
        (await DeviceIdentity.fromRecoveryPhrase(
          phrase,
          salt: 'other:v1',
        )).deviceId,
        isNot(base.deviceId),
      );
    });

    test('a wrap sealed to the phrase opens on a fresh derivation', () async {
      // The recovery scenario: the device that sealed the wrap is gone; only
      // the phrase survives, and a fresh install re-derives the keypair.
      final phrase = generateMnemonic(words: 24).join(' ');
      final registered = await DeviceIdentity.fromRecoveryPhrase(
        phrase,
        salt: 'app:v1',
      );
      final sponsor = await DeviceIdentity.generate();
      final groupKey = List<int>.generate(32, (i) => i * 3 & 0xff);

      final wrap = await sponsor.wrapFor(await registered.publicKey, groupKey);

      final freshInstall = await DeviceIdentity.fromRecoveryPhrase(
        phrase,
        salt: 'app:v1',
      );
      expect(await freshInstall.unwrap(wrap), groupKey);
    });
  });

  group('the X-Wing key', () {
    test(
      'an identity stored before 1.3.0 gets one on its next load, once',
      () async {
        final store = _FakeKeyStore();
        final old = await DeviceIdentity.generate();
        await store.setKey('passnote/device-identity', old.toBlob());
        final loaded = await DeviceIdentity.load(keyStore: store);
        expect(loaded.deviceId, old.deviceId, reason: 'the device id stays');
        expect(loaded.kemPublicKey, hasLength(xWingKeyLength));
        expect(
          await store.getKey(kemEntryKey('passnote/device-identity')),
          isNotNull,
        );
        final again = await DeviceIdentity.load(keyStore: store);
        expect(again.kemPublicKey, loaded.kemPublicKey);
        expect(store.writes, 2);
      },
    );

    test('an X-Wing wrap opens on its recipient only', () async {
      final alice = await DeviceIdentity.generate();
      final bob = await DeviceIdentity.generate();
      final key = List<int>.generate(32, (i) => i);
      final wrapped = await alice.wrapForKem(
        await bob.publicKey,
        bob.kemPublicKey,
        key,
      );
      expect(wrapped, hasLength(xWingCiphertextLength + 12 + 32 + 16));
      expect(await bob.unwrapKem(wrapped), key);
      expect(() => alice.unwrapKem(wrapped), throwsStateError);
      // Bound to the recipient: a wrap to Bob's X-Wing key under Alice's
      // public key does not open for Bob.
      final misbound = await alice.wrapForKem(
        await alice.publicKey,
        bob.kemPublicKey,
        key,
      );
      expect(() => bob.unwrapKem(misbound), throwsStateError);
    });

    test('a recovery identity derives the same X-Wing key every time', () async {
      const phrase =
          'legal winner thank year wave sausage worth useful legal winner thank yellow';
      final a = await DeviceIdentity.fromRecoveryPhrase(phrase, salt: 's');
      final b = await DeviceIdentity.fromRecoveryPhrase(phrase, salt: 's');
      expect(a.kemPublicKey, hasLength(xWingKeyLength));
      expect(a.kemPublicKey, b.kemPublicKey);
    });

    test('an identity read from a blob alone has none', () async {
      final blobOnly = await DeviceIdentity.fromBlob(
        (await DeviceIdentity.generate()).toBlob(),
      );
      expect(blobOnly.kemPublicKey, isEmpty);
      expect(blobOnly.kemSeed, isNull);
    });
  });
}

_FakeKeyStore _copy(_FakeKeyStore other) {
  final copy = _FakeKeyStore();
  other._entries.forEach((key, value) => copy._entries[key] = value);
  return copy;
}
