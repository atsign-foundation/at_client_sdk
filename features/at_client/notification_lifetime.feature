Feature: How a notification states its lifetime
  An ephemeral notification states how long it lives as a relative ttln,
  never as an absolute expiry, so its delivery does not depend on the sending
  device's clock. Every other notification states an absolute expiry. The
  client does not ask the atServer what it supports before sending.

  Races: none; an ephemeral lifetime is worked out from the caller's
  expiration alone.
  Replay: only the sender's own authenticated connection can send the command
  again, and it could send a new one.
  DoS: an ephemeral notification lives two minutes at most, capped by the
  client and by the atServer on its own clock.
  Forgery and impersonation: none; no new party states a lifetime.

  Scenario: An ephemeral notification states a relative lifetime
    When the app sends an ephemeral notification with an expiration of one minute
    Then the notify command carries ttln:60000 and eph, and no eAtn

  Scenario: An ephemeral notification's lifetime is capped at two minutes
    When the app sends an ephemeral notification with an expiration of fifteen minutes
    Then the notify command carries ttln:120000 and eph, and no eAtn

  Scenario: An ephemeral notification whose expiration is zero or negative lives one millisecond
    Given an app sends an ephemeral notification with an expiration of zero, or of a negative duration
    When the client builds the notify
    Then it says ttln:1 before eph, and no eAtn

  Scenario: An ephemeral notification from a device with a slow clock is the same command
    Given a device whose clock is ten minutes slow
    When the app sends an ephemeral notification with an expiration of one minute
    Then the notify command carries ttln:60000 and eph, and no eAtn

  Scenario: An ordinary notification states an absolute expiry
    When the app sends a notification that is not ephemeral, with an expiration of one hour
    Then the notify command carries an eAtn one hour after the call, and no ttln

  Scenario: A notification is sent without asking the atServer what it supports
    Given a client that has just connected
    When the app sends a notification
    Then the first command the client sends for it is the notify
