Feature: A value read from another atSign without naming the reader opens as one shared with it

  An application may read a value another atSign shared with it using a
  key that names only the sharer, x.todos@bob, without the reader as
  recipient. The atServer serves that read as @alice:x.todos@bob, and a
  value sealed the legacy way opens, since legacy decryption treats any
  record owned by another atSign as shared with the reader. A value sealed
  post-quantum did not: the post-quantum providers took its owner from the
  key, found no recipient, and looked for bob's content key instead of the
  one bob conveyed to alice, so the read failed.

  When a key names another atSign as its sharer and no recipient, reading
  its value now treats it as shared with this client, for every provider
  alike, as legacy and the atServer already do. The key the application
  passed is not changed. A key that names alice as recipient is read as
  before, and so is a record of the client's own atSign.

  Asking which scheme such a value was received under reads its content
  key's record the same way, so it reports the algorithm too.

  Races: none new; the reader is decided from the key and this client's
  atSign before the value is opened.
  Replay: nothing new crosses the wire.
  DoS: the read makes the lookups a read naming alice as recipient makes:
  up to four for its content key, two local and two at the atServer, where
  it made two before.
  Forgery and impersonation: every record of another atSign that alice's
  atServer holds is shared with alice, @alice:... or cached:@alice:..., so
  treating such a key as shared with alice reads the record the atServer
  serves for it. The recipient is part of what a post-quantum value's
  integrity check covers, so a value opens only if it was sealed for alice;
  only bob or his atServer could serve anything else, and they can already
  share alice any value they choose.

  Background:
    Given alice's client at pqActive
    And bob shares @alice:x.todos@bob with alice, sealed post-quantum

  Scenario: A shared value read without naming the reader opens
    When alice's client reads x.todos@bob, naming bob and no recipient
    Then it gets the value bob shared

  Scenario: A shared value read naming the reader opens as before
    When alice's client reads @alice:x.todos@bob
    Then it gets the value bob shared

  Scenario: The key the application passed is not changed
    When alice's client reads x.todos@bob, naming bob and no recipient
    Then the key it passed still names no recipient

  Scenario: An own value read without a recipient is read as before
    Given alice's own x.todos@alice, sealed post-quantum
    When alice's client reads x.todos@alice
    Then it gets the value

  Scenario: A legacy value read without naming the reader opens as before
    Given bob shares @alice:y.todos@bob with alice, sealed the legacy way
    When alice's client reads y.todos@bob, naming bob and no recipient
    Then it gets the value bob shared

  Scenario: Asking the scheme of a shared value without naming the reader reports its algorithm
    When alice's client asks which scheme x.todos@bob was received under, naming bob and no recipient
    Then the answer names the algorithm the content key bob conveyed to alice was sealed with
