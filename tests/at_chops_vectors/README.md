# at_chops vector capture

Writes RSA, AES and Ed25519 vectors with a published release of at_chops, so
that `packages/at_chops/test/released_3_8_0_vectors_test.dart` and
`packages/at_chops/test/released_3_8_0_ed25519_test.dart` check today's code
against what that release produced, not against what this tree computes. The
fixtures live in `packages/at_chops/test/data/released/at_chops-<version>/`.

| Arm                | Resolves              | Writes                                                                                         |
| ------------------ | --------------------- | ---------------------------------------------------------------------------------------------- |
| `released/3.8.0/`  | hosted at_chops 3.8.0 | `bin/capture.dart`: `keys.json`, `signatures.json`, `rsa_ciphertexts.json`, `aes.json`, `refusals.json`, `provenance.json`; `bin/capture_edges.dart`: `edges.json`; `bin/capture_ed25519.dart`: `ed25519.json` |

`bin/capture.dart` uses only at_chops's public API. It generates four RSA key
pairs (1024, 2048, 2048 and 4096 bits) and two AES-256 keys, signs three fixed
messages with SHA-256 and SHA-512 through every signing entry point that
accepts the key's size, encrypts two plaintexts per RSA key, encrypts seven
strings (the empty one included) with each AES key and initialisation vector
through `StringAESEncryptor` and `AESEncryptionAlgo`, and records what each
entry point that parses a key does with five malformed key shapes. A refusal
is recorded as the runtime type name of what was thrown, or as the value
returned. `provenance.json` records the release, its archive checksum (from
the lockfile, matching pub.dev's), the lockfile's checksum, the Dart version,
the command and the time.

`bin/capture_edges.dart` runs second, over the `keys.json` and `aes.json` the
first program wrote, and never makes keys of its own. It records, with the
same outcome format as `refusals.json`, what at_chops 3.8.0 does with RSA
encryption of an empty plaintext and of one byte more than fits a block; RSA
decryption of an empty, cut, extended, multi-block and another key's
ciphertext; AES encryption of a true 17-byte string; AES decryption of a block
with a bad pad, of a valid pad around malformed UTF-8, and under a key and an
initialisation vector of 15 bytes; and each entry point's reading of a key
whose DER parses but has the wrong structure. An encryption is random, so one
that returns is recorded by its length and by what a decryption of it gives.
The string labelled `17-bytes` in `aes.json` is 18 bytes long; the 17-byte
one is in `edges.json`.
It adds `edges.json` and a second command to `provenance.json` and changes no
other field. `packages/at_chops/test/released_3_8_0_edges_test.dart` replays
the outcomes.

`bin/capture_ed25519.dart` runs third and makes no keys of its own either. For
four fixed seeds (the all-zero, ascending and all-0xff seeds and RFC 8032's
first test seed) and three fixed messages (the empty one included), it builds
the key pair with better_cryptography's `Ed25519().newKeyPairFromSeed`, the
type that release's `Ed25519SigningAlgo` takes, signs through
`Ed25519SigningAlgo`, and records the seed, message, public key and signature.
It refuses a signature that does not verify. It adds `ed25519.json` and a third
command to `provenance.json` and changes no other field.
`packages/at_chops/test/released_3_8_0_ed25519_test.dart` replays the vectors.
The arm imports better_cryptography without declaring it, so that its lockfile
stays as captured.

**The arm is not a workspace member.** Anything inside the workspace resolves
at_chops by path, and the arm has to run what pub.dev ships. Its
`pubspec.lock` is committed, exempted from the repo-wide ignore by name; it
pins the transitive set (crypton, encrypt, pointycastle and asn1lib among
them) the vectors were written under.

## Capturing again

```bash
cd tests/at_chops_vectors/released/3.8.0
dart pub get --enforce-lockfile
dart run bin/capture.dart <empty output directory>
```

The program refuses a directory that is not empty. A new capture has new key
pairs, so every signature, encoding and ciphertext changes with them, and RSA
ciphertexts change on every run because PKCS#1 v1.5 encryption padding is
random. Replacing a fixture replaces the whole set.

```bash
cd tests/at_chops_vectors/released/3.8.0
dart run bin/capture_edges.dart <fixture directory holding keys.json and aes.json>
```

The second program refuses a directory that already has an `edges.json`.

```bash
cd tests/at_chops_vectors/released/3.8.0
dart run bin/capture_ed25519.dart <fixture directory>
```

The third program refuses a directory that already has an `ed25519.json`.

## Checking the deterministic vectors without at_chops

Run from `packages/at_chops/test/data/released/at_chops-3.8.0/`, with `jq` and
OpenSSL 3. Signatures, key encodings and string ciphertexts are deterministic,
so OpenSSL reproduces them byte for byte.

```bash
D=.; K=rsa2048-a
jq -r --arg k $K '.keys[]|select(.id==$k)|.privateKey' $D/keys.json | base64 -d > priv.der
jq -r --arg k $K '.keys[]|select(.id==$k)|.publicKey'  $D/keys.json | base64 -d > pub.der
openssl pkey -inform DER -in priv.der -out priv.pem

# The key encodings: PKCS#8 and SPKI.
openssl pkey -in priv.pem -outform DER | cmp - priv.der
openssl pkey -in priv.pem -pubout -outform DER | cmp - pub.der

# A PKCS#1 v1.5 signature (use -sha512 and "hash":"sha512" for the other).
jq -r '.messages[]|select(.id=="short-ascii")|.base64' $D/signatures.json | base64 -d > msg.bin
jq -r --arg k $K '.signatures[]|select(.key==$k and .message=="short-ascii"
  and .hash=="sha256" and .entryPoint=="RsaSigningAlgo.sign")|.signature' \
  $D/signatures.json | base64 -d > sig.bin
openssl dgst -sha256 -sign priv.pem msg.bin | cmp - sig.bin

# An RSA ciphertext decrypts to its plaintext.
jq -r --arg k $K '.ciphertexts[]|select(.key==$k and .plaintextId=="ascii")|.ciphertext' \
  $D/rsa_ciphertexts.json | base64 -d > ct.bin
openssl pkeyutl -decrypt -inkey priv.pem -in ct.bin

# AES-256 in counter mode over the PKCS#7-padded string ("a" plus fifteen 0x0f).
KEYHEX=$(jq -r '.keys[]|select(.id=="aes-a")|.base64' $D/aes.json | base64 -d | xxd -p -c 64)
IVHEX=$(jq -r '.ivs[]|select(.id=="random")|.base64' $D/aes.json | base64 -d | xxd -p -c 64)
{ printf 'a'; printf '\x0f%.0s' {1..15}; } |
  openssl enc -aes-256-ctr -K $KEYHEX -iv $IVHEX -nopad | base64
```

The last command prints the `value` of the `StringAESEncryptor.encrypt`
entry for key `aes-a`, IV `random` and string `1-char` in `aes.json`.
OpenSSL cannot check `refusals.json`: what an entry point throws or returns
for a malformed key is what only the release itself shows.

The recorded types come from asn1lib 1.6.9, which the arm's lock pins. The
comparison maps the Dart VM's private `_TypeError` to its public type,
`TypeError`, on both sides, so those refusals compare by the public type. If a
refusal test goes red after an asn1lib or Dart SDK upgrade with no at_chops
change, the upgrade changed what a malformed key throws, a new private type
name included: decide whether the new type is acceptable for callers, and
leave the recorded 3.8.0 outcome as it is.
