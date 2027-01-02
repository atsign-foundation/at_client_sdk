Package for Cryptographic and Hashing Operations (CHOPS) such as encryption, decryption,
data signing, key agreement, and hashing that can be leveraged by client applications using the Atsign Protocol.

## Features

- Asymmetric encryption/decryption using RSA-2048 and RSA-4096
- Symmetric encryption/decryption using AES-128, AES-192, and AES-256 (CTR and GCM modes) — pure-Dart and OpenSSL FFI backends
- Long-lived authenticated record encryption for a connection (AES-256-GCM, ChaCha20-Poly1305) — pure-Dart and OpenSSL FFI backends
- Digest signing and verification for PKAM authentication (RSA, ECC secp256r1, Ed25519)
- Data signing and verification for public data in the Atsign Protocol
- Post-quantum digital signatures: ML-DSA-65 (FIPS 204) — pure-Dart and OpenSSL FFI backends
- Post-quantum key encapsulation: ML-KEM-768 (FIPS 203) — pure-Dart and OpenSSL FFI backends; ML-KEM-1024 (FIPS 203, IANA HPKE KEM id 0x0042) — pure-Dart
- Hybrid PQ/classical KEM: X-Wing (X25519 + ML-KEM-768, IANA HPKE KEM id 0x647A)
- Elliptic-curve key agreement: X25519 — pure-Dart and OpenSSL FFI backends
- Seed-based KEM key persistence (`newSeed` / `keyPairFromSeed`) that means the same thing on every backend
- Serializable key-pair generation helpers for RSA, X25519, ML-KEM-768, ML-DSA-65, and X-Wing
- Hashing: SHA-256, SHA-512, MD5, Argon2id
- HKDF key derivation

## Getting started

Developers should have a basic understanding of asymmetric and symmetric encryption, as well as key encapsulation mechanisms (KEMs) for the PQC APIs.

Use the algorithm classes directly. Generate or load key material first, then
pass it to the relevant encryption, signing, key agreement, KEM, or hashing
class.

## Usage

Examples assume `package:at_chops/at_chops.dart` is imported. Snippets using
`utf8` or `Uint8List` also require `dart:convert` or `dart:typed_data`.

### Serializable key generation

Use these helpers when the key material needs to fit the SDK's string-backed key
types (`AtPublicKey`, `AtPrivateKey`, and `SymmetricKey`). Byte-oriented key
pairs are base64-encoded by the wrapper classes.

```dart
final aes128 = AESKey.generate(16);
final aes192 = AESKey.generate(24);
final aes256 = AESKey.generate(32);

final rsa2048 = RsaKeyPair.generate();
final rsa4096 = RsaKeyPair.generate(keySize: 4096);

final x25519 = await X25519KeyPair.generate();
final mlKem768 = await MlKem768KeyPair.generate();
final mlDsa65 = await MlDsa65KeyPair.generate();
final xWing = await XWingKeyPair.generate();
```

### RSA encryption

```dart
final keyPair = RsaKeyPair.generate();
final rsa = RsaEncryptionAlgo.fromKeyPair(keyPair);
final message = Uint8List.fromList(utf8.encode('Hello World'));

final encrypted = rsa.encrypt(message);
final decrypted = rsa.decrypt(encrypted);
```

### AES encryption

```dart
final aesKey = AESKey.generate(32);
final iv = InitialisationVector.random(16);
final aes = AESEncryptionAlgo(aesKey);
final message = Uint8List.fromList(utf8.encode('Hello World'));

final encrypted = await aes.encrypt(message, iv: iv);
final decrypted = await aes.decrypt(encrypted, iv: iv);
```

### Signing and verification

```dart
final keyPair = RsaKeyPair.generate();
final signing = RsaSignatureAlgo.rsa2048();
final message = Uint8List.fromList(utf8.encode('data to sign'));

final signature = await signing.signBytes(message,
    secretKey: base64Decode(keyPair.atPrivateKey.privateKey));
final valid = await signing.verifyBytes(message,
    signature: signature,
    publicKey: base64Decode(keyPair.atPublicKey.publicKey));
```

`RsaSignatureAlgo.rsa2048` and `RsaSignatureAlgo.rsa4096` each take only keys
of their own size. `RsaSignatureAlgo.legacySizes` takes a key from 1024 to
4096 bits, such as an older 1024-bit PKAM key, and reports `rsa2048`;
`RsaSignatureAlgo.modulusBitsOf` reads the size of a private key.

