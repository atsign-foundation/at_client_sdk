Feature: A sync push states the times the device holds
  A push of a whole record states its stored ttl and ttb, and its updatedAt,
  expiresAt and availableAt, so the atServer counts no time from the push. It
  states createdAt only for a record not edited since the device created it. A
  push of metadata alone states no time.

  Forgery and impersonation: the device states the times on its own
  authenticated connection, as a direct write does.
  Replay: a retried push states the same times.
  Race: putting a key that get returned restates the expiry it held, as a direct
  write does.
  DoS: none new.

  Scenario: A late push does not move the times
    # packages/at_client/test/sync_push_states_times_test.dart
    #   test 'A late push does not move the times', on the in-memory, Hive and
    #   SQLite stores, as each test below
    Given a device put k with a ttl and a start delay at T, and the write waited
      before it was pushed
    When the device syncs
    Then the pushed command states the stored updatedAt, availableAt and
      expiresAt

  Scenario: A synced write states what a direct write states
    # packages/at_client/test/sync_push_states_times_test.dart
    #   test 'A synced write states what a direct write states'
    Given one put of k made local-first and then synced, and the same put made
      directly to the atServer
    When the two commands are compared
    Then they state the same expiry, start and updated time fields

  Scenario: Control: a write that names no time pushes no expiry and no start
    # packages/at_client/test/sync_push_states_times_test.dart
    #   test 'Control: a write that names no time pushes no expiry and no start'
    Given k has no expiry on the device
    When the app puts k with a new key naming no time and the device syncs
    Then the pushed command states updatedAt and no ttl, ttb, expiresAt or
      availableAt

  Scenario: Control: removing an expiry reaches the atServer
    # packages/at_client/test/sync_push_states_times_test.dart
    #   test 'Control: removing an expiry reaches the atServer'
    Given k expires at E on both sides
    When the app puts k with neverExpire and the device syncs
    Then the pushed command states ttl 0 and no expiresAt

  Scenario: A device's own write survives its pull-back, whatever its clock says
    # packages/at_client/test/sync_push_states_times_test.dart
    #   test 'A device's own write survives its pull-back, whatever its clock
    #   says'
    Given a device whose clock is two minutes ahead of the atServer's put k with
      a ttl of 60 seconds
    When it pushes k and the next sync round pulls k back
    Then the device still holds k with the expiry it stored, and no deletion
      event is emitted for k

  Scenario: A device's own write with a start delay is not hidden by its pull-back
    # packages/at_client/test/sync_push_states_times_test.dart
    #   test 'A device's own write with a start delay is not hidden by its
    #   pull-back'
    Given a device put k with a start delay, pushed it after a wait, and k is
      available on the device
    When the next sync round pulls k back
    Then get still returns its value and no deletion event is emitted for k

  Scenario: A record created on this device is pushed with its creation time
    # packages/at_client/test/sync_push_states_times_test.dart
    #   test 'A record created on this device is pushed with its creation time'
    Given a device created k at C and has not edited it since
    When the device syncs
    Then the pushed command states createdAt C

  Scenario: Control: an edit of an existing record pushes no creation time
    # packages/at_client/test/sync_push_states_times_test.dart
    #   test 'Control: an edit of an existing record pushes no creation time'
    Given a device holds k, created earlier
    When the app puts a new value for k and the device syncs
    Then the pushed command states no createdAt
