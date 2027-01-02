Feature: A stream of records that cannot be changed without being noticed

  AeadRecordSealer turns each plaintext into a record, which is encrypted and
  carries a 16-byte tag; AeadRecordOpener gives the plaintext back only when
  the tag verifies. One sealer and one opener serve one direction of one
  connection, from a 32-byte secret and a 12-byte IV both sides hold. The
  cipher is AES-256-GCM or ChaCha20-Poly1305. How records are framed on a
  wire, and how the secret is agreed, belong to the caller.

  The sealer and opener number the records themselves, and change the key
  every 65,536 records, so no caller can use one key and nonce twice from one
  sealer. Two sealers built from one secret would, and the caller must not
  build them. A secret is erased by overwriting the copy the sealer or opener
  holds; the Dart runtime may keep others until it reuses their memory.

  Races: a sealer or opener belongs to one isolate, and its calls are
  synchronous.
  Replay: a record opens only at its own number, so a copy or a change of order
  fails, and a gap is noticed when a later record arrives. Noticing a cut-off
  end is the caller's job. Across connections, the caller's fresh secret
  prevents it.
  DoS: a party that can alter the connection can end it, which is the purpose;
  a record is refused above 65,536 bytes of plaintext before it is opened.
  Forgery: the 128-bit tag.
  Impersonation: whoever holds the secret is the peer; agreeing it is the
  caller's.

  Scenario: Records open in the order they were sealed
    Given a sealer and an opener built from one secret and IV
    When records are sealed and opened in order
    Then each opens to its plaintext

  Scenario: A record that was changed is refused
    Given a sealed record with one bit changed, in its ciphertext, its tag or its associated data
    When it is opened
    Then AtDecryptionException is thrown, and no plaintext is returned

  Scenario: A record repeated, missing or out of order is refused
    Given three sealed records
    When one is opened twice, or one is skipped, or two change places
    Then AtDecryptionException is thrown

  Scenario: After one refused record, an opener opens nothing more
    Given an opener that has refused a record
    When the record that was due next is opened
    Then StateError is thrown

  Scenario: The key changes every 65,536 records, with nothing on the wire
    Given a sealer and an opener that have handled 65,536 records
    When the next record is sealed and opened
    Then it opens, under a key derived from the one before
    And the earlier secret has been erased from both

  Scenario: Every implementation makes the same records
    Given one secret, one IV and the same plaintexts
    When OpenSSL and pure Dart each seal them, across a change of key
    Then the records are identical, and each opens the other's
    And they match the published vectors for both ciphers

  Scenario: An empty record is a record
    Given an empty plaintext with associated data
    When it is sealed
    Then the record is the 16-byte tag alone, and it opens only with the same associated data

  Scenario: A host with no OpenSSL still works
    Given a host where libcrypto cannot be loaded
    When AtPqc gives a sealer
    Then it is the pure-Dart one, and its records are the same

  Scenario: The faster cipher for this host is named first
    Given a host whose OpenSSL reports AES and carry-less multiply hardware
    Then AtPqc.aeadAlgorithmsFastestFirst names AES-256-GCM first
    And on a host whose OpenSSL reports neither, and has ChaCha20-Poly1305, it names that first

  Scenario: A disposed sealer or opener does nothing more
    Given a sealer that has been disposed
    When it is asked to seal
    Then StateError is thrown, and its secret has been erased
