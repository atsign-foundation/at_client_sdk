Feature: Orphan clean-up does nothing

  cleanupOrphans() and the cleanupOrphansOnCreation option remove nothing and
  ask the atServer nothing. Deleting an item with cascade removes the deleter's
  own sub-items under it, and an open sub-collection removes its atSign's own
  sub-items when its parent's delete arrives. Sub-items left after their parent
  is gone stay until they expire.

  Races: none; the sweep deletes nothing.
  Replay: none; nothing received is read or acted on.
  DoS: opening a collection does not wait on the atServer for a sweep.
  Forgery and impersonation: none; nothing received is read or acted on.

  Scenario: cleanupOrphans on a collection removes nothing
    Given alice's store holds a note "n1" under the item "t1" of "todos"
    And neither alice's store nor the atServer holds "t1"
    When alice runs cleanupOrphans on "todos"
    Then the result is empty
    And "n1" is still in alice's store
    And no delete is queued for the atServer
    And the atServer is asked nothing

  Scenario: cleanupOrphans on a sub-collection removes nothing
    Given alice's store holds a note "n1" under the item "t1" of "todos"
    And neither alice's store nor the atServer holds "t1"
    When alice runs cleanupOrphans on the "notes" sub-collection of "t1"
    Then the result is empty
    And "n1" is still in alice's store
    And the atServer is asked nothing

  Scenario: Opening a collection with cleanupOrphansOnCreation removes nothing and does not wait on the atServer
    Given alice's store holds a note "n1" under the item "t1" of "todos"
    And alice's store does not hold "t1"
    And the atServer cannot be reached
    When alice opens "todos" with cleanupOrphansOnCreation
    Then the collection opens
    And "n1" is still in alice's store
    And the atServer is asked nothing
