Feature: A collection create with an id checks the store before writing

  AtCollection.create with an explicit id asks the store whether that id is
  held, so a create refuses an id the store already holds. The check and the
  write are not atomic, so two concurrent creates of one id can both pass the
  check, and the later write wins. The check is a metadata lookup: when it
  fails, the create fails too, with the lookup's own cause, rather than
  guessing that the id is free or held. An item deleted or expired elsewhere
  is created again, because the check reads the store and not this process's
  seen-id cache.

  # Threats. Each answer names the scenario that holds it.
  #
  # Race: a check that fails is not treated as "absent", so a create whose
  #   existence check failed writes nothing and cannot overwrite a concurrent
  #   writer: "create with an id does not overwrite when the existence check
  #   fails". The check and the write are not atomic: two creates of the same
  #   id that both pass the check both write, and the last write wins. This
  #   change adds no reservation; callers that can race on one id serialize
  #   those creates themselves.
  # Replay: create reads the store each time instead of the seen-id cache, so
  #   an id left in the cache by an earlier create does not replay an
  #   already-exists refusal after the item was deleted elsewhere: "create
  #   with an id succeeds after the item was deleted elsewhere".
  # DoS: one create with an id makes one metadata probe, local then atServer
  #   at most, and only the atServer under remoteOnly, and a failed probe
  #   stops before any write, so a failing lookup cannot be retried in a
  #   write loop: "create with an id does not overwrite when the existence
  #   check fails", "a remoteOnly create with an id asks only the atServer".
  # Forgery: the probe reads metadata only and never a value, so a forged or
  #   undecodable record cannot choose whether an id is free: "create with an
  #   id does not overwrite when the existence check fails".
  # Impersonation: the probe asks only for this collection's own key,
  #   `<id>.<namespace>@<self>`, so another atSign's item cannot make a
  #   create succeed or fail on its behalf: "create with an id does not
  #   overwrite when the existence check fails".

  Scenario: create with an id does not overwrite when the existence check fails
    Given an item "i1" held only on the atServer
    And a metadata lookup of "i1" sent to the atServer fails with a timeout
    When create is called with the id "i1"
    Then the create rejects with that timeout, not a StateError
    And no put is made and the atServer still holds the original item
    And the only key asked about is "i1.todos.demo@alice"

  Scenario: a remoteOnly create with an id asks only the atServer
    Given a client whose remoteLocalPref is remoteOnly
    And an item "i1" held on the atServer
    When create is called with the id "i1"
    Then only the atServer is asked about "i1", and the create is refused because the id is held there

  Scenario: create with an id succeeds after the item was deleted elsewhere
    Given an item "i1" created through the collection
    And the item is deleted elsewhere while the seen-id cache still holds it
    When create is called with the id "i1"
    Then the metadata lookup is made and the create writes the item

  Scenario: an upsert of an id outside the new-id pattern whose existence check fails is refused as before
    Given a metadata lookup of "legacy+id" sent to the atServer fails with a timeout
    When upsert is called with the id "legacy+id"
    Then the upsert rejects with an ArgumentError saying the atServer could not be checked, and nothing is written

  Scenario: create with an id whose local lookup fails surfaces that failure
    Given an item "i1" in local storage
    And a local metadata lookup of "i1" fails for a reason other than absence
    When create is called with the id "i1"
    Then the create rejects with that failure, not a StateError, and writes nothing

  Scenario: a failed lookup is rethrown with the stack it was thrown on
    Given a metadata lookup of "i1", local or at the atServer, fails on a known stack
    When create is called with the id "i1"
    Then the create rejects with the failure on that same stack, including when a StateError is wrapped in an AtClientException

  Scenario: create with an id whose atServer lookup fails with a StateError is wrapped in an AtClientException
    Given a metadata lookup of "i1" sent to the atServer fails with a StateError
    When create is called with the id "i1"
    Then the create rejects with an AtClientException naming the id and the lookup's message, not a StateError
    And no put is made
