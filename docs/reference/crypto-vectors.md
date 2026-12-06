# Crypto test vectors

Known-answer vectors for every cryptographic primitive live in
[`packages/passnote_crypto/test/vectors/`](https://github.com/nodsoftware/passnote/tree/main/packages/passnote_crypto/test/vectors)
as human-readable JSON, asserted by `vectors_test.dart` in the default CI run.
They pin the primitives against accidental change and give an auditor or an
independent implementation a concrete target.

| File | Pins |
| --- | --- |
| `derive_key.json` | Passphrase and recovery-secret derivation: BIP39 seed (NFKD, UTF-8, PBKDF2-HMAC-SHA512), then Argon2id (19456 KiB, 2 passes, 1 lane), with the domain-separated salt hashing recorded in the file. Seeds on their own, including non-ASCII and fullwidth phrases, and `legacy_key`: the 1.0/1.1 derivation an implementation needs to open data made under a non-ASCII passphrase before 1.2. |
| `room_tag.json` | The discovery tag: truncated base32 SHA-256 under the `passnote-room` domain. |
| `xchacha.json` | XChaCha20-Poly1305 frames (`nonce ‖ ciphertext ‖ tag`) for fixed key, nonce, and plaintext. |
| `spake2.json` | A full SPAKE2 (P-256, RFC 9382) exchange with fixed scalars: both messages, the transcript, the shared secret, both confirmation MACs. |
| `key_wrap.json` | The X25519 → HKDF-SHA256 → AES-256-GCM key wrap (`passnote-key-wrap-v2`, bound to the ephemeral and recipient keys) with a fixed ephemeral seed and GCM nonce, recipient derived from a recorded recovery phrase. |
| `key_wrap_v1.json` | Frozen: a wrap under the 1.0 derivation (`passnote-key-wrap-v1`, recipient key only), asserted to still open. Not regenerated. |
| `ratchet.json` | The ephemeral X25519 agreement from fixed seeds, the session root derived from it and the group key, and the first message keys of the send chain. |
| `xwing_draft.json` | X-Wing (X25519 + ML-KEM-768, draft-connolly-cfrg-xwing-kem): the draft's vectors as the RustCrypto `x-wing` crate ships them. Not regenerated. |
| `xwing.json` | X-Wing key pairs from fixed seeds, and encapsulations with fixed randomness. |
| `key_wrap_v3.json` | The X-Wing key wrap (`passnote-key-wrap-v3`): X-Wing encapsulation, HKDF-SHA256 bound to the recipient's public key, AES-256-GCM, with fixed randomness and GCM nonce, recipient derived from a recorded recovery phrase. |
| `ratchet_root_v3.json` | The session root of a version 3 hello pair: the v2 inputs and the two X-Wing secrets, ordered by node id. |
| `pairing_box_v3.json` | The key of the pairing grant under the PAKE secret and the X-Wing secret together. |

## Reproducing independently

Each file's `primitive` field states the exact construction and parameters.
Randomness is fixed through test-only seams (`encryptWithNonce`,
`wrapForWithEphemeralSeed`, `wrapForKemWithRandomness`, the `randomness` of
`xWingEncapsulate`, the SPAKE2 `scalarOverride`); production paths
always use fresh randomness. An independent implementation that follows the
stated construction must reproduce every output byte for byte.

To regenerate after a deliberate primitive change (a breaking change by
definition, see
[`VERSIONING.md`](https://github.com/nodsoftware/passnote/blob/main/VERSIONING.md)):

```sh
cd packages/passnote_crypto
dart run tool/generate_vectors.dart
```

The diff of the vector files is the review artefact.
