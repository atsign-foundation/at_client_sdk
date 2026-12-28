Feature: A content key's age and grace count from when it was cut

  A content key's age decides when the rotation policy replaces it, and a
  superseded key is collected once its grace is over. Both count from the
  cut time the key's conveyance states, cutAt, never from the record's
  createdAt: a store dates a record it received by sync from its arrival,
  which would make an old key look new.

  A conveyance that names its cutter, cutBy, and states no cutAt, as the
  3.15.0-rc3 pre-release wrote, is never collected. A current key whose
  conveyance states no cutAt is not resumed: a fresh key replaces it.

  Races: a key's age does not depend on whether sync brings its record
  before or after the first write after a restart.
  Replay: an old copy of a record states the same cutAt.
  DoS, forgery and impersonation: a false cutAt needs write access to the
  Atsign's own namespace, whose holder can already read and delete the
  record, whether it states a past time or one far ahead. A
  resume reads only this Atsign's own record, and a collection pass skips
  every other Atsign's.

  Scenario: A pulled key keeps its age
    Given this enrollment's current content key was cut 400 days ago
    And its conveyance reached this store by a pull today
    When the client restarts and writes twice to that destination
    Then the rotation policy is handed the conveyance's cutAt
    And the default policy replaces the key

  Scenario: Local and remote reads agree
    Given a conveyance whose local createdAt, atServer createdAt and cutAt are three different times
    When the key is resumed from local storage, and separately from the atServer
    Then both hand the policy cutAt

  Scenario: Control
    Given the key was cut an hour ago
    When the client restarts and writes twice
    Then no fresh key is cut

  Scenario: The grace ignores the record's date
    Given a superseded, uncited key whose successor's cutAt is 9 days ago
    And whose records' createdAt is today
    When a pass runs
    Then the key is collected
    But with the successor's cutAt 7 days ago and createdAt 30 days ago, it is kept

  Scenario: A conveyance with cutBy and no cutAt is kept
    Given a conveyance with cutBy and no cutAt, and createdAt 30 days ago
    And nothing citing it and the 8-day grace
    When a pass runs
    Then it is not deleted

  Scenario: A current key with no recorded cut time is replaced
    Given this enrollment's current content key has a conveyance with no cutAt
    When the client restarts and writes to that destination
    Then a fresh key is cut and used
    And the old conveyance is not deleted
