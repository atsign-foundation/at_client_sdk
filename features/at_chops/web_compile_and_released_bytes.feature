Feature: at_chops builds for the browser on Dart 3.15 and keeps its released bytes

  at_chops takes AES-CTR and Ed25519 from package:cryptography. Nothing on the wire or at rest moves.
  Races: a pure-Dart AES-CTR call over 1 MiB now yields to the event loop for 1 ms between each MiB;
  each call still builds its own cipher. Replay: IVs and nonces stay with at_chops' callers.
  DoS: pure-Dart AES-CTR throughput is a quarter to a third lower; a sender could already send those bytes.
  Forgery: Ed25519 signatures and public keys are byte-identical to at_chops 3.8.0 on the VM, and in a
  browser cryptography 2.9.0 runs Ed25519 through Web Crypto with a pure-Dart fallback; AES-CTR stays
  unauthenticated as before. Impersonation: no key, identity or authentication flow changes. An app, plugin
  or test helper that replaces Cryptography.instance supplies at_chops' AES-CTR and Ed25519; that code runs
  in the app's own process, which already holds the keys.

  Scenario: at_chops compiles to JavaScript with deprecated JS interop turned off
    Given a program that imports package:at_chops/at_chops.dart
    When it is compiled with dart compile js --no-deprecated-js-interop
    Then the compile succeeds

  Scenario: both at_client_web entry points compile under dart2js with deprecated JS interop turned off
    Given at_client_web's two browser entry points
    When each is compiled with dart compile js --no-deprecated-js-interop
    Then each compile succeeds

  Scenario: an Ed25519 signature is byte-identical to at_chops 3.8.0
    Given a seed, a message, and the public key and signature at_chops 3.8.0 made from them
    When Ed25519SigningAlgo signs the message with the key pair from that seed
    Then the signature and the public key equal the 3.8.0 values
    And Ed25519SigningAlgo verifies the 3.8.0 signature

  Scenario Outline: AES-CTR encrypts to the pinned ciphertext and decrypts it back
    Given a <bits>-bit key, a 16-byte IV and a 70-byte plaintext
    When AESEncryptionAlgo encrypts the plaintext
    Then the output is the pinned 80-byte ciphertext
    And AESEncryptionAlgo decrypts that ciphertext back to the 70-byte plaintext

    Examples:
      | bits |
      | 128  |
      | 192  |
      | 256  |

  Scenario: AtChopsUtil.generateEd25519KeyPair returns package:cryptography's SimpleKeyPair
    Given a key pair from AtChopsUtil.generateEd25519KeyPair, held as a package:cryptography SimpleKeyPair
    When Ed25519SigningAlgo, with that key pair set, signs a message
    Then the signature verifies against the public key extracted from that key pair

  Scenario Outline: In a browser, AES-CTR and Ed25519 run on package:cryptography's browser implementation and keep their bytes
    Given a browser test run under <compiler>
    When package:cryptography builds AesCtr.with128bits, with192bits and with256bits, the constructors at_chops' AES-CTR factory calls, and Ed25519()
    Then Cryptography.instance is a BrowserCryptography and Web Crypto is available
    And with128bits and with256bits build BrowserAesCtr, and with192bits builds DartAesCtr
    And Ed25519() builds BrowserEd25519
    And AESEncryptionAlgo encrypts the 70-byte plaintext to the pinned AES-128, AES-192 and AES-256 ciphertexts and decrypts them back
    And the public key derived from the fixed seed equals at_chops 3.8.0's for that seed
    And Ed25519SigningAlgo, with that key pair set, signs a message with a signature equal to at_chops 3.8.0's for that seed and message, and the signature verifies

    Examples:
      | compiler  |
      | dart2js   |
      | dart2wasm |
