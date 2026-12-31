Feature: Post-quantum writes carry a marker older at_client releases skip

  at_client 3.3.1 to 3.11, which some older NoPorts daemons run, try a
  notification from another Atsign as a legacy value when the sender also
  holds a legacy shared key with them. A post-quantum value then fails to
  decrypt, their monitor connection drops, and requests that arrive before
  it reconnects are lost. A put reaches them the same way, since the
  atServer notifies the recipient of a shared record.

  Every write at_client seals with a post-quantum provider, a notification,
  a put or a content key's conveyance, now carries a public key hash those
  releases compare before decrypting: the algorithm sha512 and the constant
  value post-quantum-not-legacy, which no digest can equal. They find it
  does not match their own key, log that the public key has changed, and
  skip the value.

  It does not cover at_client releases before 3.3.1, which do not compare the
  hash; a notification from the daemon's own Atsign, which those releases
  open without comparing it; a notification through an atServer older than
  3.1.1, which passes no hash on; or a value from a sender that sets no
  marker, such as at_client 4.0 to 4.2. at_client 3.12 and later are not
  affected.

  The atServer keeps a record's previous public key hash and provider id
  when an update carries none, so the marker stays on a record later
  rewritten unencrypted, or by a legacy writer that sets neither, such as
  at_client 3.3.0 or earlier. at_client 3.3.1 to 3.12 then refuse that
  legacy value as a changed public key, and 3.13 and later read it as
  post-quantum and cannot open it. Such a rewrite is unusual, and at_client
  4.x legacy writes to another Atsign set their own hash and provider id,
  which replace them.

  Races: none; the marker is fixed and set where the provider is stamped.
  Replay: nothing new crosses the wire that was not there before; the value
  is constant and secret-free.
  DoS: an old daemon logs one error per marked value it is sent for each of
  its subscriptions that decrypts, and keeps its connection; values from
  senders that set no marker are not covered.
  Forgery and impersonation: the marker authenticates nothing and grants
  nothing; anyone who can write the record can already set any hash, and
  at_client 3.14 and later ignore it on a post-quantum value.

  Background:
    Given alice's client at pqActive, granted todos rw, and bob advertising a key at todos

  Scenario: A post-quantum notification carries the marker
    When alice's client notifies @bob:x.todos@alice sealed post-quantum
    Then the notification carries the public key hash post-quantum-not-legacy with the algorithm sha512

  Scenario: A post-quantum notification sent without a notify request carries the marker
    When alice's client sends @bob:x.todos@alice through the notification service's send, sealed post-quantum
    Then the notification carries the public key hash post-quantum-not-legacy with the algorithm sha512

  Scenario: A post-quantum put carries the marker
    When alice's client puts @bob:x.todos@alice sealed post-quantum
    Then the record carries the public key hash post-quantum-not-legacy with the algorithm sha512

  Scenario: A post-quantum put with the default routing carries the marker
    Given alice at pqActive, with the default local-first routing
    When alice's client puts a value shared with bob
    Then the record in its local storage carries the marker as its public key hash
    And the update that sync sends to the atServer carries it too

  Scenario: A content key's conveyance carries the marker
    When alice's client files a content key for bob at todos
    Then the conveyance record carries the public key hash post-quantum-not-legacy with the algorithm sha512

  Scenario: A legacy write carries its real public key hash
    Given alice's client at legacy
    When it notifies @bob:x.todos@alice
    Then the notification carries the hash of bob's legacy encryption public key, as before

  Scenario: A write that falls back to legacy carries its real public key hash
    Given bob advertising no key at todos, and alice's client allowed to fall back to legacy
    When alice's client notifies @bob:x.todos@alice
    Then the notification carries the hash of bob's legacy encryption public key, not the marker

  Scenario: An unencrypted write carries no public key hash
    When alice's client notifies @bob:x.todos@alice unencrypted
    Then the notification carries no public key hash

  Scenario: The current at_client opens a marked notification and reads a marked record
    Given bob's client at pqActive
    When bob's client receives the marked notification of @bob:x.todos@alice, and reads the marked record
    Then it opens both, and reports the scheme each was sealed with

  Scenario: An old NoPorts daemon keeps its monitor when post-quantum traffic reaches it from another atSign
    Given a NoPorts daemon on at_client 3.3.1 to 3.11, on bob's atSign
    And alice holding a legacy shared key with bob
    When alice's client sends bob's atSign post-quantum notifications and puts
    Then the daemon's monitor stays connected, and it answers requests sent meanwhile
