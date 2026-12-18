Feature: ML-KEM decapsulation of an invalid ciphertext returns FIPS 203's implicit-rejection key in a browser

  pqcrypto before 0.4.6 mixed the real shared secret into the key ML-KEM returns for an invalid ciphertext
  when compiled with dart2js (GHSA-r683-c652-7385); at_chops 3.10.0 requires 0.4.6. The expected keys are
  SHAKE256 of the decapsulation key's z and the tampered ciphertext, computed outside Dart. Races, replay,
  DoS, forgery and impersonation: no change; nothing here changes what at_chops does.

  Scenario Outline: In a browser, ML-KEM decapsulates a tampered ciphertext to SHAKE256(z || ciphertext)
    Given a browser test run under <compiler>
    And an ML-KEM-768 and an ML-KEM-1024 key pair from a fixed 64-byte seed
    And a ciphertext encapsulated to each with fixed randomness, with its first byte flipped
    When each tampered ciphertext is decapsulated
    Then each result equals the first 32 bytes of SHAKE256(z || tampered ciphertext)
    And neither equals the shared secret the ciphertext was encapsulated with

    Examples:
      | compiler  |
      | dart2js   |
      | dart2wasm |
