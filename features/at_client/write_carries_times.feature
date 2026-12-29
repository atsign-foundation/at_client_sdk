Feature: A write carries the times it names, on every route
  A write names an expiry when the metadata it is given has expiresAt, or a
  ttl (0 included), and names availability when it has availableAt, or a ttb
  (0 included). A write that names neither for one of the two is silent on it,
  and states nothing about it. The call is the instant put or putMeta is
  called, read once from the device's clock.

  Each route is: a device write, a public value put to the atServer, an
  encrypted value put to the atServer, a put with alreadyEncrypted and a put
  with shouldEncrypt false, the last two each to the device and to the
  atServer. A write states its times in the command sent to the atServer, or
  in the record stored on the device.

  An absolute time decides over the relative one, which is worked out from it.
  A ttl above 0 with no expiresAt states an expiry that long after the later of
  the call and the start the same write names, and a ttb above 0 with no
  availableAt states a start that long after the call. Every write states
  updatedAt as the call. createdAt is stated only by the write that creates the
  record: a device write that finds no live record stores it as the call, a
  device write over a record leaves it as it was, and a write to the atServer
  states none. A device with a wrong clock states wrong times.

  Races: a start that passes before the client has set its timer for it, or
  while the client is checking which records have become available, is
  announced when the timer next fires, or not at all if the client stops first.
  After a device sleep that its timers do not count, or a clock set forward, an
  announcement can be late by that long.
  Replay: a re-sent write restates the same instants.
  DoS: a far expiry or start is what ttl and ttb allow.
  Forgery: a writer states times only for records it may already write.
  Impersonation: none; no new party states a time.

  Scenario: A lifetime counts from the call
    # packages/at_client/test/write_times/fresh_key_test.dart
    #   test 'A lifetime counts from the call', once for each route
    Given a fresh key with ttl 1 hour
    When the app puts it at T
    Then the write states expiresAt T + 1 hour and ttl 1 hour

  Scenario: A stated expiry or start is carried
    # packages/at_client/test/write_times/fresh_key_test.dart
    #   test 'A stated expiry or start is carried', once for each route and
    #   for a local: key, with expiresAt alone and with availableAt alone
    # packages/at_client/test/write_times/put_meta_test.dart
    #   the same test for putMeta, as a device write
    Given a fresh key with expiresAt E and no ttl, or availableAt A and no ttb
    When the app puts it
    Then the write states E with the ttl it comes to, or A with the ttb it comes to

  Scenario: A delay and a lifetime
    # packages/at_client/test/write_times/fresh_key_test.dart
    #   test 'A delay and a lifetime', once for each route
    Given a fresh key with ttb 1 hour and ttl 1 hour
    When the app puts it at T
    Then the write states availableAt T + 1 hour and expiresAt T + 2 hours

  Scenario: The caller's times are not changed
    # packages/at_client/test/write_times/fresh_key_test.dart
    #   test 'The caller's times are not changed', once for each route, with
    #   ttl alone and with expiresAt held
    Given a key with ttl 1 hour, or with expiresAt E
    When the app puts it twice
    Then after each put its ttl, ttb, expiresAt and availableAt are as the app left them
    And the second put states an expiry an hour after the second call, or states E

  Scenario: The call's time is stated
    # packages/at_client/test/write_times/fresh_key_test.dart
    #   test 'The call's time is stated', once for each route, and for each
    #   device route over a record that has expired
    Given a key the device holds no live record of
    When the app puts it at T
    Then the write states updatedAt T
    And a device write stores the record with createdAt T
    And a write to the atServer states no createdAt

  Scenario: Putting a key that was read does not extend its life
    # packages/at_client/test/write_times/read_key_test.dart
    #   test 'Putting a key that was read does not extend its life', once for
    #   each route
    # packages/at_client/test/write_times/put_meta_test.dart
    #   the same test for putMeta, as a device write
    Given a record that became available at A and expires at E, and its AtKey as get left it
    When the app puts a new value
    Then the write states availableAt A and expiresAt E
    And the record stays readable

  Scenario: expireAt after a read changes the expiry
    # packages/at_client/test/write_times/read_key_test.dart
    #   test 'expireAt after a read changes the expiry', once for each route
    Given a record expiring at E and its AtKey as get left it
    When the app calls metadata.expireAt(E2) and puts
    Then the write states E2

  Scenario: Changing only ttl after a read changes nothing
    # packages/at_client/test/write_times/read_key_test.dart
    #   test 'Changing only ttl after a read changes nothing', once for each
    #   route, with another ttl and with ttl 0
    Given a record expiring at E and its AtKey as get left it
    When the app sets metadata.ttl to another value, 0 included, and puts
    Then the write states E

  Scenario: Times a get left for createdAt and updatedAt are not sent
    # packages/at_client/test/write_times/read_key_test.dart
    #   test 'Times a get left for createdAt and updatedAt are not sent', once
    #   for each route, and for each device route over a record the device
    #   does not hold
    # packages/at_client/test/write_times/put_meta_test.dart
    #   the same test for putMeta, to the device and to the atServer
    Given a record and its AtKey as get left it
    When the app calls put or putMeta, whatever createdAt and updatedAt the key's metadata holds
    Then the write states updatedAt as the call
    And a device write leaves the stored record's createdAt as it was
    And a write to the atServer states no createdAt

  Scenario: A put of a key whose stated expiry has passed is refused
    # packages/at_client/test/write_times/read_key_test.dart
    #   test 'A put of a key whose stated expiry has passed is refused', once
    #   for each route, with and without a ttl
    # packages/at_client/test/write_times/put_meta_test.dart
    #   the same test for putMeta, to the device and to the atServer
    Given an AtKey whose expiresAt has passed
    When the app puts it
    Then the put is refused and nothing is written

  Scenario: A put of a key whose stated expiry is not after its stated start is refused
    # packages/at_client/test/write_times/read_key_test.dart
    #   the test of this name, once for each route
    # packages/at_client/test/write_times/stated_times_test.dart
    #   the test of this name: an expiry before the start, at the start, and
    #   before the start a ttb comes to
    Given an AtKey whose availableAt is ahead and whose expiresAt is ahead but not after it
    When the app puts it
    Then the put is refused and nothing is written

  Scenario: putMeta on the remote route
    # packages/at_client/test/write_times/put_meta_test.dart
    #   test 'putMeta on the remote route'
    Given a public record expiring at E and its AtKey as get left it
    When the app calls putMeta with useRemoteAtServer
    Then the command states expiresAt E and updatedAt as the call

  Scenario: putMeta keeps an encrypted record readable
    # packages/at_client/test/write_times/put_meta_test.dart
    #   test 'putMeta keeps an encrypted record readable'
    Given an encrypted self record on the atServer, and its AtKey as get left it
    When the app sets metadata.ttr and calls putMeta with useRemoteAtServer
    Then get still returns the original value

  Scenario: neverExpire removes the expiry
    # packages/at_client/test/write_times/removal_and_now_test.dart
    #   test 'neverExpire removes the expiry', once for each route
    Given a stored record expiring at E
    When the app calls metadata.neverExpire() and puts
    Then the write states ttl 0 and no expiresAt
    And the stored record has no expiry

  Scenario: Available now from a device with a fast clock
    # packages/at_client/test/write_times/removal_and_now_test.dart
    #   test 'Available now from a device with a fast clock', once for each
    #   route to the atServer
    Given the device's clock is 5 minutes fast
    When the app puts k with ttb 0 and useRemoteAtServer
    Then the command states ttb 0 and no availableAt, so the atServer serves k at once

  Scenario: An item expires at its stated time
    # packages/at_client/test/write_times/collection_and_events_test.dart
    #   test 'An item expires at its stated time', for a device write and on
    #   the remote route
    Given an item created with availableAt 1 hour ahead and expiresAt 2 hours ahead
    When it is stored
    Then the record expires 2 hours ahead

  Scenario: A write that states a start time ahead announces nothing until then
    # packages/at_client/test/write_times/collection_and_events_test.dart
    #   test 'A write that states a start time ahead announces nothing until then'
    Given a fresh key with availableAt an hour ahead
    When the app puts it as a device write
    Then no update event is emitted for it until that time

  Scenario: A record whose stated start arrives is announced then
    # packages/at_client/test/write_times/collection_and_events_test.dart
    #   test 'A record whose stated start arrives is announced then'
    Given a fresh key with availableAt ahead and no other write
    When that time arrives
    Then one update event is emitted for it

  Scenario: A lifetime or delay too long to state is refused
    # packages/at_client/test/write_times/fresh_key_test.dart
    #   test 'A lifetime or delay too long to state is refused', for a ttl and
    #   a ttb of 10,000 years, about 8.6e15 ms and the largest int, and for an
    #   expiresAt and an availableAt past the year 9999, as a device write and
    #   a remote write
    # packages/at_client/test/write_times/stated_times_test.dart
    #   test 'is refused, for an expiry or a start', at a fixed instant
    Given a key whose ttl or ttb would put the instant past the year 9999, or
      whose expiresAt or availableAt is past it
    When the app puts it
    Then the put is refused and nothing is written, sent or queued

  Scenario: A write's event names the key the app passed
    # packages/at_client/test/write_times/collection_and_events_test.dart
    #   test 'A write's event names the key the app passed', for a PublicKey,
    #   a SelfKey and a SharedKey, and for two puts of one key at once
    Given a typed key
    When the app puts it, puts its metadata, and puts it with a start ahead
    Then the key of each event emitted equals the app's key

  Scenario: A record pulled by sync is stored with the store's own times
    # packages/at_client/test/write_times/collection_and_events_test.dart
    #   test 'A record pulled by sync is stored with the store's own times'
    Given a record the atServer sends, whose metadata names an updatedAt and an
      expiresAt
    When it is stored
    Then neither is asserted to the key store

  Scenario: A typed key is written under the name it gives itself
    # packages/at_client/test/write_times/typed_keys_test.dart
    #   test 'A typed key is written under the name it gives itself', for each
    #   key type at_commons declares and an app's own, with put and putMeta, on
    #   the device and to the atServer
    Given a key of some AtKey type
    When the app puts it, or puts its metadata
    Then the record written is the one the key names

  Scenario: A key renamed while its putMeta is under way is written under its first name
    # packages/at_client/test/write_times/put_meta_test.dart
    #   test 'A key renamed while its putMeta is under way is written under its
    #   first name', on the device and to the atServer
    Given a putMeta of a key that has not ended
    When the app renames the key object
    Then the record written is the one the key named at the call

