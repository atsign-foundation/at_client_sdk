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
  passed is not changed. A key that names a recipient is read as it names
  it, and a record of the client's own atSign is read as before.

  Asking which scheme such a value was received under is unchanged: it
  reports the value's provider, and no algorithm when the content key's
  record is not found under the name the key gives.

  Races: none new; the reader is decided from the key and this client's
  atSign before the value is opened.
  Replay: nothing new crosses the wire.
  DoS: none new; the read makes the lookups it made before.
  Forgery and impersonation: the recipient is part of what a post-quantum
  value's integrity check covers, so a value opens only if it was sealed
  for this client: a record bob kept for himself, presented under bob's
  name, fails that check rather than opening as one shared with alice.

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

  Scenario: A notification of a shared value opens as before
    When alice's client receives the notification of @alice:x.todos@bob
    Then it opens with the value bob shared

  Scenario: A value bob kept for himself does not open as one shared with alice
    Given bob's own x.todos@bob, sealed post-quantum for bob alone
    When alice's client is given that record under x.todos@bob
    Then it does not open, and the read fails with a decryption error

  Scenario: A value shared with someone else is read as the key names it
    When alice's client reads @carol:x.todos@bob
    Then it is read as shared with carol, as before, and does not open as alice's

  Scenario: An own value read without a recipient is read as before
    Given alice's own x.todos@alice, sealed post-quantum
    When alice's client reads x.todos@alice
    Then it gets the value

  Scenario: A legacy value read without naming the reader opens as before
    Given bob shares @alice:y.todos@bob with alice, sealed the legacy way
    When alice's client reads y.todos@bob, naming bob and no recipient
    Then it gets the value bob shared
