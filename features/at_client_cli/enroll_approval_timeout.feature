Feature: at_activate enroll ends its own wait and says to run it again

  at_activate enroll takes --approval-timeout, in the form --expiry takes
  ("2d,1h,10m,20s", units w, d, h, min or m, s, ms and us). When no approval
  has been seen within it, enroll stops waiting, leaves the request pending in
  the keyfile, says what its last poll found, and exits 75. The same command
  run again resumes the request: it sends neither a new request nor the
  passcode. With no --approval-timeout the wait has no bound, as before. A
  value of zero or less, or one that does not parse, is refused before
  anything is sent.

  An atServer enroll cannot reach also ends it with 75: after more than
  --max-retries failed polls in a row during the wait, or at the first failure
  while confirming live keys. Each 75 says which it was. A failure while
  sending the request exits 1, as before, because the request may have reached
  the atServer. Nothing else exits 75.

  Races: an approval made before the limit passes is filed by that run
  whenever the poll after the limit reaches the atServer.
  Replay: none arises; a resumed run proves itself with the pending keys its
  keyfile already holds, and sends no passcode.
  DoS: none arises; each run makes the polls the wait already made, and only
  the keyfile's holder chooses how often to run it.
  Forgery and impersonation: none arise; nothing new is read from or sent to
  the atServer.

  Scenario: enroll not approved within --approval-timeout exits 75 and keeps the request
    # packages/at_client_cli/test/enroll_approval_timeout_test.dart
    #   test 'enroll not approved within --approval-timeout exits 75 and keeps the request'
    Given @alice's atServer, which leaves every enrollment request undecided
    When at_activate enroll runs for @alice with --approval-timeout 5m on an empty keyfile
    Then after 5 minutes it says no approval of enrollment <id> of @alice was seen within 5m and that the request is still undecided, that the request is still pending in the keyfile, to run the same command again to go on waiting, and how to give it up
    And it prints no ERROR line, the keyfile holds <id> as pending, and it exits 75

  Scenario: enroll run again after 75 resumes the request without the passcode
    # packages/at_client_cli/test/enroll_approval_timeout_test.dart
    #   test 'enroll run again after 75 resumes the request without the passcode'
    Given a keyfile holding @alice's pending enrollment <id> from a run that exited 75
    When at_activate enroll runs again for @alice with the same options, and the atServer approves <id>
    Then it sends no enrollment request and no passcode, files the approval, and exits 0

  Scenario Outline: enroll refuses an --approval-timeout of zero or less, or one that does not parse
    # packages/at_client_cli/test/enroll_approval_timeout_test.dart
    #   test 'enroll refuses an --approval-timeout of zero or less, or one that does not parse'
    When at_activate enroll runs for @alice with --approval-timeout <value>
    Then it sends nothing, says --approval-timeout must be a duration above zero such as 5m or 300s, prints the usage, and exits 1

    Examples:
      | value |
      | 0s    |
      | 5     |
      | soon  |

  Scenario: enroll that cannot reach the atServer to send its request exits 1 as before
    # packages/at_client_cli/test/enroll_approval_timeout_test.dart
    #   test 'enroll that cannot reach the atServer to send its request exits 1 as before'
    Given @alice's atServer cannot be reached
    When at_activate enroll runs for @alice on an empty keyfile
    Then it fails as before, the keyfile holds no request, and it exits 1

  Scenario: enroll that cannot reach the atServer for more than --max-retries polls in a row exits 75 and keeps the request
    # packages/at_client_cli/test/enroll_approval_timeout_test.dart
    #   test 'enroll that cannot reach the atServer for more than --max-retries polls in a row exits 75 and keeps the request'
    Given a keyfile holding @alice's pending enrollment <id>
    When at_activate enroll runs for @alice with --max-retries 2, and the atServer cannot be reached for 3 consecutive polls
    Then it says the atServer could not be reached while waiting for enrollment <id>, that the request is still pending in the keyfile, to run the same command again, and exits 75

  Scenario: enroll names a limit below a millisecond as it was given
    # packages/at_client_cli/test/enroll_approval_timeout_test.dart
    #   test 'enroll names a limit below a millisecond as it was given'
    Given @alice's pending enrollment <id>, its keys pending in the keyfile
    When at_activate enroll waits with --approval-timeout 1ms,500us and no decision arrives
    Then it exits 75, saying no approval of enrollment <id> of @alice was seen within 1ms,500us
