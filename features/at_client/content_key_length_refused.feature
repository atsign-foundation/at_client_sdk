Feature: A content key record carrying a key of the wrong length is refused

  A content key is 32 bytes, and the record that conveys one carries whatever
  its writer sealed to the recipient's namespace key. A record that carries a
  key of any other length is refused as a decryption failure.

  Forgery and DoS: whoever writes the record can seal one like this to this
  client's published namespace key; the answer is this typed refusal.
  Race, replay, impersonation: none arise; the check is on one record's own
  bytes.

  Scenario: A content key record whose key is not 32 bytes is refused as a decryption failure
    Given a content key record sealed correctly to a namespace key this client holds
    And the key it carries is not 32 bytes long
    When the client opens the record
    Then it throws AtDecryptionException naming the length it found
    And no content key is cached from that record