### ML-DSA-65 (post-quantum signing, pure-Dart)

```dart
final mlDsa65 = MlDsa65PureDartAlgo();
final kp = await mlDsa65.generateKeyPair();
// kp.publicKey — 1952 bytes; kp.secretKey — 4032 bytes

final signature = await mlDsa65.signBytes(message, secretKey: kp.secretKey);
final valid =
    await mlDsa65.verifyBytes(message, signature: signature, publicKey: kp.publicKey);
```

### ML-KEM-768 (post-quantum KEM, pure-Dart)

```dart
final kem = MlKem768PureDartAlgo.instance;
final kp = await kem.generateKeyPair();
// kp.publicKey — 1184 bytes
// kp.secretKey — 2400 bytes, the expanded decapsulation key. NOT a seed:
// see "Persisting a KEM key" below before storing it.

// Sender
final (ciphertext: ct, sharedSecret: ss1) = await kem.encapsulate(kp.publicKey);

// Receiver
final ss2 = await kem.decapsulate(kp.secretKey, ct);
// ss1 == ss2
```

### ML-KEM-1024 (post-quantum KEM, pure-Dart)

The no-hybrid option, for callers whose specification chain has to contain no
draft — FIPS 203 for the KEM itself — and the parameter set CNSA 2.0 mandates.
Same interface, larger sizes; its ciphertext is 448 bytes bigger than X-Wing's,
which is the cost that shows up per sealed record.

```dart
final kem = MlKem1024PureDartAlgo.instance;
final kp = await kem.generateKeyPair();
// kp.publicKey — 1568 bytes; kp.secretKey — 3168 bytes (expanded, not a seed)

final (ciphertext: ct, sharedSecret: ss1) = await kem.encapsulate(kp.publicKey);
final ss2 = await kem.decapsulate(kp.secretKey, ct);
// ss1 == ss2
```

### X-Wing (hybrid PQ/classical KEM)

```dart
final xwing = XWingPureDartAlgo.instance;
final kp = await xwing.generateKeyPair();
// kp.publicKey — 1216 bytes; kp.secretKey — 32 bytes, which for THIS backend
// happens to be the seed. Don't generalise that — see below.

// Sender
final (ciphertext: ct, sharedSecret: ss1) = await xwing.encapsulate(kp.publicKey);

// Receiver
final ss2 = await xwing.decapsulate(kp.secretKey, ct);
// ss1 == ss2
```

### Persisting a KEM key

`generateKeyPair`'s `secretKey` is what `decapsulate` takes, and it does **not**
mean the same thing on every backend: X-Wing's *is* its 32-byte seed, ML-KEM's is
the expanded decapsulation key that no seeded call reproduces, and the FFI
backends' is an opaque handle that does not outlive the process. So code written
against X-Wing persists recoverable bytes by accident, and the identical code
persists unrecoverable ones for ML-KEM — with no compile error, and no failure
until a restart.

Store the **seed** and re-derive. That is correct on every backend, and it is the
only form in which a caller can hold a key for a KEM it does not name in source.

```dart
// Any backend — the two calls mean the same thing on all of them.
final AtKemAlgorithm kem = XWingPureDartAlgo.instance;

// Minting: keep the seed, not the secret key.
final seed = kem.newSeed();
final kp = await kem.keyPairFromSeed(seed);

// Recovering, after a restart — from the stored seed:
final recovered = await kem.keyPairFromSeed(seed);
// recovered.publicKey == kp.publicKey
```

Seed lengths are backend-specific (32 bytes for X-Wing, 64 for ML-KEM's
`d || z`) and deliberately absent from the interface: `newSeed` makes a valid
one and `keyPairFromSeed` rejects an invalid one. Concrete classes expose
`seedLength` for callers that do name a backend. Store the algorithm alongside
the seed — 32 and 64 bytes are both valid for *some* backend, so the bytes alone
cannot say which.

### Persisting an ML-DSA-65 key

ML-DSA-65 has a seeded keygen too. `AtPqc.mlDsa65` is an
`AtSeededSignatureAlgorithm`, and `keyPairFromSeed` takes the 32-byte FIPS 204
seed (`MlDsa65Sizes.seedBytes`) and returns the same key pair on the pure-Dart
and OpenSSL backends.

