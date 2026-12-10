Feature: A conveyed key the key store cannot save is kept for the next start

  Another enrollment of the atSign conveys a key to this one in an envelope:
  a namespace key's private half, or the signing root's private half. The
  client files the key in its key store, the WrittenAtKeysIo the application
  gave it, and then deletes the envelope. When the key store cannot save the
  key, the client keeps the envelope, and the next start files the key from
  it, with no other enrollment needed. A key the client refuses, because it
  does not match what the atSign publishes, is not kept.

  Races: the client handles a kept envelope once per start, and a second
  client of the same enrollment that finds it too files the same key, which
  the key store already holds. Replay: a kept envelope is verified again, like
  any other, before its key is filed, and filing a key the key store already
  holds changes nothing. DoS: a key store that never saves keeps an envelope
  until its ttl ends, seven days, and the save is tried again at each start
  and, when a read misses an advertised namespace key, at most every few
  seconds, for a kept signing root as well; only the atSign's own enrollments
  can address an envelope to this one, and they already hold more. Forgery and
  impersonation: keeping an envelope accepts nothing new; the checks on its
  signer and on the key it carries are the same as before.

  Scenario: A conveyed namespace key the key store cannot save is kept
    Given a pqActive client whose key store fails every save
    When an envelope arrives conveying a namespace key's private half, and the client sweeps it
    Then the envelope is not deleted, and the client logs that it kept it because the key store could not save the key

  Scenario: A conveyed signing root the key store cannot save is kept
    Given a fully privileged pqActive client whose key store fails every save
    When an envelope arrives conveying the signing root's private half, and the client sweeps it
    Then the envelope is not deleted, and the client logs that it kept it because the key store could not save the key

  Scenario: The next start files a kept key without asking another enrollment
    Given an envelope kept because the key store could not save the namespace key it conveys
    When the client starts again with a key store that saves, and no other enrollment of the atSign is online
    Then the namespace key's private half is in the key store, and the envelope is deleted

  Scenario: A conveyed key the client refuses is not kept
    Given a pqActive client whose key store saves
    When an envelope arrives conveying a namespace key's private half that does not derive the generation it names, and the client sweeps it
    Then nothing is filed, and the envelope is deleted

  Scenario: A conveyed signing root is kept when the published root cannot be read
    Given a fully privileged pqActive client whose read of the atSign's published signing root fails
    When an envelope arrives conveying the signing root's private half, and the client sweeps it
    Then the envelope is not deleted, and the client logs that it kept it because it could not read the published root
