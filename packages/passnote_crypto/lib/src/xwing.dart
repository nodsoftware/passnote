import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:passnote/passnote.dart' show KemEncapsulation;
import 'package:pqcrypto/pqcrypto.dart' show PqcKem, Shake256, sha3256;

/// The length of an X-Wing decapsulation seed.
const xWingSeedLength = 32;

/// The length of an X-Wing encapsulation key: ML-KEM-768 (1184) ‖ X25519 (32).
const xWingKeyLength = 1216;

/// The length of an X-Wing ciphertext: ML-KEM-768 (1088) ‖ X25519 (32).
const xWingCiphertextLength = 1120;

/// The length of the randomness of one encapsulation: 32 bytes for ML-KEM,
/// then 32 for X25519.
const xWingRandomnessLength = 64;

const _mlKemKeyLength = 1184;
const _mlKemCiphertextLength = 1088;

/// The X-Wing label `\.//^\`.
const _label = [0x5c, 0x2e, 0x2f, 0x2f, 0x5e, 0x5c];

final _x25519 = X25519();
final _random = Random.secure();

List<int> _randomBytes(int length) =>
    List<int>.generate(length, (_) => _random.nextInt(256));

/// The X-Wing hybrid KEM (draft-connolly-cfrg-xwing-kem): X25519 and
/// ML-KEM-768 with a SHA3-256 combiner, as
/// docs/decisions/005-post-quantum-key-exchange.md in passnote-rs uses it.
///
/// Passnote refuses an X25519 part of low order on both sides: a key whose
/// X25519 part is of low order is not valid, and a ciphertext whose X25519
/// agreement is all zeros does not decapsulate.
class XWingKeyPair {
  XWingKeyPair._(
    this.seed,
    this._mlKemSecret,
    this._x25519Secret,
    this.encapsulationKey,
  );

  /// The key pair of [seed] (32 bytes). The same seed always gives the same
  /// keys.
  static Future<XWingKeyPair> fromSeed(List<int> seed) async {
    if (seed.length != xWingSeedLength) {
      throw ArgumentError.value(
        seed.length,
        'seed.length',
        'an X-Wing seed is 32 bytes',
      );
    }
    final expanded = Shake256.shake(Uint8List.fromList(seed), 96);
    final (mlKemPublic, mlKemSecret) = PqcKem.kyber768.generateKeyPair(
      Uint8List.sublistView(expanded, 0, 64),
    );
    final x25519Secret = await _x25519.newKeyPairFromSeed(
      Uint8List.fromList(expanded.sublist(64, 96)),
    );
    final x25519Public = await x25519Secret.extractPublicKey();
    return XWingKeyPair._(
      List<int>.unmodifiable(seed),
      mlKemSecret,
      x25519Secret,
      List<int>.unmodifiable([...mlKemPublic, ...x25519Public.bytes]),
    );
  }

  /// A key pair from a fresh random seed.
  static Future<XWingKeyPair> generate() =>
      fromSeed(_randomBytes(xWingSeedLength));

  /// The 32-byte seed, for the key store.
  final List<int> seed;

  final Uint8List _mlKemSecret;
  final SimpleKeyPair _x25519Secret;

  /// The 1216-byte encapsulation key that peers encapsulate to.
  final List<int> encapsulationKey;

  /// The shared secret in [ciphertext], or `null` when it is not 1120 bytes
  /// or its X25519 agreement is all zeros.
  ///
  /// ML-KEM rejects implicitly: a damaged ciphertext gives a wrong secret,
  /// not `null`, and the AEAD that uses the secret fails.
  Future<List<int>?> decapsulate(List<int> ciphertext) async {
    if (ciphertext.length != xWingCiphertextLength) return null;
    final ct = Uint8List.fromList(ciphertext);
    final ctM = Uint8List.sublistView(ct, 0, _mlKemCiphertextLength);
    final ctX = ct.sublist(_mlKemCiphertextLength);
    final ssM = PqcKem.kyber768.decapsulate(_mlKemSecret, ctM);
    final ssX = await _agree(_x25519Secret, ctX);
    if (ssX == null) return null;
    final pkX = encapsulationKey.sublist(_mlKemKeyLength);
    return _combine(ssM, ssX, ctX, pkX);
  }
}

/// Whether [key] is an X-Wing encapsulation key Passnote encapsulates to:
/// the right length, an ML-KEM-768 key that passes the FIPS 203 modulus
/// check, and an X25519 key not of low order.
Future<bool> isValidXWingKey(List<int> key) async {
  if (key.length != xWingKeyLength) return false;
  final probe = await _x25519.newKeyPairFromSeed(List<int>.filled(32, 0x42));
  if (await _agree(probe, key.sublist(_mlKemKeyLength)) == null) return false;
  try {
    // Encapsulation runs the modulus check on the ML-KEM key.
    PqcKem.kyber768.encapsulate(
      Uint8List.fromList(key.sublist(0, _mlKemKeyLength)),
      Uint8List(32),
    );
    return true;
  } on ArgumentError {
    return false;
  }
}

/// Encapsulates to [key]: the 1120-byte ciphertext and the 32-byte shared
/// secret. `null` when [key] is not valid ([isValidXWingKey]).
///
/// [randomness] (64 bytes: ML-KEM, then X25519) is for the known-answer
/// vectors only; production encapsulations draw fresh randomness.
Future<KemEncapsulation?> xWingEncapsulate(
  List<int> key, {
  List<int>? randomness,
}) async {
  if (!await isValidXWingKey(key)) return null;
  final r = randomness ?? _randomBytes(xWingRandomnessLength);
  if (r.length != xWingRandomnessLength) {
    throw ArgumentError.value(
      r.length,
      'randomness.length',
      'X-Wing randomness is 64 bytes',
    );
  }
  final (ctM, ssM) = PqcKem.kyber768.encapsulate(
    Uint8List.fromList(key.sublist(0, _mlKemKeyLength)),
    Uint8List.fromList(r.sublist(0, 32)),
  );
  final ephemeral = await _x25519.newKeyPairFromSeed(r.sublist(32, 64));
  final ctX = (await ephemeral.extractPublicKey()).bytes;
  final pkX = key.sublist(_mlKemKeyLength);
  final ssX = await _agree(ephemeral, pkX);
  if (ssX == null) return null;
  return KemEncapsulation(
    ciphertext: [...ctM, ...ctX],
    sharedSecret: _combine(ssM, ssX, ctX, pkX),
  );
}

/// The X25519 agreement, or `null` when it is all zeros.
Future<List<int>?> _agree(SimpleKeyPair secret, List<int> remote) async {
  final shared = await _x25519.sharedSecretKey(
    keyPair: secret,
    remotePublicKey: SimplePublicKey(remote, type: KeyPairType.x25519),
  );
  final bytes = await shared.extractBytes();
  return bytes.every((b) => b == 0) ? null : bytes;
}

/// `SHA3-256(ss_M ‖ ss_X ‖ ct_X ‖ pk_X ‖ label)`.
List<int> _combine(
  List<int> ssM,
  List<int> ssX,
  List<int> ctX,
  List<int> pkX,
) => sha3256(Uint8List.fromList([...ssM, ...ssX, ...ctX, ...pkX, ..._label]));
