Feature: A namespace key's mint lock is released once its turn is done

  Before minting or rotating a key of its own atSign at a namespace, a
  client takes the atSign's mint lock for that namespace, an immutable
  record with a ttl that the atServer refuses to create twice. at_client
  4.2.0 never released it: the ttl did, two minutes plus a budget per
  enrollment it conveys to, up to 15 minutes. So when the enrollment that
  signed the published key was revoked, superseded or removed within that
  time, every client of the atSign was refused a new key until the lock
  expired, and other atSigns could not seal to that namespace meanwhile.

  The client holding the lock now deletes it when its turn ends without an
  error, whether it published a key or found nothing to do. It deletes
  only while at least 60 seconds of its lease are left, by its own elapsed
  time and by the wall clock, and only after reading the lock and finding
  that it still names this client's take (its enrollment and a nonce
  drawn for that take). The
  atServer deletes an immutable record unconditionally, so a delete that
  arrived after the lock expired could otherwise remove the lock a later
  client took; the margin and the check keep that from happening. A turn
  that fails leaves the lock to its ttl, as before, so a client that keeps
  failing does not keep trying.

  A rotation decides what to supersede before it takes the lock. It now
  reads the published key again once it holds the lock, and stands down if
  that key has changed, so two clients that both saw a revocation do not
  both rotate. A client still on at_client 4.2.0 does not read again, so
  beside one that released early it can rotate once more: an extra key and
  conveyance, nothing exposed.

  This applies to namespace keys only. The signing root's mint lock, which
  is already much shorter, and every other use of a server lock, such as an
  RPC request's, are unchanged.

  Races: the lock still admits one client at a time; releasing it early
  ends the cooldown that also stopped a second rotation, which the re-read
  under the lock now stops instead. A delete held up past the margin can
  still land late; the margin is sized so that an ordinary delete lands
  long before the lock would expire.
  Replay: nothing new crosses the wire beyond one read and one delete of
  the client's own lock.
  DoS: one read and one delete per mint. An enrollment of alice that may
  write the namespace can already create, delete or hold this lock, and
  overwrite the advertisement; nothing here gives it more.
  Forgery and impersonation: the lock's value names a holder but proves
  nothing; only alice's enrollments and her atServer can write it, and each
  can already refuse or replace the key outright.

  Background:
    Given alice's client at pqActive, granted sshnp rw, and a mint lock ttl of 2 minutes

  Scenario: A client releases the lock once it has published a key
    Given nothing is published at sshnp for alice
    When alice's client mints and publishes alice's key at sshnp
    Then it deletes the mint lock after the key is published
    And another client of alice can take the lock at once

  Scenario: A client that finds a key already published releases the lock
    Given another client publishes alice's key at sshnp after this client looked and before it took the lock
    When alice's client takes the lock and finds that key published and verifying
    Then it adopts that key, mints nothing and deletes the mint lock

  Scenario: Too little of the lease left by elapsed time, and the lock is kept
    Given alice's client publishes a key with less than 60 seconds of its lease left by its own elapsed time
    Then it does not delete the mint lock, which expires with its ttl

  Scenario: Too little of the lease left by the wall clock, and the lock is kept
    Given alice's client publishes a key with more than 60 seconds of its lease left by its own elapsed time
    But less than 60 seconds before the lock expires by the wall clock
    Then it does not delete the mint lock

  Scenario: A lock that no longer names this client is not deleted
    Given alice's client publishes a key with more than 60 seconds of its lease left
    But the mint lock it reads names another client
    Then it deletes nothing

  Scenario: A failed turn keeps the lock to its ttl
    Given alice's client takes the lock and its mint fails before the key is published
    Then the mint lock is not deleted, and the failure is reported as before

  Scenario: A lock that cannot be read or deleted leaves the mint successful
    Given alice's client publishes a key
    But reading or deleting the mint lock fails
    Then the mint returns the published key, and the lock is left to its ttl with a warning

  Scenario: A revoked signer no longer blocks the atSign's other clients
    Given alice's client minted and published her key at sshnp a minute ago, and released the lock
    And the enrollment that signed that key has since been revoked
    When another client of alice starts and needs her key at sshnp
    Then it takes the lock and mints a new key at once, without being refused

  Scenario: A rotation whose key was replaced while it waited stands down
    Given alice's client decided to rotate the key published at sshnp
    And another client replaced that key before this client took the lock
    When alice's client takes the lock
    Then it mints nothing, releases the lock, and reports that the rotation did not happen because the key it meant to replace was already replaced

  Scenario: A rotation whose key is unchanged goes ahead
    Given alice's client decided to rotate the key published at sshnp
    When it takes the lock and the same key is still published
    Then it mints and publishes a successor, and then releases the lock

  Scenario: The signing root's mint lock is still released only by its ttl
    When alice's client mints her signing root
    Then it does not delete the signing root's mint lock

  Scenario: An enrollment granted one namespace releases its mint lock when its mint finishes
    Given the virtual environment, and an enrollment of an Atsign there granted read-write on one namespace only
    When it mints that namespace's key on a two-minute lock
    Then the lock record is gone from the atServer when the mint returns
    And a rotation of that namespace's key by the same enrollment follows at once
