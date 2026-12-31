Feature: A write that goes straight to the atServer does not cite a content key while its record is still waiting in this client's sync queue

  A write at a namespace level reuses that level's current content key. A
  local-first put files the key's record in local storage, and sync pushes
  it to the atServer later. A notification, or a put sent straight to the
  atServer, that reused that key could reach another enrollment, or the
  recipient, before the record did: the reader found no key and dropped the
  notification for good.

  Before a write that goes straight to the atServer reuses a content key, the
  client asks its own sync queue whether that key's record is still waiting
  to be pushed. If it is, the write does not go out citing a key the atServer
  lacks. Local-first writes are unchanged and still work offline.

  Races: the sync queue is this client's own; sync pushing the record between
  the check and the write costs at most one unneeded step. A rotation racing
  such a write: the write is sealed under the key whose record it wrote, even
  if the rotation has made another current, and is refused, unsent, if the
  rotation deletes that key; the rotation's delete waits for a write of the
  record already under way, so it reaches the atServer after that write.
  Replay: nothing new crosses the wire beyond a record that would have crossed
  it anyway.
  DoS: at most one extra write per content key a local-first write cut.
  Forgery and impersonation: the only new input is this client's sync queue,
  and whoever holds it already holds the keys.

  Background:
    Given alice's enrollment E1 at pqActive, granted todos rw, and alice advertising a key at todos
    And a second enrollment E2 of alice, granted todos rw, holding the private of that key
    And E1's sync has not run since its last write

  Scenario: A notify straight after a local-first put opens on another enrollment
    When E1 puts x.todos@alice local-first and then notifies @alice:y.todos@alice
    Then E2 opens the notification before E1's sync runs

  Scenario: A put to the atServer straight after a local-first put opens on another enrollment
    When E1 puts x.todos@alice local-first and then puts y.todos@alice straight to the atServer
    Then E2 reads y.todos@alice before E1's sync runs

  Scenario: A notify to bob straight after a local-first share opens for bob
    Given bob advertising a key at todos
    When E1 puts @bob:x.todos@alice local-first and then notifies @bob:y.todos@alice
    Then bob opens the notification before E1's sync runs

  Scenario: The same holds after the writer restarts before its sync runs
    When E1 puts x.todos@alice local-first, restarts, and then notifies @alice:y.todos@alice
    Then E2 opens the notification before E1's sync runs

  Scenario: Once the key's record has reached the atServer, a notify reuses the key as before
    Given E1 put x.todos@alice local-first and its sync has pushed the key's record
    When E1 notifies @alice:y.todos@alice
    Then the notification cites the same content key and nothing more is written

  Scenario: Local-first writes still work offline
    Given E1 has no connection to its atServer
    When E1 puts x.todos@alice and then y.todos@alice local-first
    Then both writes succeed and both values open on E1

  Scenario: The push fails
    When E1 puts x.todos@alice local-first, loses its connection to its atServer, and then notifies @alice:y.todos@alice
    Then the notification is not sent, and the key's record is still waiting in E1's sync queue
    And the notify, which still asks the atServer for the notification's status, throws the error that ask meets

  Scenario: The key was retired by a rotation
    When E1 puts x.todos@alice local-first, then notifies @alice:y.todos@alice, and while the key's record is being written to the atServer E1 rotates the content key at todos, deleting the one it replaces
    Then the notify fails with an AtEncryptionException saying the key was retired by a rotation, and is not sent
    And once E1's sync has run, the old key's record is not on the atServer

  Scenario: Sealed under the outgoing key
    When E1 puts x.todos@alice local-first, then notifies @alice:y.todos@alice, and while the key's record is being written to the atServer E1 rotates the content key at todos without deleting the old one
    Then E2 opens the notification, which is sealed under the key whose record E1 wrote

  Scenario: The key is no longer held
    When E1 puts x.todos@alice local-first, then notifies @alice:y.todos@alice, and E1's sync sees the key's record deleted before the notification is sealed
    Then the notify fails with an AtEncryptionException saying E1 no longer holds the key, and is not sent

  Scenario: send throws that the content key's record could not be written, and sends nothing
    Given E1 reuses a content key whose record is waiting in its sync queue
    And E1 has lost its connection to its atServer
    When E1 calls NotificationService.send
    Then send throws an AtClientException saying the content key's record could not be written
    And the notification is not sent
