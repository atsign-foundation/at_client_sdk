Feature: schemeOf tells how a value was protected without reading its value

  schemeOf(key) answers from the key's own metadata when it carries
  appMetadata, and otherwise from the stored record's, local storage first
  and then its owner's atServer. For a value sealed with a content key it
  reads the algorithm from the record that conveyed that key.

  A key the app built whose sharer is not an Atsign names no content key
  record, so schemeOf reports the algorithm as unknown, as it does for a
  content key id that cannot form a record name, and throws nothing.

  Only the calling app, with a key it built by hand, or a dropped connection
  can supply the bad input or win a race here, and no other party gains
  anything, so nothing is built against forgery, impersonation, replay or
  DoS.
  Races: none new; each answer is read from one record at one moment.
  Replay: nothing new crosses the wire.
  DoS: none new; a key whose sharer is not an Atsign is answered without a
  lookup.
  Forgery and impersonation: nothing new is read.

  Scenario: schemeOf on a post-quantum value whose key names a malformed sharer reports the algorithm as unknown
    Given a key whose sharedBy is "@bo@b", naming no recipient, whose metadata says it was sealed with a content key
    When the app asks schemeOf for it
    Then it answers with that provider and no key algorithm or suite
    And it logs that the content key's record cannot be named
    And it throws nothing
