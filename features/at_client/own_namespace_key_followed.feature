Feature: A client moves to its Atsign's new namespace key

  Scenario: A client that does not sync moves to a new key
    Given @alice's client A does not sync, and writes under key K1
    When @alice's client B replaces K1 with K2
    Then within a minute client A writes under K2
    And it does not go back to K1

  Scenario: A client that does not sync stays on the current key after a restart
    Given client A saved K1, and K2 replaced it while client A was stopped
    When client A starts
    Then within a minute it writes under K2, and still does after 15 minutes

  Scenario: A slow check does not undo a later one
    Given client A has begun to read its key from the atServer, which answers K1
    When K2 replaces K1, and a later read answers K2 before the first one ends
    Then client A writes under K2

  Scenario: An older copy arriving by sync does not bring the old key back
    Given client A syncs, and the atServer has told it K2
    When sync then saves the older K1
    Then client A goes on writing under K2

  Scenario: A new key that is announced and never published changes nothing
    Given client A is sent the private half of K2
    When K2 is not published
    Then client A goes on writing under K1
    And it stops checking for K2 after 15 minutes

  Scenario: A client offline during the change moves when it is back
    Given client A is offline, and writes its own data under K1
    When K2 replaces K1, and client A then reaches its atServer again
    Then within a minute it writes under K2

  Scenario: A client that hears nothing of the change still moves
    Given client A does not sync, and writes under K1
    When K2 replaces K1, and nothing tells client A
    Then client A writes under K2 within about 15 minutes
