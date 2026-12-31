Feature: an app states a record's expiry or start as an absolute time
  Metadata.expireAt and availableFrom set an absolute time and leave ttl, ttb,
  expiresAt and availableAt agreeing at the call, turning a ttl or ttb held
  alone into its absolute time; neverExpire removes the expiry. The Metadata
  class dartdoc says what released at_client versions send.

  Races, replay, DoS, forgery and impersonation: none: these change fields on
  an object the app already owns; nothing comes from another party.

  Scenario: `expireAt` states the expiry.
    Given a `Metadata`
    When the app calls `expireAt(t)` with a time an hour ahead in any time zone
    Then `expiresAt` is `t` in UTC and `ttl` is the milliseconds from now to `t`

  Scenario: `expireAt` on a key that was read.
    Given a `Metadata` holding `ttl` 7 days and an `expiresAt` 3 days ahead
    When the app calls `expireAt` with a time 1 day ahead
    Then both fields say 1 day

  Scenario: `expireAt` counts `ttl` from the start time.
    Given `availableAt` 1 hour ahead
    When the app calls `expireAt` with a time 3 hours ahead
    Then `ttl` is 2 hours

  Scenario: `expireAt` refuses an empty lifetime.
    Given any `Metadata`
    When the app calls `expireAt` with a time less than a millisecond after the later of now and `availableAt`
    Then an `ArgumentError` is thrown and no field changes

  Scenario: `availableFrom` states the start.
    Given a `Metadata`
    When the app calls `availableFrom(t)` with a time an hour ahead
    Then `availableAt` is `t` in UTC and `ttb` is the milliseconds from now to `t`

  Scenario: `availableFrom` with a time not ahead means now.
    When the app calls `availableFrom` with now or a past time
    Then `availableAt` is that time and `ttb` is 0

  Scenario: `availableFrom` keeps `ttl` matching a stated expiry.
    Given `expireAt` was called with a time 3 hours ahead
    When the app calls `availableFrom` with a time 1 hour ahead
    Then `ttl` is 2 hours and `expiresAt` is unchanged

  Scenario: `availableFrom` refuses a start that leaves no lifetime.
    Given `expiresAt` 1 hour ahead
    When the app calls `availableFrom` with that time or a later one
    Then an `ArgumentError` is thrown and no field changes

  Scenario: `neverExpire` removes the expiry.
    Given a `Metadata` holding `ttl` and `expiresAt`
    When the app calls `neverExpire()`
    Then `ttl` is 0 and `expiresAt` is null

  Scenario: `availableFrom` keeps a lifetime given as `ttl`.
    Given a `Metadata` with `ttl` 2 hours and no `expiresAt`
    When the app calls `availableFrom` with a time 3 hours ahead
    Then `expiresAt` is 5 hours ahead and `ttl` is 2 hours

  Scenario: `expireAt` honours a start given as `ttb`.
    Given a `Metadata` with `ttb` 2 hours and no `availableAt`
    When the app calls `expireAt` with a time 3 hours ahead
    Then `availableAt` is 2 hours ahead and `ttl` is 1 hour
    And `expireAt` with a time 1 hour ahead is refused with an `ArgumentError`, changing nothing

  Scenario: `expireAt` brings a stale `ttb` into line.
    Given `availableAt` 1 hour ahead and `ttb` 24 hours
    When the app calls `expireAt` with a time 3 hours ahead
    Then `ttb` is 1 hour and `ttl` is 2 hours

  Scenario: `availableFrom` refuses a `Metadata` whose expiry has passed
    Given a `Metadata` whose `expiresAt` has passed
    When the app calls `availableFrom` with now or a past time
    Then an `ArgumentError` is thrown and no field changes

  Scenario: A lifetime or delay too long to state is refused
    Given a `Metadata` whose `ttl` or `ttb` would put the instant past the year 9999
    When the app calls `expireAt` or `availableFrom`
    Then an `ArgumentError` is thrown and no field changes
    And so it is for either call with a time past the year 9999
    And the last instant of the year 9999 is accepted

  Scenario: A time before the year 0 is refused
    Given a `Metadata`
    When the app calls `availableFrom` or `expireAt` with a time in the year -5
    Then an `ArgumentError` naming the time is thrown and no field changes
    And the first instant of the year 0 is accepted as a start

  Scenario: A held time the protocol cannot state is refused
    Given a `Metadata` whose `expiresAt` or `availableAt` was assigned directly to a time before the year 0 or past the year 9999
    When the app calls the method that leaves that time in place
    Then an `ArgumentError` naming the held time is thrown and no field changes
    And the method that replaces that time succeeds
