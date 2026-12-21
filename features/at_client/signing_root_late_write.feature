Feature: Signing root: a publish with no reply never loses the root

  The record decides which root is the atSign's, and the keyfile never
  forgets a root private. A client never decides from one read that a pair
  it minted is dead while its own publish may still land, and it never signs
  with a root the record does not advertise.

  When a root publish fails and reading the record back finds no root, the
  minted pair is kept, so the next start publishes it again or uses it
  once the record lists it as active. On every start a client files again, as
  active, a root private it holds only as dead or retired when the record
  lists that root as active. A root private the record lists as retired, or
  does not list, stays as it is. The root signing key is withheld while its
  public half matches no active entry on the record, and while the record
  cannot be read.

  "Fully privileged client" means a client of the atSign's own fully
  privileged enrollment, on a post-quantum posture, with a keyfile it can
  write. "No reply" means the publish's read times out, or its connection
  is lost, after the command may have been sent.

  Races: the record decides, and the keyfile keeps every private, so the
  order in which a late write, the read-back and other clients' mints land
  does not decide the outcome.
  Replay: a root publish cannot be replayed through TLS.
  DoS: nothing new. A refused publish is retried once per start with the
  same pair, not a fresh one each time.
  Forgery and impersonation: a client adopts a private only when the
  atSign's own record advertises its public half. Only the atServer or a
  client of this atSign with write access can change that record, and such
  a client already holds more than this would give it.

  Scenario: A publish with no reply that lands later is adopted at the next start
    Given an atSign with no signing root
    And a fully privileged client mints a root and publishes it
    And the publish gets no reply, and reading the record back finds no root
    When the publish then lands on the atServer
    And the client starts again
    Then the client signs root links with that root
    And the atSign's other fully privileged enrollments can get its private from this client

  Scenario: A publish with no reply that never lands is published again at the next start
    Given a fully privileged client minted a root whose publish got no reply and never landed
    When the client starts again
    Then it publishes the same root it kept, not a new one
    And it signs root links with it

  Scenario: A late write over another client's root ends with every enrollment on the advertised root
    Given client A's publish of its root gets no reply
    And client B, another fully privileged enrollment of the same atSign and not its primary enrollment, then mints and publishes its own root
    And B links its own keys, and the keys of enrollment C, which is not fully privileged, under B's root
    When A's publish lands afterwards, replacing B's root on the atServer
    And A, B and C each start again, in any order
    Then A and B sign root links with A's root
    And B no longer signs with its own root
    And every key of A, B and C walks to A's root again

  Scenario: A client that saw another root sets its pair aside until the record decides
    Given client A's publish gets no reply, client B publishes its own root and links keys under it, and A's read-back finds B's root
    When A's publish lands afterwards
    And A, B and C each start again, in any order
    Then A and B sign root links with A's root
    And every key of A, B and C walks to A's root again

  Scenario: A root private the record advertises is adopted again, even when no active root private is held
    Given a keyfile that holds the private of the atSign's advertised root only as dead
    And it holds no active root private
    And the record lists that root as active
    When the client starts
    Then it holds that private as active again
    And it signs root links with it

  Scenario: A root private the record does not list as active is never adopted again
    Given a keyfile that holds a dead root private
    And the record lists that root as retired, or does not list it
    When the client starts
    Then the private stays dead
    And the client does not sign with it

  Scenario: A client never signs with a root the record does not advertise
    Given a client holds an active root private whose public half the record does not advertise
    When it is asked for the root signing key
    Then it gives none

  Scenario: A client that cannot read the record signs with no root
    Given a client holds an active root private
    And reading the record fails
    When it is asked for the root signing key
    Then it gives none
    And it does not ask the atSign's other enrollments for the root

  Scenario: A start that cannot set aside a root private the record does not list offers no root private
    Given a fully privileged client holds an active root private whose public half the record does not advertise
    And an update of its keyfile fails
    When the client starts
    Then it offers the atSign's other enrollments no root private that start
    And it still offers them the namespace keys it holds

  Scenario: A publish the atServer refuses is tried again with the same pair (control)
    Given a fully privileged client's root publish is refused by the atServer
    When the client starts again
    Then it publishes the same pair again, not a new one

  Scenario: A publish that succeeds is used at once (control)
    Given a fully privileged client mints a root and the publish succeeds
    Then the client signs root links with it
    And the atSign's other fully privileged enrollments are sent its private

  Scenario: Two clients that mint together publish one root (control)
    Given two fully privileged clients of one atSign start together with no root published
    Then exactly one root is published
    And both end signing root links with it
