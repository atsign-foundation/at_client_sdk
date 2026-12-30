Feature: at_activate auto keeps its limit

  at_activate auto approves one enrollment request at a time, and never more
  than its limit. A request that arrives while another is being approved
  waits its turn; once the limit is reached, the requests still waiting are
  left pending and the run ends. An approval that fails does not count
  towards the limit: "A request whose approval fails is passed over", in
  auto_approve_keeps_listening.feature.

  Races: both scenarios. The limit is checked before each approval, and no
  approval starts while another is in flight.
  Replay: the same request announced twice is handled as before; each
  approval goes through the client, which approves only a request the
  atServer holds as pending or approved.
  DoS: requests wait behind the approval in flight, where before they all
  started at once. Each needs the Atsign's passcode, and once the limit is
  reached the rest are ignored.
  Forgery and impersonation: none arise; auto still acts only on requests
  announced by its own Atsign.

  Scenario: A second matching request arrives while the first is being approved
    Given at_activate auto is listening with a limit of 1
    When two matching enrollment requests arrive, the second before the first approval has finished
    Then only the first is approved
    And the second is left pending
    And the command ends having approved 1

  Scenario: More matching requests than the limit arrive together
    Given at_activate auto is listening with a limit of 2
    When three matching enrollment requests arrive together
    Then the first two are approved in the order they arrived
    And the third is left pending
    And the command ends having approved 2
