Feature: An own write's content key is filed under one name

  Within one atSign, every own write at a namespace level shares that
  level's current content key, whether the value is addressed as x.todos@alice
  or as @alice:x.todos@alice, which is what a notify to the client's own
  atSign carries. The key travels to the atSign's other enrollments in a
  record sealed to the namespace key, and that record now has one name for
  an own write, <ckKid>.__ck.todos@alice, whichever form of value cut the
  key. at_client 4.2.0 named it after the value that cut the key, so a key
  cut by an @alice: value was filed at @alice:<ckKid>.__ck.todos@alice, and
  another enrollment whose first read was of the other form could not find
  it.

  A reader looks for the record under that one name only, so a key at_client
  4.2.0 filed under the @alice: name is not read.

  An enrollment still on at_client 4.2.0 looks only under the name its
  value's form gives, so it does not open an @alice: value, such as a
  notification to its own atSign, whose key an upgraded writer cut: a
  notification it cannot open is dropped. Every enrollment of an atSign that
  exchanges own values at a namespace key upgrades together.

  Shares are unchanged: a value alice shares with bob is still filed at
  @bob:<ckKid>.__ck.todos@alice, with alice's sibling copy beside it.

  Asking which scheme a value was received under (schemeOf) on an
  enrollment that holds nothing of it locally reads the record from the
  atServer. For a record of alice's own atSign it now asks under the
  record's own name, which at_client 4.2.0 did not: it asked for the
  @alice: name, so it missed own values, own content keys filed without a
  recipient, and sibling copies. The atServer serves an own record by its
  own name only while it is live, so an own value that has expired or is
  not yet live is reported as not available, as one that does not exist is,
  and never as legacy. Another atSign's records are read as before.

  Races: each enrollment cuts and files its own keys, so two enrollments
  never write one record name; a value addressed @alice: still waits for
  its key's record as any own write does.
  Replay: nothing new crosses the wire. An atServer could go on serving a
  record a rotation deleted, as it could before.
  DoS: no new lookups; a reader asks under one name, as before.
  Forgery and impersonation: only an enrollment of alice that may write the
  namespace, or her atServer, can write the record, and a key's id is a
  hash of its bytes, so a record carrying other bytes never serves as the
  key a value cites.

  In these scenarios x.todos@alice and y.todos@alice are read from their
  string form: their namespace field is todos, and the rest of the name is
  their key.

  Background:
    Given alice's enrollment E1 at pqActive, granted todos rw, and alice advertising a key at todos
    And a second enrollment E2 of alice, granted todos rw, holding the private of that key and no content key yet

  Scenario: A put and then a notify to alice's own atSign both open on another enrollment
    Given E1 puts x.todos@alice, and then notifies alice with @alice:y.todos@alice, under one content key
    When E2 opens the notification before it reads x.todos@alice
    Then E2 opens the notification
    And E2 reads x.todos@alice

  Scenario: A notify to alice's own atSign and then a put both open on another enrollment
    Given E1 notifies alice with @alice:y.todos@alice, and then puts x.todos@alice, under one content key
    When E2 reads x.todos@alice before it opens the notification
    Then E2 reads x.todos@alice
    And E2 opens the notification

  Scenario: The record's name follows the level, not the verb
    Given E1 puts @alice:y.todos@alice, and then puts x.todos@alice, under one content key
    When E2 reads x.todos@alice first, and then @alice:y.todos@alice
    Then E2 reads both

  Scenario: An own write files its content key under one name
    When E1 notifies alice with @alice:y.todos@alice under a new content key
    Then the key is filed at <ckKid>.__ck.todos@alice
    And nothing is filed at @alice:<ckKid>.__ck.todos@alice

  Scenario: A content key that is not filed is still reported unavailable
    Given x.todos@alice citing a content key filed nowhere
    When E2 reads x.todos@alice
    Then E2 is told the content key is not yet available, as before

  Scenario: Rotating out a content key deletes its record
    Given the current content key at todos filed at <ckKid>.__ck.todos@alice
    When E1 rotates it, deleting the one it replaces
    Then nothing is left at <ckKid>.__ck.todos@alice
    And the rotation succeeds and its successor is current

  Scenario: A share's content key is filed as before
    Given bob advertising a key at todos
    When E1 shares @bob:x.todos@alice
    Then the key is filed at @bob:<ckKid>.__ck.todos@alice, with alice's sibling copy at <ckKid>.__ck.todos@alice

  Scenario: Another enrollment reports the scheme of alice's own live values from the atServer
    Given E1 puts x.todos@alice and @alice:y.todos@alice under a content key filed at todos
    And E2 holds none of these records locally
    When E2 asks which scheme each value was received under
    Then each answer names the provider the value was sealed with and the algorithm its content key was sealed with

  Scenario: Another enrollment reports the scheme of an own content key from the atServer
    Given a content key filed at <ckKid>.__ck.todos@alice
    And E2 holds none of it locally
    When E2 asks which scheme a value citing that key was received under
    Then the answer names the algorithm that key was sealed with

  Scenario: The sharer's other enrollment reports the scheme of a share from its sibling copy
    Given bob advertising a key at todos
    And E1 shares @bob:x.todos@alice, filing alice's sibling copy at <ckKid>.__ck.todos@alice
    And E2 holds none of these records locally
    When E2 asks which scheme @bob:x.todos@alice was sent under
    Then the answer names the algorithm the sibling copy was sealed with

  Scenario: Another enrollment reports an own legacy value as legacy
    Given E1 puts x.todos@alice encrypted the legacy way
    And E2 holds nothing of it locally
    When E2 asks which scheme x.todos@alice was received under
    Then the answer is legacy

  Scenario: An own value that is expired or not yet live is reported unavailable, never legacy
    Given x.todos@alice sealed under a content key, and either expired or not yet live
    And E2 holds nothing of it locally
    When E2 asks which scheme x.todos@alice was received under
    Then E2 is told the record is not available, as for a value that does not exist
    And it is never told the value is legacy

  Scenario: A content key that cannot be read leaves the algorithm unknown, and says so
    Given x.todos@alice citing a content key filed nowhere
    When E2 asks which scheme x.todos@alice was received under
    Then the answer names the value's provider and no algorithm
    And an info line names the content key record that could not be read
