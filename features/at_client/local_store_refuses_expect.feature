Feature: The local store refuses an update that expects

  Only an atServer checks what an update expects. LocalSecondary.executeVerb
  and LocalSecondary.putIfAbsent refuse an UpdateVerbBuilder whose expect is
  set, throwing ArgumentError before anything is read or stored.

  Races: none arise; the refusal comes before the store is read.
  Replay and DoS: none arise; nothing is sent, and the refusal comes at once.
  Forgery and impersonation: none arise; the program gave the expectation,
  and no record is written.

  Scenario: A local store refuses an update that expects no record, and stores nothing
    Given a LocalSecondary holding no record for phone.wavi@alice
    When an UpdateVerbBuilder that expects none is executed
    Then it throws ArgumentError and no record is stored

  Scenario: A local store refuses an update that expects a version, and leaves the record as it was
    Given a LocalSecondary holding a record for phone.wavi@alice
    When an UpdateVerbBuilder that expects a version is executed over it
    Then it throws ArgumentError and the record is as it was

  Scenario: putIfAbsent refuses an update that expects, and stores nothing
    Given a LocalSecondary holding no record for phone.wavi@alice
    When putIfAbsent is given an UpdateVerbBuilder that expects none
    Then it throws ArgumentError and no record is stored
