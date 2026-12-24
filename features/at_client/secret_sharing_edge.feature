Feature: Secret sharing on a client the SDK built

  A client's secret-sharing instance is the one AtClientSecretSharing.forClient
  returns for it. The client's stop ends what that instance runs, and each
  enrollment's client has its own.

  Races: a stop during a sweep, during a check of a member's key package,
  before a send, before startListening and before sweepOnce; the other party is
  the application itself or a slow network.
  Replay: none applies; these scenarios change no library code and add no way to
  deliver an envelope.
  DoS: none applies; these scenarios change no library code and add no work a
  sender could drive.
  Forgery: none applies; no scenario here supplies an input another party could
  make up.
  Impersonation: one enrollment handed another's instance.

  Scenario: Given a client the SDK built, when an app calls AtClientSecretSharing.forClient with its own persistence and null publicKeyCacheSettings, then it gets the instance the client already uses, with the five-minute cache and no persistence
    Given a client the SDK built
    When an app calls AtClientSecretSharing.forClient with its own persistence and null publicKeyCacheSettings
    Then it gets the instance the client already uses
    And the instance has the five-minute cache and no persistence

  Scenario: Given a client that was stopped and a new one built for the same Atsign, when forClient is called on the new one, then it gets a new instance that startListening accepts
    Given a client that was stopped
    And a new one built for the same Atsign
    When forClient is called on the new one
    Then it gets a new instance
    And startListening accepts it

  Scenario: Given a listening instance, when client.stop() completes, then its sweep timer is cancelled and the keys are not loaded again
    Given a listening instance
    When client.stop() completes
    Then its sweep timer is cancelled
    And the keys are not loaded again

  Scenario: Given a listening instance on a client with app-supplied sync and notification services, when client.stop() completes, then the wake-up stream has no listener and the sync listener is removed
    Given a listening instance on a client with app-supplied sync and notification services
    When client.stop() completes
    Then the wake-up stream has no listener
    And the sync listener is removed

  Scenario: Given a sweep of the atServer whose read of the first of two envelopes is unanswered, when client.stop() is called, then sweepOnce throws StoppedException and the second envelope is never asked for
    Given a sweep of the atServer whose read of the first of two envelopes is unanswered
    When client.stop() is called
    Then sweepOnce throws StoppedException
    And the second envelope is never asked for

  Scenario: Given a stopped client whose instance holds a key, when startListening is called, then it throws StoppedException and sets up no periodic sweep
    Given a stopped client whose instance holds a key
    When startListening is called
    Then it throws StoppedException
    And sets up no periodic sweep

  Scenario: Given a stopped client whose instance holds no key, when sweepOnce is called, then it throws StoppedException
    Given a stopped client whose instance holds no key
    When sweepOnce is called
    Then it throws StoppedException

  Scenario: Given a registered instance on a stopped client, when sendEnvelope is called, then it throws StoppedException and nothing more is stored or notified
    Given a registered instance on a stopped client
    When sendEnvelope is called
    Then it throws StoppedException
    And nothing more is stored or notified

  Scenario: Given a request waiting for a member's _apsk to check their key package, when client.stop() is called, then requestSecretsFromNamespace throws StoppedException and sends no envelope
    Given a request waiting for a member's _apsk to check their key package
    When client.stop() is called
    Then requestSecretsFromNamespace throws StoppedException
    And sends no envelope

  Scenario: Given a registered instance, when register is called again, then it holds the same key and saveApkamKeys is not called again
    Given a registered instance
    When register is called again
    Then it holds the same key
    And saveApkamKeys is not called again

  Scenario: Given two live clients of one Atsign under two enrollments, when forClient is called on each and one client is stopped, then each has its own instance and secret store, and the other goes on listening
    Given two live clients of one Atsign under two enrollments
    When forClient is called on each
    And one client is stopped
    Then each has its own instance and secret store
    And the other goes on listening
