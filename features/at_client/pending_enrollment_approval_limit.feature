Feature: A pending enrollment's wait for a decision can be given a limit

  PendingEnrollment.awaitApproval and client() take an optional
  approvalTimeout, which at_auth's wait applies. Given none, the wait for the
  manager's decision has no bound, as before. The first poll that starts at or
  after the limit is the last unless the atServer refuses it for a reason the
  wait cannot resolve: an approval is filed, and a poll that finds the request
  still undecided or cannot reach the atServer ends the wait. A refusal the
  wait cannot resolve keeps counting toward maxRetries after the limit, as
  before it, so a lasting one ends the wait with AtEnrollmentException whether
  or not a limit was given. An approval made before the limit passes is filed
  by that wait whenever the poll after it reaches the atServer, and the wait
  can run past the limit by the rest of the poll in flight and one poll more,
  or longer while the atServer keeps refusing it. A wait that ends on the
  limit throws AtEnrollmentApprovalTimeoutException, an AtEnrollmentException
  naming the Atsign, the enrollment id and the limit. The call has written
  nothing: the request's pending keys stay in the store, and the same
  PendingEnrollment, or a later Atsign.resumeEnrollment, waits on it again.
  The limit bounds only the wait for the decision. Once an approval is being
  filed the limit no longer applies, so a call never ends with the limit
  passed and live keys written. A stop() or cancel() keeps its own outcome
  when the limit passes with it. A limit of zero or less throws before the
  first poll.

  Races: an approval that answers a poll started before the limit passed is
  filed by that wait. A stop() or cancel() still ends the wait with no further
  poll: at once on a connection PendingEnrollment built, which it stops, and
  on one the app supplied at once during a pause and otherwise once the poll
  in flight has answered.
  Replay, forgery and impersonation: none arise; the limit is a local timer
  that sends nothing and changes nothing on the wire.
  DoS: none arises; a short limit lets the keyfile's holder poll their own
  atServer once per run, which killing and restarting the program already
  allows.

  Scenario: a wait whose limit passes before a decision throws the limit and keeps the request
    # packages/at_client/test/lifecycle/enroll_test.dart
    #   test 'a wait whose limit passes before a decision throws the limit and keeps the request'
    Given @alice's pending enrollment <id>, its keys pending in the store
    When an app awaits its approval with a limit of 5 minutes and the atServer answers every poll for 5 minutes with "not yet approved"
    Then awaitApproval throws AtEnrollmentApprovalTimeoutException naming @alice, <id> and 5 minutes
    And the store still holds <id>'s keys as pending
    And Atsign.resumeEnrollment returns a PendingEnrollment for <id>

  Scenario: an approval that arrives within the limit opens the client
    # packages/at_client/test/lifecycle/enroll_test.dart
    #   test 'an approval that arrives within the limit opens the client'
    Given @alice's pending enrollment <id>, its keys pending in the store
    When an app awaits client() with a limit of 5 minutes and the atServer approves <id> after 1 minute
    Then client() returns a client for @alice and the store holds <id>'s keys as live

  Scenario: an approval made while the wait pauses before its last poll is filed by that wait
    # packages/at_client/test/lifecycle/enroll_test.dart
    #   test 'an approval made while the wait pauses before its last poll is filed by that wait'
    Given @alice's pending enrollment <id>, its keys pending in the store
    When an app awaits its approval with a limit of 5 minutes, and the atServer approves <id> 4 minutes 55 seconds in, while the wait pauses between polls
    Then awaitApproval completes, and the store holds <id>'s keys as live

  Scenario: an approval answering a poll that started before the limit passed is filed by that wait
    # packages/at_client/test/lifecycle/enroll_test.dart
    #   test 'an approval answering a poll that started before the limit passed is filed by that wait'
    Given @alice's pending enrollment <id>, its keys pending in the store
    When an app awaits its approval with a limit of 5 minutes, and the poll that approves <id> starts before the limit passes and answers after it
    Then awaitApproval completes, and the store holds <id>'s keys as live

  Scenario: a wait given no limit keeps waiting
    # packages/at_client/test/lifecycle/enroll_test.dart
    #   test 'a wait given no limit keeps waiting'
    Given @alice's pending enrollment <id>, its keys pending in the store
    When an app awaits its approval with no limit and the atServer answers every poll for 30 days with "not yet approved"
    Then awaitApproval has not completed

  Scenario Outline: a limit of zero or less throws before the first poll
    # packages/at_client/test/lifecycle/enroll_test.dart
    #   test 'a limit of zero or less throws before the first poll'
    Given @alice's pending enrollment <id>, its keys pending in the store
    When an app awaits its approval with a limit of <limit>
    Then awaitApproval throws AtEnrollmentApprovalTimeoutException before any poll is sent, and the store still holds <id>'s keys as pending

    Examples:
      | limit      |
      | 0 seconds  |
      | -1 seconds |

  Scenario: a stop() as the limit passes ends the wait as a stop
    # packages/at_client/test/lifecycle/enroll_test.dart
    #   test 'a stop() as the limit passes ends the wait as a stop'
    Given @alice's pending enrollment <id>, its keys pending in the store
    When an app awaits its approval with a limit of 5 minutes, and calls stop() as the limit passes
    Then awaitApproval throws StoppedException, and the store still holds <id>'s keys as pending
