Feature: A client sweeps its store as records expire and become available

  A client keeps one timer for the next record in its store to expire and one
  for the next to become available. It arms them when it starts and after each
  sweep, and the write of a record with a ttl arms the expiry timer. A device
  write with an availableAt still ahead announces no update and arms the
  availability timer, as a data event does; the announcement at that time arms
  the expiry timer. A pending availability timer is kept when the next start in
  the store is later than its time, or there is none; otherwise the timer is
  made again. So deleting its record, or moving that record's start later,
  leaves it pending unless another record's start is no later, and if it fires
  it announces nothing for that record. The client sweeps the store when either
  timer fires, and stop() cancels both. The records are the client's own
  store's: a ttl or an availableAt arrives with a record the client wrote or
  synced.

  Races: a client that stops while an expiry sweep is in flight is left with
  no timer armed; a data event that arrives as a record becomes available does
  not stop that record's timer announcing it.
  Replay: a record already available when the client starts is not announced
  again.
  DoS: an expiry sweep that removes nothing, or fails, while an expired record
  remains arms a timer lasting 30 seconds.
  Forgery: cannot arise here; the sweeps sign and verify nothing, and send
  nothing to anyone.
  Impersonation: cannot arise here; no party is authenticated, and a record
  removed on expiry is removed on this device only.

  Scenario: Given a running client, when a record with a ttl is written, then a timer is armed for its expiry and stopping the client cancels it
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a running client, when a record with a ttl is written, then a timer is armed for its expiry and stopping the client cancels it'
    Given a running client
    When a record with a ttl is written
    Then one timer is armed, lasting until the record expires
    And stopping the client cancels it

  Scenario: Given a record already expired, when the client's own expiry timer fires, then the record is deleted as expired and nothing is queued for sync
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a record already expired, when the client's own expiry timer fires, then the record is deleted as expired and nothing is queued for sync'
    Given a record in the client's store that has already expired
    When the client's own expiry timer fires
    Then the record is removed from the store
    And a DataDeleted event says it expired
    And nothing is queued for sync

  Scenario: Given an expired record its store refuses to remove, when a sweep removes nothing, then it arms a timer lasting 30 seconds
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given an expired record its store refuses to remove, when a sweep removes nothing, then it arms a timer lasting 30 seconds'
    Given an expired record that the store refuses to remove
    When the client sweeps
    Then the record is still in the store
    And the sweep arms a timer lasting 30 seconds

  Scenario: Given two expired records and a store that refuses to remove one, when a sweep removes the other, then it arms a timer lasting no time at all
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given two expired records and a store that refuses to remove one, when a sweep removes the other, then it arms a timer lasting no time at all'
    Given two expired records
    And a store that refuses to remove one of them
    When a sweep removes the other
    Then the record that remains is still in the store
    And the sweep arms a timer lasting no time at all

  Scenario: Given a store that fails to list its expired records and holds an expiry already past, when the client sweeps, then it arms a timer lasting 30 seconds
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a store that fails to list its expired records and holds an expiry already past, when the client sweeps, then it arms a timer lasting 30 seconds'
    Given a store that fails to list its expired records
    And whose next expiry is already past
    When the client sweeps
    Then the sweep arms a timer lasting 30 seconds

  Scenario: Given a record whose availableAt has passed, when the client sweeps twice, then the record is announced once
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a record whose availableAt has passed, when the client sweeps twice, then the record is announced once'
    Given a record that reached the store with its availableAt already past
    When the client sweeps for newly available records, and then again
    Then one DataUpdated event announces it

  Scenario: Given a client started over a store holding a record whose availableAt has passed, when it sweeps, then that record is not announced
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a client started over a store holding a record whose availableAt has passed, when it sweeps, then that record is not announced'
    Given a store holding a record whose availableAt has passed
    And a client started over that store
    When the client sweeps for newly available records
    Then no event announces that record
    And a record that reached the store after the start, its availableAt already past, is announced

  Scenario: Given a record whose availableAt is still to come, when the client arms its availability timer, then the timer lasts until then and stopping the client cancels it
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a record whose availableAt is still to come, when the client arms its availability timer, then the timer lasts until then and stopping the client cancels it'
    Given a record in the client's store whose availableAt is still to come
    When the client arms its availability timer
    Then the timer lasts until a millisecond past that time
    And stopping the client cancels it

  Scenario: Given a record whose availableAt is still to come, when the client arms its availability timer, then the timer lasts at least a millisecond longer than the time left
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a record whose availableAt is still to come, when the client arms its availability timer, then the timer lasts at least a millisecond longer than the time left'
    Given a record in the client's store whose availableAt is still to come
    When the client arms its availability timer
    Then the timer lasts at least a millisecond longer than the time left until then

  Scenario: Given an availability timer armed for a record, when its availableAt has passed and the timer fires, then the record is announced
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given an availability timer armed for a record, when its availableAt has passed and the timer fires, then the record is announced'
    Given a record in the client's store whose availableAt is still to come
    And an availability timer armed for it
    When the record's availableAt is in the past and the timer fires
    Then one DataUpdated event announces the record

  Scenario: Given an availability timer due for a record, when the client writes a visible record, then the first record is announced when the timer fires
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given an availability timer due for a record, when the client writes a visible record, then the first record is announced when the timer fires'
    Given an availability timer whose record has reached its availableAt, the timer not yet run
    And a second record whose availableAt is a day ahead
    When the client writes a visible record
    And the timer fires
    Then a DataUpdated event announces the visible record, and then one announces the first

  Scenario: Given an availability timer armed for a record, when the client writes a visible record, then the timer is made again for the time now left
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given an availability timer armed for a record, when the client writes a visible record, then the timer is made again for the time now left'
    Given an availability timer armed for a record whose availableAt is still to come
    When the client writes a visible record
    Then one timer is pending, lasting the time left at that write

  Scenario: Given an availability timer armed for a record, when the record is deleted, then the timer stays pending and announces nothing when it fires
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given an availability timer armed for a record, when the record is deleted, then the timer stays pending and announces nothing when it fires'
    Given an availability timer armed for a record whose availableAt is still to come
    When the record is deleted
    Then the timer stays pending
    And when it fires no record is announced and no availability timer is left pending

  Scenario: Given an availability timer armed for a record, when the client writes a record with an earlier availableAt, then a timer for the earlier time replaces it
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given an availability timer armed for a record, when the client writes a record with an earlier availableAt, then a timer for the earlier time replaces it'
    Given an availability timer armed for a record
    When the client writes a record with an earlier availableAt
    Then one timer is pending, lasting until a millisecond past the earlier time

  Scenario: Given a running client, when a sync pull stores a record whose availableAt is still to come, then no availability timer is armed
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a running client, when a sync pull stores a record whose availableAt is still to come, then no availability timer is armed'
    Given a running client
    When a sync pull stores a record whose availableAt is still to come
    Then no timer is armed for it

  Scenario: Given a client with an expiry sweep in flight, when the client stops before the sweep finishes, then no timer is armed
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a client with an expiry sweep in flight, when the client stops before the sweep finishes, then no timer is armed'
    Given a client whose expiry sweep is reading when to run next
    When the client is stopped and the sweep then finishes
    Then no timer is armed

  Scenario: Given a store holding a record already expired, when a client starts over it, then the record is deleted
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a store holding a record already expired, when a client starts over it, then the record is deleted'
    Given a store holding a record that has already expired
    When a client starts over it
    Then the record is removed from the store

  Scenario: Given a store holding a record whose availableAt is still to come, when a client starts over it, then its availability timer is armed for that time
    # packages/at_client/test/keystore_timers_client_edge_test.dart
    #   test 'Given a store holding a record whose availableAt is still to come, when a client starts over it, then its availability timer is armed for that time'
    Given a store holding a record whose availableAt is still to come
    When a client starts over it
    Then one timer is armed, lasting until a millisecond past that time
