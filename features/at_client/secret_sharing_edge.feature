Feature: Secret sharing on a client the SDK built

  A client's secret-sharing instance is the one AtClientSecretSharing.forClient
  returns for it. The client's stop ends what that instance runs, and each
  enrollment's client has its own.

  Races: a stop during a sweep, during a check of a member's key package,
  before a send, before startListening and before sweepOnce; the other party is
  the application itself or a slow network.
  Replay: a wake-up delivered again, by the atServer or a monitor replay, under
  a sender and id the client's notification service still remembers starts no
  further sweep; one it no longer remembers, or one under a new id, starts one
  more sweep of the client's own atServer.
  DoS: any Atsign that names one of the client's key-package ids in a
  notification's key costs the client one sweep of its own atServer for each
  new notification: a scan, and a read of each envelope listed that no other
  sweep has claimed. A sweep that fails is tried again at the next periodic
  one.
  Forgery: an envelope whose signature does not verify against its sender's
  _apsk, checked by a real client; the bad input comes from another enrollment
  of the Atsign.
  Impersonation: covered by the scenarios where a payload names a namespace its
  envelope was not signed for, where two enrollments of one Atsign each get
  their own instance, and where an excluded enrollment is sent nothing.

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

  Scenario: Given a listening instance, when client.stop() completes, then its sweep timer is cancelled
    Given a listening instance
    When client.stop() completes
    Then its sweep timer is cancelled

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

  Scenario: Given an envelope on the atServer from another enrollment of the same Atsign, when sweepOnce reads the atServer, then it returns 1 and a delete for that record reaches the atServer
    Given an envelope on the atServer from another enrollment of the same Atsign
    When sweepOnce reads the atServer
    Then it returns 1
    And a delete for that record reaches the atServer

  Scenario: Given an envelope in the client's local store only, when sweepOnce() runs, then it is consumed and the atServer is not asked to scan
    Given an envelope in the client's local store only
    When sweepOnce() runs
    Then it is consumed
    And the atServer is not asked to scan

  Scenario: Given an envelope whose signature does not verify against its sender's _apsk, when swept, then nothing is handed on, no delete is sent and a warning names the envelope
    Given an envelope whose signature does not verify against its sender's _apsk
    When swept
    Then nothing is handed on
    And no delete is sent
    And a warning names the envelope

  Scenario: Given an envelope signed for wavi whose secret payload names the namespace other, when swept, then secretStore holds the secret under wavi and nothing under other
    Given an envelope signed for wavi whose secret payload names the namespace other
    When swept
    Then secretStore holds the secret under wavi
    And nothing under other

  Scenario: Given a client whose start-up started the envelope listener and no call from the app, when a matching wake-up arrives, then the envelope is read from the atServer, verified and handed on
    Given a client whose start-up started the envelope listener and no call from the app
    When a matching wake-up arrives
    Then the envelope is read from the atServer
    And verified and handed on

  Scenario: Given a listening instance, when the app replaces the client's SDK sync service, then a matching wake-up starts one remote sweep and an envelope the new service reports starts a local one
    Given a listening instance
    When the app replaces the client's SDK sync service
    Then a matching wake-up starts one remote sweep
    And an envelope the new service reports starts a local one

  Scenario: Given a registered instance on a real client, when it shares a secret with another enrollment's key package, then the stored value is the signed envelope, not encrypted again, and no command carries the secret in clear
    Given a registered instance on a real client
    When it shares a secret with another enrollment's key package
    Then the stored value is the signed envelope, not encrypted again
    And no command carries the secret in clear

  Scenario: Given wake-ups on, when an envelope is sent, then the record and its wake-up both last seven days, and the wake-up carries isEncrypted false and no value
    Given wake-ups on
    When an envelope is sent
    Then the record and its wake-up both last seven days
    And the wake-up carries isEncrypted false and no value

  Scenario: Given two other enrollments listed for a namespace, when a secret is pushed with one of them in excludeEnrollmentIds, then only the other gets an envelope
    Given two other enrollments listed for a namespace
    When a secret is pushed with one of them in excludeEnrollmentIds
    Then only the other gets an envelope