```dart
final AtSeededSignatureAlgorithm dsa = AtPqc.mlDsa65;
final seed = dsa.newSeed(); // 32 secure-random bytes: store this, not the secret key
final kp = await dsa.keyPairFromSeed(seed); // same pair on every backend
```

**The seed is the private key.** Whoever holds it can sign, PKAM included, as
the enrollment it belongs to, so store it as you would the secret key. It must
be 32 secret, uniformly random bytes, never a constant such as `Uint8List(32)`.
A seed taken from other key material, such as a passkey PRF output, must first
go through a KDF (HKDF, say) with a label of its own, so the same bytes never
seed another key.

To enrol such a key pair as an Atsign's APKAM key, pass it to at_auth's
`activateAtSign` or `AtEnrollmentRequest` as
`apkamKeyPair: (publicKey: base64Encode(kp.publicKey), privateKey: base64Encode(kp.secretKey))`,
with `signingAlgo` set to `SigningAlgoType.mldsa65`.

### AtPqc (auto-resolved PQ backends)

`AtPqc` is the recommended entry point for PQ crypto — it auto-resolves the
OpenSSL FFI backend when `libcrypto` supports it, falling back to pure-Dart
otherwise, so callers don't need to pick a backend by hand. Import
`package:at_chops/at_chops_ffi.dart` to access it.

```dart
import 'package:at_chops/at_chops_ffi.dart';

// Signing — AtPqc.mlDsa65 is typed as AtSeededSignatureAlgorithm
final kp = await MlDsa65KeyPair.generate();
final signature =
    await AtPqc.mlDsa65.signBytes(message, secretKey: kp.privateKeyBytes);
final valid = await AtPqc.mlDsa65.verifyBytes(message,
    signature: signature, publicKey: kp.publicKeyBytes);

// KEM — AtPqc.xWing is typed as AtKemAlgorithm
final xwKp = await XWingKeyPair.generate();
final (ciphertext: ct, sharedSecret: ss1) = await AtPqc.xWing.encapsulate(xwKp.publicKeyBytes);
final ss2 = await AtPqc.xWing.decapsulate(xwKp.privateKeyBytes, ct);
// ss1 == ss2
```

### Authenticated records for a connection

`AeadRecordSealer` and `AeadRecordOpener` protect one direction of one
connection, so each end of a two-way connection holds a sealer for what it sends
and an opener for what it receives, from two secrets. A record that was changed,
repeated, skipped or out of order is refused, and after one refusal the opener
opens nothing more. They number the records and change the key every 65,536
records themselves.

```dart
import 'package:at_chops/at_chops_ffi.dart';

// One end. The other end's opener takes sendSecret and sendIv, and its sealer
// takes receiveSecret and receiveIv. Each secret is 32 uniformly random bytes,
// new for this connection; each IV is 12 bytes and need not be secret.
final algorithm = AtPqc.aeadAlgorithmsFastestFirst.first;
final sealer =
    AtPqc.aeadRecordSealer(algorithm, secret: sendSecret, iv: sendIv);
final opener =
    AtPqc.aeadRecordOpener(algorithm, secret: receiveSecret, iv: receiveIv);

final record = sealer.seal(plaintext); // goes to the other end
final opened = opener.open(received); // throws AtDecryptionException if altered

sealer.dispose();
opener.dispose();
```

The opener cannot notice records cut from the end, so send an authenticated last
record and treat an end without it as an attack. Never use one secret for both
directions or again after a reconnect, and never a password or a raw shared
secret. Build one sealer per secret: two from the same secret repeat every key,
and with the same IV every nonce. Both ends must use the same algorithm, so
agree it between them; `aeadAlgorithmsFastestFirst` gives this host's
preference. How a record's length travels is yours to define. `AeadRecordSpec`
gives what another implementation must match.

### X25519 (Diffie–Hellman, pure-Dart)

```dart
final x25519 = X25519PureDartAlgo.instance;
final kpA = await x25519.generateKeyPair();
final kpB = await x25519.generateKeyPair();

final ssA = await x25519.dh(kpA.privateKey, kpB.publicKey);
final ssB = await x25519.dh(kpB.privateKey, kpA.publicKey);
// ssA == ssB
```

### Hashing

```dart
final hash = SHA512HashingAlgo().hash('some-data'.codeUnits);
```

## FFI backends

