Feature: A client refused a namespace key mint says what it found

  When this client finds no usable key of its own atSign at a namespace, it
  takes the atSign's mint lock for that namespace before minting one. A
  lock another client holds refuses it, and it then re-reads what is
  published there. At its own address an advertisement that does not
  verify, for instance because the enrollment that signed it was revoked,
  reads as none, so that a mint can replace it. at_client 4.2.0 then said
  the other client "has published no advertisement yet", which sends an
  operator looking for a client still minting when the real cause is an
  advertisement that no longer verifies.

  The refusal now says which it found: nothing published, or an
  advertisement that does not verify, with the reason. It stays the same
  exception type, and is raised in the same cases.

  When a mint lock is released is a separate question, put to Gary with a
  second opinion; these scenarios hold whichever way it goes.

  Races: none new; the refusal is decided as before, and only its text
  changes.
  Replay: nothing new crosses the wire.
  DoS: no new reads; the reason comes from the read the refusal already
  makes.
  Forgery and impersonation: the reason quoted is this client's own
  verification error, which can name ids the advertisement carries, such
  as the enrollment that signed it. Only an enrollment of alice that may
  write sshnp, or alice's atServer, can write that advertisement, and
  either can already refuse this client its key outright.

  Background:
    Given alice's client at pqActive, granted sshnp rw, holding no key of alice's at sshnp
    And another client of alice holding alice's mint lock for sshnp

  Scenario: Nothing published while another client holds the lock
    Given nothing is published at sshnp for alice
    When alice's client needs alice's key at sshnp
    Then it is refused as before
    And the refusal says a client of alice holds the mint lock for sshnp, another client or an earlier attempt by this one, and nothing is published there yet

  Scenario: A published key that does not verify while another client holds the lock
    Given alice's key at sshnp is published and signed by an enrollment of alice since revoked
    When alice's client needs alice's key at sshnp
    Then it is refused as before
    And the refusal says the key published at sshnp does not verify, and why
    And it says a new key can be minted once the lock expires
    And it does not say that nothing is published

  Scenario: A published key that verifies is adopted, lock or not
    Given alice's key at sshnp is published and verifies
    When alice's client needs alice's key at sshnp
    Then it adopts the published key and is not refused
