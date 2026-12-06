Feature: Post-quantum writes carry a marker older at_client releases skip

  at_client 3.4 to 3.13, which older NoPorts daemons run, read every
  notification to their atSign as if it were sealed the legacy
  way. Given a post-quantum value from another atSign whose sender also
  holds a legacy shared key with them, they decrypt post-quantum bytes with
  that key, which throws an error their notification loop does not catch,
  and their monitor connection drops: requests that arrive meanwhile are
  lost. A put reaches them the same way, since the atServer notifies the
  recipient of a shared record.

  Every write at_client seals with a post-quantum provider, a notification,
  a put or a content key's conveyance, now carries a public key hash those
  releases check before decrypting: the algorithm sha512 and the constant
  value post-quantum-not-legacy, which no digest can equal, since a digest
  is hex. They find it does not match their own key, throw an error they do
  catch, log it, and skip the value, and the monitor stays up. Each such
  value logs a "public key has changed" error on the old daemon, beside the
  notification that names the marker.

  It cannot help two cases, which the NoPorts upgrade guide covers: at_client
  3.1 to 3.3, which do not check the hash, and a notification from the
  daemon's own atSign, which those releases open by another path that
  checks nothing. at_client 3.14 and every 4.x release read a post-quantum
  value by its provider and never look at this hash.

  The atServer keeps a record's previous public key hash when an update
  carries none, so the marker stays on a record later rewritten unencrypted
  or by a legacy writer that sets no hash; such a rewrite is unusual, and
  at_client 4.x legacy writes set their own hash, which replaces it.

  Races: none; the marker is fixed and set where the provider is stamped.
  Replay: nothing new crosses the wire that was not there before; the value
  is constant and secret-free.
  DoS: an old daemon logs one error per marked value it is sent, where it
  used to drop its connection.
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
    Given a NoPorts daemon on at_client 3.13 or earlier, from 3.4, on bob's atSign
    And alice holding a legacy shared key with bob
    When alice's client sends bob's atSign post-quantum notifications and puts
    Then the daemon's monitor stays connected, and it answers requests sent meanwhile