ML-DSA-65, ML-KEM-768, and X25519 each have an OpenSSL FFI backend (`MlDsa65FfiAlgo`, `MlKem768FfiAlgo`, `X25519FfiAlgo`) that requires `libcrypto` to be installed. The pure-Dart backends (`*PureDartAlgo`) work on all platforms without native dependencies.

X-Wing (`XWingFfiAlgo`) composes the FFI backends for maximum performance when `libcrypto` is available.

ML-KEM-768 and X-Wing use OpenSSL only from 3.5.1 on. On an older `libcrypto`, 3.5.0 included, `libCryptoSupportsMlKem768` returns false, `MlKem768FfiAlgo.fromLib` and `XWingFfiAlgo.fromLib` throw `UnsupportedError`, and `AtPqc.xWing` uses `XWingPureDartAlgo` instead.

AES-256-GCM also has an OpenSSL FFI backend (`AesGcm256FfiAlgo`) alongside its pure-Dart counterpart (`AesGcm256EncryptionAlgo`); the two are fully interoperable. `AtPqc.aesGcm256(key)` auto-selects FFI or pure-Dart when AAD is not needed. If you need AAD (e.g. for PQ-HPKE), construct `AesGcm256FfiAlgo.fromLib(lib, key)` or `AesGcm256EncryptionAlgo(key)` directly — both expose `encrypt`/`decrypt` with `{List<int> aad}`.

AES-CTR has an OpenSSL FFI backend (`AesCtrFfiAlgo`) alongside its pure-Dart counterpart (`AESEncryptionAlgo`). Both PKCS7-pad before encrypting, so their output is byte-identical at all three key lengths and either can read the other's records. `AtPqc.aesCtr(key)` auto-selects between them; pass an IV of exactly 16 bytes, which is the only length on which the two agree — the pure-Dart path also accepts a missing or shorter IV, and the FFI path rejects both.

For a byte stream whose chunk boundaries the caller does not control, `AtPqc.aesCtrStreamCipher(key, iv)` returns an `AesCtrFfiCipher` holding one OpenSSL cipher context across many `update()` calls, or `null` where libcrypto is unavailable. It is raw CTR — no padding, so it is *not* wire-compatible with `AtPqc.aesCtr` — and the caller owns the context and must `dispose()` it. CTR is unauthenticated in both shapes; add a MAC, or use GCM, where integrity matters.

FFI backends are exported from `package:at_chops/at_chops_ffi.dart`, not the
main `at_chops.dart` barrel, so pure-Dart-only consumers aren't forced to
carry FFI bindings. Use [AtPqc](#atpqc-auto-resolved-pq-backends) instead of
picking an FFI/pure-Dart backend directly when possible.

`tryLoadLibCrypto` opens the file `AT_CHOPS_LIBCRYPTO_PATH` names first, then
the OpenSSL that the `openssl3` package bundles, then the system names for the
OS: the two Homebrew paths (`/opt/homebrew/lib/libcrypto.dylib`,
`/usr/local/lib/libcrypto.dylib`) on macOS, and `libcrypto.so.3` then
`libcrypto.so` on Linux and Android. Other platforms have no system names, so
there an app gets OpenSSL by depending on `openssl3` or at
`AT_CHOPS_LIBCRYPTO_PATH`. Give that variable an absolute path to the real file,
not a versioned symlink.

at_chops does not depend on `openssl3`; an app opts in to the bundled library by
depending on `openssl3` 3.5.10+1 or a later 3.x, directly or through another
package, and building with `dart build`. `dart compile exe` refuses an app that
depends on `openssl3`. An app that does not depend on `openssl3` builds as before
and tries the system names, with no warning. The bundled library comes before the
system names, so an app that opts in takes OpenSSL updates from `openssl3`
releases even where the system has a newer OpenSSL; `AT_CHOPS_LIBCRYPTO_PATH`
overrides it. Pass `loadedPath` to `tryLoadLibCrypto` to see which library
opened: `package:openssl3/src/third_party/openssl.g.dart` means the bundled one.
A bundled library that cannot be opened, because it is missing from the app or
the system refuses it, is passed over without a warning, so an app that needs it
checks `loadedPath` at start-up.

## Running Tests

Some tests require `libcrypto.so` to be installed. Running `dart test` without it will fail those tests.

To run all tests EXCEPT the FFI tests:

```bash
dart test --exclude-tags ffi
```

To run ONLY the FFI tests:

```bash
dart test --tags ffi
```
