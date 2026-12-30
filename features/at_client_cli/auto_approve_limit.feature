Feature: at_activate auto keeps its limit

  at_activate auto approves one enrollment request at a time, and never more
  than its limit. A request that arrives while another is being approved
  waits its turn; once the limit is reached, the requests still waiting are
  left pending and the run ends. An approval the atServer made counts, also
  when the client then reports that the request's key package does not
  verify or could not be checked. An approval that fails does not count: "A
  request whose approval fails is passed over", in
  auto_approve_keeps_listening.feature. When the client fails in any other
  way after the atServer approved a request, reading its record back for
  one, that is reported as a failed approval and is not counted.

  Races: the first two scenarios. The limit is checked before each approval,
  and no approval starts while another is in flight.
  Replay: a request announced twice is put to the client again, and counts
  again only if the atServer approves it again.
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

  Scenario: An approved request whose key package does not verify counts towards the limit
    Given at_activate auto is listening with a limit of 1
    When a matching request is approved by the atServer but its key package does not verify
    Then the problem is reported on stderr
    And the approval counts
    And the command ends having approved 1, with the next matching request left pending
