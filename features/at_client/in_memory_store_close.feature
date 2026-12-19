Feature: Closing an in-memory store does not wait for its listeners

  A program may listen to the changes of the keystore in the storage it gave
  its client. Closing an in-memory store, or stopping a client that closes
  it, ends that stream without waiting for a listener to take the end.

  Races: a listener paused when the store closes is told the stream has
  ended when it resumes; a write after the close is refused.
  Replay, forgery, impersonation: none; nothing here leaves the process.
  DoS: only the program's own code can listen to the stream. A paused
  listener does not hold the close or the stop.

  Scenario: closing an in-memory store returns while a listener on its changes is paused
    # packages/at_client/test/storage/in_memory_at_client_storage_test.dart
    #   test 'closing an in-memory store returns while a listener on its changes is paused'
    Given an open InMemoryAtClientStorage
    And a listener on its keystore's changes that is paused
    When the storage is closed
    Then the close completes
    And the listener is told the stream has ended once it resumes

  Scenario: stopping a client returns while a listener on its in-memory store's changes is paused
    # packages/at_client/test/client_stop_test.dart
    #   test 'stopping a client returns while a listener on its in-memory store's changes is paused'
    Given a client on an InMemoryAtClientStorage that it closes when it stops
    And a listener on that storage's keystore changes that is paused
    When the client is stopped
    Then the stop completes
    And the listener is told the stream has ended once it resumes
