Feature: asking whether an Atsign has published a namespace key at exactly one namespace

  CryptoRuntime.advertisesKeyAt asks the atServer for the Atsign's published
  advertisement, past local storage and the key ring's cache, and verifies
  what it finds as that Atsign's. True means it is there, false means the
  atServer says there is none, and anything else throws. At this client's own
  Atsign, an advertisement that does not verify also reads as none.

  Race: the call is a read; a key published just after is found by the next
  ask.
  Replay and forgery: the advertisement is verified as the Atsign's before the
  answer is true.
  DoS: one lookup of the advertisement per call, plus what verifying one that
  is there reads; nothing is stored for a namespace with no key; the dartdoc
  says each call is a round trip.
  Impersonation: a cut network makes the call throw, never answer false.

  Scenario: a key published at exactly that namespace
    Given @bob has published a namespace key at fleet.atsc
    When @alice asks whether @bob advertises a key at fleet.atsc
    Then the answer is true

  Scenario: a key only at a broader namespace
    Given @bob has published a namespace key at atsc and none at fleet.atsc
    When @alice asks whether @bob advertises a key at fleet.atsc
    Then the answer is false

  Scenario: the atServer could not be asked
    Given the lookup of @bob's key at fleet.atsc fails with anything but "no such record"
    When @alice asks whether @bob advertises a key at fleet.atsc
    Then the call throws that failure and does not answer false

  Scenario: an advertisement that is not @bob's
    Given the record at fleet.atsc does not verify as @bob's
    When @alice asks whether @bob advertises a key at fleet.atsc
    Then the call throws and does not answer false

  Scenario: a key withdrawn since it was last fetched
    Given @alice fetched @bob's key at fleet.atsc a minute ago
    And @bob's atServer now says there is none
    When @alice asks whether @bob advertises a key at fleet.atsc
    Then the answer is false

  Scenario: canSealTo is unchanged
    Given the lookup of @bob's key at fleet.atsc fails
    When @alice asks canSealTo for @bob at fleet.atsc
    Then the answer is false, as before

  Scenario: A share requiring a namespace advertisesKeyAt has since found is sealed there
    Given @alice's client found no key for todos.demos at @bob less than 30 seconds ago
    And @bob has since published one
    When the app asks advertisesKeyAt and is answered true
    Then @alice's next share requiring todos.demos is sealed to that key

  Scenario: A namespace key its owner has withdrawn is dropped when the atServer no longer has it
    Given this client has cached the advertisement of @bob's key at a namespace
    And @bob has since removed that advertisement
    When advertisesKeyAt for @bob and that namespace answers false
    Then the cached advertisement is dropped
    And the next share to @bob at that namespace does not seal to the withdrawn key

  Scenario: An advertisement that could not be read leaves the cache as it was
    Given this client has cached the advertisement of @bob's key at a namespace
    When advertisesKeyAt for @bob and that namespace throws because the atServer could not be reached
    Then the cached advertisement is still held
