Feature: at_activate deny, revoke, unrevoke and delete decide the enrollments they name

  at_activate deny, revoke and unrevoke decide the enrollment -i names, or
  every enrollment in the command's status whose app and device names match
  --arx and --drx: pending for deny, approved for revoke and revoked for
  unrevoke. delete removes the record of the enrollment -i names. A decision
  the atServer refuses is reported as an error and the run exits 1.

  The runs are over a mocked atServer, so they show what a command sends,
  prints and returns, not what an atServer accepts or refuses. The refusal
  texts in these runs are modelled on an atServer's, not taken from one.

  Races: a request filed after the list is not decided by that run. An
  enrollment whose status changes between the read and the decision is the
  atServer's to refuse, and the refusal is reported as failed.
  Replay: the decisions go over the client's authenticated connection. The
  atServer checks an enrollment's status before it denies, revokes or
  un-revokes it, so such a decision sent a second time is refused. After a
  delete the atServer no longer holds the record, so a second delete is
  refused.
  DoS: a pattern sends at most one decision for each enrollment it matches,
  and these commands set no limit of their own; the atServer rate-limits
  enrollment requests.
  Forgery: app and device names are what the enrolling app gave. The patterns
  are matched against them among the enrollments in the command's status; -i
  sends the decision for the enrollment named, whatever its names or status.
  A pattern takes its ids from the atServer's list; -i takes the id the user
  typed. No scenario here fixes whether a pattern must match the whole name,
  or its case.
  Impersonation: a command authenticates with the keys file it is given. A
  pattern selects the enrollments in the command's status whose names match
  it, whichever app enrolled under them; -i names one enrollment by its id.

  Scenario Outline: Given an enrollment e1, when at_activate <command> -i e1 runs, then the only decision sent is enroll:<command>:{"enrollmentId":"e1"}, stdout says <done> e1, and it exits 0
    Given an enrollment e1
    When at_activate <command> -i e1 runs
    Then the only decision sent is enroll:<command> for e1
    And stdout says <done> e1
    And it exits 0

    Examples:
      | command  | done       |
      | deny     | Denied     |
      | revoke   | Revoked    |
      | unrevoke | Un-Revoked |
      | delete   | Deleted    |

  Scenario Outline: Given the atServer lists wavi/phone, wavi/tablet, wavi/laptop and buzz/phone as <status>, when at_activate <command> --arx wavi --drx 'phone|tablet' runs, then it asks for the <status> enrollments, decides wavi/phone and wavi/tablet and no other, says <done> for each, and exits 0
    Given the atServer lists wavi/phone, wavi/tablet, wavi/laptop and buzz/phone as <status>
    When at_activate <command> --arx wavi --drx 'phone|tablet' runs
    Then it asks for the enrollments that are <status>
    And it sends enroll:<command> for wavi/phone and for wavi/tablet, and no other decision
    And stdout says <done> for each of them
    And it exits 0

    Examples:
      | command  | status   | done       |
      | deny     | pending  | Denied     |
      | revoke   | approved | Revoked    |
      | unrevoke | revoked  | Un-Revoked |

  Scenario Outline: Given an atServer that refuses the decision, when at_activate <command> -i e1 runs, then stderr says ERROR: <command> : with the atServer's reason, stdout does not say <done> e1, and it exits 1
    Given an enrollment e1 that is <held>
    And an atServer that refuses the decision
    When at_activate <command> -i e1 runs
    Then the decision is sent
    And stderr says ERROR: <command> : with the atServer's reason
    And stdout does not say <done> e1
    And it exits 1

    Examples:
      | command  | held                     | done       |
      | deny     | pending when it is read  | Denied     |
      | revoke   | approved when it is read | Revoked    |
      | unrevoke | revoked when it is read  | Un-Revoked |
      | delete   | denied                   | Deleted    |

  Scenario: Given an atServer that does not hold nosuch, when at_activate revoke -i nosuch runs, then stderr names nosuch, stdout does not say Revoked, and it exits 1
    Given an atServer that answers AT0015, key not found, for the enrollment id nosuch
    When at_activate revoke -i nosuch runs
    Then stderr names nosuch
    And stdout does not say Revoked
    And it exits 1

  Scenario: Given an interactive session at a terminal, when deny -i e1, revoke -i e2, unrevoke -i e3 and delete -i e4 are typed, then exactly those four decisions are sent, in that order, and the session exits 0
    Given an at_activate interactive session at a terminal
    When deny -i e1, revoke -i e2, unrevoke -i e3 and delete -i e4 are typed
    Then exactly those four decisions are sent, in that order
    And the session exits 0
