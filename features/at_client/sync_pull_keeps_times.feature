Feature: A record pulled by sync keeps the times the atServer states
  A sync entry states a record's createdAt, updatedAt, availableAt and
  expiresAt. The device stores the times the entry states, and counts a ttl or
  ttb from the pull only when the entry states no expiresAt or availableAt
  beside it. An entry that states neither a ttl nor an expiresAt leaves the
  device's record with no expiry, and an entry that states ttb 0 leaves it with
  no availableAt. An entry whose expiresAt has passed is not stored, and
  removes the device's copy as an expiry does.

  Forgery and impersonation: the times arrive from the Atsign's own atServer on
  the authenticated connection, as the value does.
  Replay: a re-pulled entry states the same times.
  Race: a pull of a key with a local write waiting is handled as before.
  DoS: four more short strings parsed per entry.

  Scenario: A pulled record keeps the atServer's times
    # packages/at_client/test/sync_pull_keeps_times_test.dart
    #   test 'A pulled record keeps the atServer's times', on the in-memory,
    #   Hive and SQLite stores
    Given the atServer's sync entry for k states createdAt C, updatedAt U,
      availableAt A and expiresAt E
    When the device pulls it
    Then the stored record's createdAt, updatedAt, availableAt and expiresAt are
      C, U, A and E

  Scenario: A record that is already available is not hidden again
    # packages/at_client/test/sync_pull_keeps_times_test.dart
    #   test 'A record that is already available is not hidden again'
    Given the atServer's k has a start delay of 30 seconds and became available
      30 minutes ago
    When a device pulls it
    Then get returns its value at once

  Scenario: A pulled copy expires when the atServer's does
    # packages/at_client/test/sync_pull_keeps_times_test.dart
    #   test 'A pulled copy expires when the atServer's does'
    Given the atServer's k has one minute left of a one hour ttl
    When a device pulls it
    Then the device's copy expires at the atServer's expiresAt

  Scenario: A device's own write, pulled back, is not taken away
    # packages/at_client/test/sync_pull_keeps_times_test.dart
    #   test 'A device's own write, pulled back, is not taken away'
    Given a device put k with a start delay, the write was pushed, and k is
      available on the device and on the atServer
    When the next sync round pulls k back
    Then get still returns its value and no deletion event is emitted for k

  Scenario: Editing a pulled record does not lengthen its life
    # packages/at_client/test/sync_pull_keeps_times_test.dart
    #   test 'Editing a pulled record does not lengthen its life'
    Given a device pulled k with six days left of a seven day ttl
    When the app gets k, puts it with a new value naming no time, and the device
      syncs
    Then the pushed command states the remaining ttl, about six days

  Scenario: Control: a pull replaces, it does not keep
    # packages/at_client/test/sync_pull_keeps_times_test.dart
    #   test 'Control: a pull replaces, it does not keep'
    Given the device's k expires at E and the atServer's entry for k states no
      expiry
    When the device pulls it
    Then the device's k has no expiry

  Scenario: A pulled record with no start delay is available at once
    # packages/at_client/test/sync_pull_keeps_times_test.dart
    #   test 'A pulled record with no start delay is available at once'
    Given the atServer's entry for k states ttb 0 and an availableAt two seconds
      ahead of the device's clock
    When the device pulls it
    Then get returns its value at once, the stored record has no availableAt,
      and no deletion event is emitted for a k the device already held

  Scenario: A pulled entry that has already expired removes the device's copy
    # packages/at_client/test/sync_pull_keeps_times_test.dart
    #   test 'A pulled entry that has already expired removes the device's copy'
    #   test 'A pulled entry that has already expired is not stored'
    #   test 'Control: a pulled entry that has not yet expired is stored'
    Given the atServer's sync entry for k states an expiresAt that has passed
    When the device pulls it
    Then no record for k is stored and no update event is emitted
    And when the device already held k, its copy is removed and one deletion
      event is emitted for k
