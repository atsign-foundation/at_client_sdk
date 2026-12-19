Feature: The grants a keyfile's credential holds, read without a client
  A program asks which namespaces the credential in some keys may read and write,
  without building a client. The read writes nothing: not the keys, not local
  storage, not the atServer. It answers what the credential was granted;
  `authenticatesAs` answers whether the atServer still accepts it.

  # Races: none; each call reads the keys once and holds no state.
  # Replay: the one connection authenticates with a fresh challenge, as every connection does.
  # DoS: at most one connection and one request per call; the caller chooses when to call.
  # Forgery, impersonation: the caller already holds the keys; the answer gives them nothing more.

  Scenario: Primary keys
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   test 'Primary keys'
    Given keys holding the primary enrollment of an Atsign
    When a program reads the grants those keys hold
    Then it is told the keys are primary, with "*": "rw" and "__manage": "rw"
    And no connection was made

  Scenario: Keys that record their grants
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   test 'Keys that record their grants'
    Given keys for an approved enrollment that record its grants
    When a program reads the grants those keys hold
    Then it is told the recorded grants, and that the keys are not primary
    And no connection was made

  Scenario: Keys that record no grants
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   test 'Keys that record no grants'
    #   test 'Keys that record no grants, in the typed keyfile shape'
    #   group 'Nothing is stored on the device'
    #   test 'The keys are read once on the fetch path'
    #   group 'The connection is closed'
    Given keys for an approved enrollment that record no grants
    When a program reads the grants those keys hold
    Then one authenticated connection fetches that enrollment's own record and is closed
    And the program is told the grants the atServer holds for it
    And the keys are unchanged, and nothing was stored on the device or the atServer

  Scenario: The same answer as a client gives
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   test 'The same answer as a client gives'
    Given keys of any of the three kinds above
    When a program reads the grants those keys hold, and a client opened on the same keys reads its own grants
    Then the two answers are equal

  Scenario: Keys for an enrollment still awaiting approval
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   test 'Keys for an enrollment still awaiting approval'
    Given keys holding only a pending enrollment request
    When a program reads the grants those keys hold
    Then it is refused as opening a client on those keys is refused, naming the pending enrollment
    And no connection was made

  Scenario: Keys with no credential for the Atsign
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   test 'Keys with no credential for the Atsign'
    Given keys that are absent, or hold no credential for this Atsign
    When a program reads the grants those keys hold
    Then it is refused as opening a client on those keys is refused
    And no connection was made

  Scenario: The atServer refuses the credential
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   test 'The atServer refuses the credential'
    Given keys that record no grants, for an enrollment that is revoked, expired or denied
    When a program reads the grants those keys hold
    Then it is told the credential was refused, as `authenticatesAs` tells it

  Scenario: The atServer cannot be reached
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   test 'The atServer cannot be reached'
    #   test 'A connection lost during the fetch is thrown as it is'
    Given keys that record no grants, and no atServer in reach
    When a program reads the grants those keys hold
    Then the read fails with the connection's error, and gives no grants

  Scenario: The atServer answers the fetch with an error
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   group 'A failure of the fetch itself is an AtException'
    #   group 'The connection is closed'
    Given keys that record no grants, and an atServer that answers the fetch with an error or refuses it
    When a program reads the grants those keys hold
    Then an error fails the read as the error its code stands for, and a refusal as a refused credential
    And the connection is closed, and no grants are given

  Scenario: A record that cannot be read as grants
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   group 'A record that cannot be read as grants is an AtEnrollmentException'
    Given keys that record no grants, and an atServer whose record for the enrollment cannot be read, names no namespaces, or holds an access that is not text
    When a program reads the grants those keys hold
    Then the read fails saying the enrollment's grants cannot be read, and gives no grants

  Scenario: The connection names the program
    # packages/at_client/test/lifecycle/grants_held_by_test.dart
    #   group 'The connection names the app'
    Given keys that record no grants, and a program that gives its name and version
    When that program reads the grants those keys hold
    Then the connection's `from:` names the program
