Feature: Sub-items stay while their parent item is held

  Background:
    Given alice has a collection on the default event source
    And alice has an item "t1" in it

  Scenario Outline: Removing a recipient keeps the owner's sub-items
    Given "t1" is shared with bob
    And alice has the "notes" sub-collection of "t1" open
    And it holds a note of alice's own and a note shared with bob
    When alice removes bob with <verb>
    Then both notes are still in alice's store
    And no delete of either note is queued for the atServer

    Examples:
      | verb             |
      | update           |
      | updateSharedWith |

  Scenario: A recipient removal made on another of the owner's devices keeps the owner's sub-items
    Given "t1" is shared with bob
    And alice has the "notes" sub-collection of "t1" open, holding a note
    When sync brings the delete of bob's copy of "t1" from the atServer
    Then the note is still in alice's store
    And no delete of it is queued for the atServer

  Scenario: Scheduling an item for later keeps the owner's sub-items
    Given alice has the "notes" sub-collection of "t1" open, holding a note
    When alice updates "t1" with an availableAt one hour ahead
    Then "t1" leaves alice's live query
    And the note is still in alice's store
    And no delete of it is queued for the atServer

  Scenario: Scheduling a shared item for later keeps the sub-items a recipient added
    Given bob holds alice's item "t1"
    And bob has the "notes" sub-collection of "t1" open, holding a note of bob's own
    When alice's update of "t1" with an availableAt one hour ahead reaches bob's device
    Then bob's note is still in bob's store
    And no delete of it is queued for the atServer

  Scenario: Deleting an item still deletes the sub-items a recipient added
    Given bob holds alice's item "t1"
    And bob has the "notes" sub-collection of "t1" open, holding a note of bob's own
    When alice's delete of "t1" reaches bob's device
    Then bob's collection emits CItemDeleted for "t1"
    And bob's note is deleted

  Scenario: Deleting an item with cascade still deletes the owner's sub-items
    Given alice has the "notes" sub-collection of "t1" open, holding a note
    When alice deletes "t1" with cascade
    Then alice's collection emits CItemDeleted for "t1"
    And the note is deleted

  Scenario: Removing a recipient keeps the owner's sub-items when the parent has not reached this device's store
    Given alice's client reads from the atServer only
    And alice has an item "t2" shared with bob that sync has not yet pulled to this device
    And alice has the "notes" sub-collection of "t2" open, holding a note
    When sync brings the delete of bob's copy of "t2" before it brings "t2"
    Then the note is still on the atServer
    And no delete of it is sent to the atServer

  Scenario: Deleting an item still deletes the sub-items a recipient added on a client that reads from the atServer only
    Given bob's client reads from the atServer only
    And bob holds alice's item "t1" and has the "notes" sub-collection of "t1" open, holding a note of bob's own
    When alice's delete of "t1" reaches bob's device
    Then bob's note is deleted

  Scenario: A parent that could not be checked keeps its sub-items
    Given alice's client reads from the atServer only
    And alice has the "notes" sub-collection of "t1" open, holding a note
    And the atServer does not answer the lookup of "t1"
    When a delete event for "t1" reaches alice's collection
    Then no delete of the note is sent to the atServer
