Feature: A write to the client's own Atsign seals like a share

  Programs on one Atsign write to each other for different reasons. Apps of
  one kind, such as a to-do list on several devices, share namespaces and
  grants, hold the same namespace keys, and read back what they wrote. Other
  programs on one Atsign are of different kinds, each enrolled for only what
  it needs, and must be able to write to another kind sealed to a key only
  that kind holds: a client sealing a request to a device's key, a device
  sealing what it publishes to a key its clients hold.

  Until now a write to the client's own Atsign needed the client to hold the
  private half of the namespace key it sealed to, so a program could not
  write to another kind until that key's private had been conveyed to it.

  A write to the client's own Atsign now seals as a share does, whether or not
  the client holds the key's private: to the published namespace key, after
  the same verification a share makes of a peer's advertisement, with its
  content key filed where the writer's grants allow. A writer that does not
  hold the key's private keeps nothing it can reopen: it cannot read its own
  earlier values, it does not try to resume its last content key after a
  restart, and its next write cuts a fresh one. A writer that does hold it
  reads its own writes as before. A program that needs a value back later
  keeps its own copy. A write that names no namespace key to seal to is
  sealed, as before, to the most specific key advertised from its start level
  upward, now whether or not the client holds that key's private.

  Races: a deleting rotation retires the content key current at every seal
  level under its filing level, so a write prepared at another of those
  levels before it and encrypted after it is refused, saying a rotation
  retired its key, and sent again cuts a new one, as a filing level's one key
  was before; collection checks the pointer for a key's own seal level just
  before it deletes, so a pointer another process writes during its scan
  keeps that key.
  Replay: one new record crosses the wire, a current-key pointer per seal
  level, which only the writing enrollment can read or write; an older copy
  of it could come only from that enrollment or its atServer.
  DoS: a writer without the private may cut one more content key per start.
  Forgery and impersonation: the published key is verified as a share
  verifies a peer's.

  Background:
    Given alice advertising a key at todos, verified as a share verifies a peer's
    And enrollment E1, granted todos rw, holding that key's private
    And enrollment E2, granted todos rw, not holding that key's private

  Scenario: A writer without the private notifies its own Atsign
    When E2 notifies @alice:x.todos@alice
    Then the notification is sealed to alice's key at todos
    And E1 opens it

  Scenario: A writer without the private puts a value on its own Atsign
    When E2 puts x.todos@alice
    Then E1 reads the value

  Scenario: A narrow writer files the content key where its grants allow
    Given enrollment E3, granted list.todos rw only, not holding the private of alice's key at todos
    When E3 puts x.list.todos@alice sealed to alice's key at todos
    Then the content key's record is filed at list.todos
    And E1 reads the value

  Scenario: A narrow writer resumes the content key of each level it seals at
    Given enrollment E3, granted list.todos rw only, not holding the private of alice's key at todos, and holding a key of its own at list.todos
    And E3 put x.list.todos@alice sealed to alice's key at todos
    And E3 put y.list.todos@alice sealed to its key at list.todos
    And E3 restarted
    When E3 puts z.list.todos@alice sealed to alice's key at todos
    Then it is written under the content key x was written under
    And collection keeps the content keys of both levels

  Scenario: A deleting rotation retires the content key of every seal level under its filing level
    Given enrollment E3, granted list.todos rw only, not holding the private of alice's key at todos, and holding a key of its own at list.todos
    And E3 put x.list.todos@alice sealed to alice's key at todos
    And E3 put y.list.todos@alice sealed to its key at list.todos
    When E3 rotates the content key for list.todos, deleting the superseded
    Then the records of both content keys are deleted
    And E3's next write at either level cuts a fresh content key

  Scenario: A deleting rotation that cannot learn a level's content key changes nothing
    Given enrollment E3, granted list.todos rw only, not holding the private of alice's key at todos, and holding a key of its own at list.todos
    And E3 put x.list.todos@alice sealed to alice's key at todos
    And E3 put y.list.todos@alice sealed to its key at list.todos
    And E3 restarted
    And E3 cannot read its record of the content key current at todos
    When E3 rotates the content key for list.todos, deleting the superseded
    Then the rotation fails
    And no content key record is deleted

  Scenario: A content key a 4.1.0-rc.2 to 4.2.0 writer filed beneath its seal level is rotated and kept
    Given enrollment E3, granted list.todos rw only, not holding the private of alice's key at todos, and holding a key of its own at list.todos
    And E3, on at_client 4.2.0, put x.list.todos@alice sealed to alice's key at todos
    And E3 upgraded and restarted
    Then collection keeps the content key x was written under
    And a deleting rotation of the content key for list.todos deletes it

  Scenario: Collection counts a content key superseded only by its own seal level
    Given enrollment E3, granted list.todos rw only, not holding the private of alice's key at todos, and holding a key of its own at list.todos
    And E3 put x.list.todos@alice sealed to alice's key at todos
    When E3 cuts a new content key for its key at list.todos
    Then the content key x was written under is not counted as superseded

  Scenario: A writer without the private cannot read back its own earlier value
    Given E2 put x.todos@alice and then restarted
    When E2 reads x.todos@alice
    Then the read fails as a value whose key it does not hold
    And E2's next write at todos cuts a fresh content key

  Scenario: A write that names no key to seal to picks its level as before
    Given E1 holds the private of alice's key at todos
    When E1 puts x.todos@alice without naming a namespace key
    Then it is sealed to alice's key at todos, as before

  Scenario: A writer that holds the private reads back its own writes as before
    Given E1 put x.todos@alice and then restarted
    When E1 reads x.todos@alice
    Then it gets the value

  Scenario: A write sealed to an advertisement that does not verify is refused
    Given alice's advertisement at todos does not verify
    When E2 notifies @alice:x.todos@alice
    Then the notify is refused before anything is sent, as a share's is

  Scenario: An own write whose content key the enrollment may not file is refused
    Given an enrollment of alice at pqActive that is granted todos read-only
    When it puts x.todos@alice
    Then the put throws ContentKeyFilingRefusedException
    And nothing is written to the atServer

  Scenario: A narrow writer without the private cuts a new key after a restart, and a deleting rotation removes only the current one
    Given enrollment E3 of alice, granted list.todos rw only, not holding the private of alice's key at todos
    And E3 put x.list.todos@alice, sealed to alice's key at todos
    When E3 restarts and puts y.list.todos@alice
    Then the second put is sealed under a new content key
    When E3 rotates its content key for list.todos, deleting the superseded
    Then the record of the content key E3 used after its restart is deleted
    And the record of the content key it used before its restart stays on the atServer
