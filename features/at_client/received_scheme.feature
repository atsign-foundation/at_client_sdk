Feature: schemeOf tells how a value was protected without reading its value

  schemeOf(key) answers from the key's own metadata when it carries
  appMetadata, and otherwise from the stored record's, local storage first
  and then its owner's atServer. For a value sealed with a content key it
  reads the algorithm from the record that conveyed that key.

  A value another Atsign shared with this client is held locally under its
  cached: name, cached:@alice:report.todos@bob, whether the app's key names
  only the sharer or this client too. schemeOf asks for that copy before it
  asks the atServer, and does not ask for it for a key that is public or
  local or names another recipient.

  A key the app built that names no recipient, whose sharer is not an Atsign
  and whose metadata says it was sealed with a content key, names no content
  key record, so schemeOf reports the algorithm as unknown, as it does for a
  content key id that cannot form a record name, and throws nothing.

  The content key record of a value at_client 4.0 to 4.2 wrote to its own
  Atsign may be filed under a name addressed to that Atsign. Only a value of
  this client's own Atsign can have one, so schemeOf looks for that name only
  then.

  Only the calling app, with a key it built by hand, or a dropped connection
  can supply the bad input or win a race here, and no other party gains
  anything, so nothing is built against forgery, impersonation, replay or
  DoS.
  Races: none new; each answer is read from one record at one moment.
  Replay: nothing new crosses the wire.
  DoS: a key with no metadata for a value shared with this client, whose
  record local storage does not hold, costs one more local read before the
  atServer is asked. For a value another Atsign shared, a content key record
  held nowhere costs one fewer local read and one fewer lookup on the
  atServer.
  Forgery and impersonation: the cached copy is the copy of the record bob
  shared with alice that her client already holds, which only bob or an
  atServer could have written.

  Scenario: schemeOf answers for a received value from the cached copy, with the atServer out of reach
    Given bob shared report.todos with alice, and alice's client holds the cached copy
    And alice's atServer cannot be reached
    When alice's app asks schemeOf for a key it built itself, naming bob as the sharer and carrying no metadata
    Then it answers with the scheme the cached copy records
    And it asks the atServer nothing

  Scenario: schemeOf still asks the atServer when local storage holds no copy
    Given bob shared report.todos with alice, and alice's client holds no copy of it
    When alice's app asks schemeOf for a key naming bob as the sharer and carrying no metadata
    Then it asks bob's atServer for the record's metadata, as it does today

  Scenario: schemeOf on a post-quantum value whose key names a malformed sharer reports the algorithm as unknown
    Given a key whose sharedBy is "@bo@b", naming no recipient, whose metadata says it was sealed with a content key
    When the app asks schemeOf for it
    Then it answers with that provider and no key algorithm or suite
    And it logs that the content key's record cannot be named
    And it throws nothing

  Scenario: schemeOf for a value another Atsign shared looks only for the record addressed to this client
    Given bob shared report.todos with alice, sealed with a content key, and alice's client does not hold that key's record
    When alice's app asks schemeOf for a key naming only bob as the sharer
    Then it looks for the content key record bob addressed to alice
    And it never looks for a record addressed from bob to bob
