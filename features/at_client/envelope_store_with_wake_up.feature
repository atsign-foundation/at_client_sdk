Feature: An envelope's store and its wake-up go to the atServer as one batch

  A secret-sharing instance from a client with the SDK's notification service
  sends an envelope's store and its wake-up to the client's atServer as one
  batch: request, the store first. An atServer whose info lists
  batch.abortOnFailure is sent the batch with abortOnFailure, and runs no
  wake-up after refusing the store. Any other atServer is sent the batch
  without the flag, and answers each of the two on its own. A refused store
  fails the send; a refused wake-up is logged as a warning, and the send
  succeeds.

  Races: the feature list is read before the batch is sent, and an atServer
  that stops listing the feature in between refuses the flagged batch whole,
  so nothing is stored and the send fails as a refused batch does.
  Replay: nothing new is sent that could be replayed; the flag changes what
  the atServer runs for one authenticated request.
  DoS: the feature list is asked for once a connection and kept. A reply that
  cannot be read is not kept and counts as no features, so it is asked for
  again, and the batch goes without the flag.
  Forgery and impersonation: the batch goes on the client's own authenticated
  connection to its own atServer, which authorizes each command as if it were
  sent alone.

  Scenario: A listing atServer is sent the store and the wake-up as one flagged batch
    Given an atServer that lists batch.abortOnFailure
    When an envelope is sent
    Then its store and wake-up go as one batch:abortOnFailure: request, the store first

  Scenario: A store a listing atServer refuses fails the send, and its wake-up is not run
    Given an atServer that lists batch.abortOnFailure
    When it refuses the store and skips the wake-up
    Then the send throws as a refused put does and the atServer has not run the wake-up

  Scenario: An atServer that does not list the feature is sent the batch with no flag
    Given an atServer that does not list batch.abortOnFailure
    When an envelope is sent
    Then its store and wake-up go as one batch: request with no flag

  Scenario: A wake-up a listing atServer refuses is logged, and the send succeeds
    Given an atServer that lists batch.abortOnFailure
    When it stores the envelope and refuses the wake-up
    Then the send succeeds and the wake-up's refusal is logged as a warning
