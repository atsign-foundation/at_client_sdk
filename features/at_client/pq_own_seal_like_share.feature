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
  keeps its own copy. A write that names no namespace key to seal to picks
  its level from the keys the client holds, as before.

  Races: none new; the content key is cut and conveyed as a share's is.
  Replay: nothing new crosses the wire.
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
