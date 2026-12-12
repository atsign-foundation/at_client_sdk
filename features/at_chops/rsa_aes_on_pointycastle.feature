Feature: at_chops does its RSA and AES counter-mode work on pointycastle

  at_chops signs, verifies, encrypts and decrypts with RSA, generates RSA key
  pairs, encrypts strings with AES in counter mode, and makes AES keys and
  initialisation vectors, all directly on pointycastle. It depends on neither
  encrypt nor crypton, so an app can resolve at_chops alongside pointycastle 4
  without a dependency override. Every key encoding, signature and ciphertext
  it writes is byte-identical to what at_chops 3.8.0 wrote, so keyfiles,
  stored records and atServers' copies written before the change keep
  working, and every one of them that 3.8.0 read, it reads.

  The 3.8.0 outputs are frozen once, from crypton 2.2.1 and encrypt 5.0.3, as
  test vectors; neither package is a dependency afterwards.

  AtChopsUtil.generateRSAKeyPair and AtChopsUtil.generateECKeyPair, which
  returned crypton's types, are removed in this minor release; nothing outside
  at_chops calls them. RsaKeyPair.generate makes an RSA key pair.

  Races: none arise; each call works on its own inputs and shares no state.
  Replay: none arise; nothing here issues or accepts a challenge, and PKAM's
  freshness comes from the atServer's per-connection challenge as before.
  DoS: a public key arrives from another Atsign's atServer and is parsed
  here; parsing does bounded work for any input and refuses one that is not a
  valid key, as 3.8.0 did. RsaSignatureAlgo verifies only with a key whose
  modulus is a size the instance takes and whose public exponent is below its
  modulus, so one verification costs at most one modulus-sized
  exponentiation.
  Forgery: verification is the guard; a signature over another message, or
  checked with another key, does not verify, pinned against signatures
  computed by crypton 2.2.1.
  Impersonation: none new; PKAM proves the key with the same signature bytes.

  Scenario: A key pair at_chops 3.8.0 wrote signs byte for byte as it did
    Given an RSA-2048 key pair and a message, with the SHA-256 and SHA-512 signatures at_chops 3.8.0 made
    When at_chops signs the message with each hash
    Then each signature is byte-identical to the one at_chops 3.8.0 made

  Scenario: A signature at_chops 3.8.0 made verifies, and a changed one does not
    Given a message and the SHA-256 and SHA-512 signatures at_chops 3.8.0 made over it
    When at_chops verifies them with the matching public key
    Then both verify
    And neither verifies over a changed message or with another public key

  Scenario: A key pair at_chops writes is encoded as at_chops 3.8.0 encoded it
    Given an RSA key pair
    When at_chops writes its public key as base64 SPKI and its private key as base64 PKCS#8
    Then each string is byte-identical to what at_chops 3.8.0 wrote for that key pair
    And at_chops reads both strings back to the same key pair

  Scenario: A generated RSA key pair has the requested size and works
    When at_chops generates an RSA key pair of 2048 bits and one of 4096 bits
    Then each modulus has that many bits and each public exponent is 65537
    And a signature each makes verifies with its own public key, and a ciphertext each encrypts decrypts with its own private key

  Scenario: RSA ciphertext crosses between at_chops 3.8.0 and this version
    Given an RSA key pair and a ciphertext at_chops 3.8.0 made from a known plaintext
    When at_chops decrypts it
    Then it returns the plaintext
    And a ciphertext at_chops makes, opened with the raw RSA private key, is the PKCS#1 v1.5 block a 3.8.0 reader expects around the plaintext

  Scenario: AES counter-mode string encryption is byte-identical to at_chops 3.8.0
    Given an AES key, an initialisation vector and a string, with the base64 ciphertext at_chops 3.8.0 made from them
    When at_chops encrypts the string with that key and initialisation vector
    Then the base64 ciphertext is byte-identical to the 3.8.0 one
    And at_chops decrypts the 3.8.0 ciphertext to the string
    And the same holds with the all-zero legacy initialisation vector

  Scenario: Generated keys and initialisation vectors have the requested length
    When at_chops generates an AES key and an initialisation vector of each length its callers request
    Then each has that many bytes, and its base64 form reads back to the same bytes

  Scenario: A key that is not a valid RSA key is refused as at_chops 3.8.0 refuses it
    Given a public key and a private key that are not valid base64 SPKI and PKCS#8
    When at_chops parses each, to verify, sign, encrypt or decrypt
    Then it refuses it as at_chops 3.8.0 does when resolved with asn1lib 1.6.9: the same exception type, or the same false from a verification

  Scenario: An app on pointycastle 4 resolves at_client without an override
    Given an app that depends on at_client and on pointycastle ^4.0.0, with no dependency_overrides
    When pub resolves it
    Then resolution succeeds, and no encrypt or crypton package is in its lock file
