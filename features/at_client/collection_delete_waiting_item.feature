Feature: A collection deletes an item that is not yet available

  An item written with an availableAt in the future is waiting: reads leave it
  out until that time. Deleting it works as for any other item: the owner's
  record and every recipient's copy are removed, whatever the item passed to
  delete names, a CItemDeleted is emitted, and the item never becomes readable.
  An update that removes a recipient from a waiting item removes that
  recipient's copy. Reads still leave a waiting item out. A client whose
  listings go to the atServer finds a waiting item only when this device also
  holds its records; otherwise deleting it returns normally and removes
  nothing.

  # Threats. Each answer names the scenario that holds it.
  #
  # Race: the waiting records this device holds are listed first and the
  #   client's own listing second, with duplicates dropped, so a record that
  #   becomes available between the two is in one list or both, never
  #   neither. A delete racing an update of the same item, one that
  #   reschedules it between the two listings included, has no defined winner
  #   today, and this does not give it one.
  # Replay: a second delete of the same item finds no record and writes
  #   nothing: "deleting a waiting item twice changes nothing the second time".
  # DoS: one more listing for the item's id than an available item takes, of
  #   this device's own store; nothing new is read from another party.
  # Forgery: delete acts only on records this Atsign owns, found by their
  #   keys: "deleting a waiting item leaves another Atsign's item with the same
  #   id".
  # Impersonation: an item is its owner and id together, and both listings are
  #   limited to what the client's enrollment may read: the same scenario.

  Scenario: a waiting item that is deleted is removed and never becomes readable
    Given an item "t1" created with an availableAt a short time ahead
    When "t1" is deleted before that time
    Then the store no longer holds a record for "t1"
    And a CItemDeleted for "t1" is emitted
    And getOrNull returns nothing for "t1" after that time has passed

  Scenario: deleting a waiting item removes every recipient's copy, whatever the item passed in names
    Given an item "t1" shared with @bob and @carol, created with an availableAt a short time ahead
    When "t1" is deleted through a draft that names only its id
    Then the store holds neither the owner's record nor @bob's nor @carol's copy of "t1"
    And a delete of each of the three records is queued for the atServer

  @replay
  Scenario: deleting a waiting item twice changes nothing the second time
    Given an item "t1" that was waiting and has been deleted
    When "t1" is deleted again
    Then the delete returns normally, and no record is written or queued

  @forgery @impersonation
  Scenario: deleting a waiting item leaves another Atsign's item with the same id
    Given @bob's own item "t1" waiting, and a waiting copy of @alice's item "t1" on @bob's client
    When @bob deletes his "t1"
    Then the store still holds the copy of @alice's "t1"

  Scenario: removing a recipient from a waiting item removes that recipient's copy
    Given an item "t1" shared with @bob and @carol and waiting
    When "t1" is updated, before its time, shared with @carol only
    Then the store no longer holds @bob's copy of "t1", and still holds @carol's

  Scenario: reads still leave a waiting item out
    Given an item "t1" created with an availableAt a short time ahead
    When getItems, getOrNull and query().get() are called before that time
    Then none of them returns "t1"
