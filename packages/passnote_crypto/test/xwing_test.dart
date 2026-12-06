import 'dart:convert';
import 'dart:io';

import 'package:passnote_crypto/passnote_crypto.dart';
import 'package:test/test.dart';

/// X-Wing against the vectors of draft-connolly-cfrg-xwing-kem
/// (`test/vectors/xwing_draft.json`, as the RustCrypto `x-wing` crate ships
/// them), and the low-order rules Passnote adds.
void main() {
  String hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  List<int> unhex(String s) => [
    for (var i = 0; i < s.length; i += 2)
      int.parse(s.substring(i, i + 2), radix: 16),
  ];

  test('the draft vectors', () async {
    final cases =
        jsonDecode(File('test/vectors/xwing_draft.json').readAsStringSync())
            as List;
    expect(cases, isNotEmpty);
    for (final c in cases.cast<Map<String, dynamic>>()) {
      final pair = await XWingKeyPair.fromSeed(unhex(c['seed'] as String));
      expect(hex(pair.encapsulationKey), c['pk']);
      final enc = await xWingEncapsulate(
        pair.encapsulationKey,
        randomness: unhex(c['eseed'] as String),
      );
      expect(hex(enc!.ciphertext), c['ct']);
      expect(hex(enc.sharedSecret), c['ss']);
      expect(hex((await pair.decapsulate(unhex(c['ct'] as String)))!), c['ss']);
    }
  });

  test('a ciphertext opens with its key pair only', () async {
    final alice = await XWingKeyPair.generate();
    final bob = await XWingKeyPair.generate();
    final enc = (await xWingEncapsulate(alice.encapsulationKey))!;
    expect(enc.ciphertext, hasLength(xWingCiphertextLength));
    expect(await alice.decapsulate(enc.ciphertext), enc.sharedSecret);
    expect(await bob.decapsulate(enc.ciphertext), isNot(enc.sharedSecret));
    expect(await alice.decapsulate(enc.ciphertext.sublist(1)), isNull);
  });

  test('a low-order X25519 part is refused', () async {
    final pair = await XWingKeyPair.generate();
    final key = [...pair.encapsulationKey];
    expect(await isValidXWingKey(key), isTrue);
    key.fillRange(xWingKeyLength - 32, xWingKeyLength, 0);
    expect(await isValidXWingKey(key), isFalse);
    expect(await xWingEncapsulate(key), isNull);
    final enc = (await xWingEncapsulate(pair.encapsulationKey))!;
    final ct = [...enc.ciphertext]
      ..fillRange(xWingCiphertextLength - 32, xWingCiphertextLength, 0);
    expect(await pair.decapsulate(ct), isNull);
  });
}
