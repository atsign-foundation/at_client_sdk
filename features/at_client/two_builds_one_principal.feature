Feature: Two builds started together leave one live client

  A process holds at most one live client per Atsign and enrollment. A build
  checks for a live client before it starts and again as it files the client
  it built, so a second build started while the first was still building is
  refused when it finishes.

  Races: the scenario is the race; the check at filing and the filing take no
  suspension between them. Replay, forgery and impersonation: none arise;
  both builds are the caller's own, in one process. DoS: the refused build
  does its start-up work before it is refused, and releases all it holds.

  Scenario: Two builds for one principal started together leave one live client
    Given two builds for one Atsign and enrollment started together on two different storages
    When both finish
    Then the first to finish returns its client
    And the other is refused as already live, and holds nothing
