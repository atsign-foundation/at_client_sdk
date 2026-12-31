Feature: at_auth's wait for an enrollment decision can be given a limit

  AtEnrollment.waitForApproval takes an optional limit. Given none, it waits
  for the decision without bound, as before.
  Given one, the first poll that starts at or after the limit is the last
  unless the atServer refuses it for a reason the wait cannot resolve: an
  approval is returned, and a poll that finds the request still undecided or
  cannot reach the atServer ends the wait with
  AtEnrollmentApprovalTimeoutException, an AtEnrollmentException naming what
  that poll found. A refusal the wait cannot resolve keeps counting toward
  maxRetries after the limit, as before it, so a lasting one ends the wait
  with AtEnrollmentException whether or not a limit was given. The pause
  before the first poll after the limit is shortened to end at the limit. An
  approval made before the limit passes is returned whenever the poll after it
  reaches the atServer, and the wait can run past the limit by the rest of the
  poll in flight and one poll more, or, while the atServer keeps refusing, by
  up to maxRetries polls after that one, each a full pause apart; a poll that
  cannot reach the atServer can take about a minute. A cancel still ends the
  wait with no further poll, whatever the limit: at once during a pause, and
  otherwise once the poll in flight has answered. Stopping the connection
  ends a poll in flight at once, which at_client's PendingEnrollment does, on
  stop() or cancel(), for a connection it built.

  Races: an approval answering a poll that started before the limit is
  returned; a cancel and the limit together end as a cancel.
  Replay, forgery and impersonation: none arise; the limit decides only when
  the wait stops polling.
  DoS: none arises; the polls are the ones the wait already made.

  Scenario: a wait whose limit passes with the request undecided throws the limit
    # packages/at_auth/test/enrollment_handshake_test.dart
    #   test 'a wait whose limit passes with the request undecided throws the limit'
    Given an enrollment request the atServer leaves undecided
    When waitForApproval runs with a limit of 25 seconds and a 10-second pause between polls
    Then it polls at 0, 10, 20 and 25 seconds, and throws AtEnrollmentApprovalTimeoutException after the poll at 25 seconds answers undecided

  Scenario: a wait whose poll after the limit cannot reach the atServer ends on the limit
    # packages/at_auth/test/enrollment_handshake_test.dart
    #   test 'a wait whose poll after the limit cannot reach the atServer ends on the limit'
    Given an enrollment request the atServer leaves undecided, and an atServer that cannot be reached from 22 seconds in
    When waitForApproval runs with a limit of 25 seconds and a 10-second pause between polls
    Then the poll at 25 seconds cannot reach the atServer, and waitForApproval throws AtEnrollmentApprovalTimeoutException saying the atServer could not be reached, with no poll after it

  Scenario: a refusal the wait cannot resolve keeps counting after the limit and ends the wait as without one
    # packages/at_auth/test/enrollment_handshake_test.dart
    #   test 'a refusal the wait cannot resolve keeps counting after the limit and ends the wait as without one'
    Given an enrollment request the atServer leaves undecided, and that refuses every poll from 22 seconds in for a reason the wait cannot resolve
    When waitForApproval runs with a limit of 25 seconds, a 10-second pause between polls and maxRetries 2
    Then it polls at 25, 35 and 45 seconds, and throws AtEnrollmentException carrying the atServer's refusal after the third refusal in a row, not AtEnrollmentApprovalTimeoutException

  Scenario: a poll after the limit that the lookup answers false ends on the limit
    # packages/at_auth/test/enrollment_handshake_test.dart
    #   test 'a poll after the limit that the lookup answers false ends on the limit'
    Given an enrollment request the atServer leaves undecided, and a lookup that answers false from 22 seconds in
    When waitForApproval runs with a limit of 25 seconds and a 10-second pause between polls
    Then the poll at 25 seconds answers false, and waitForApproval throws AtEnrollmentApprovalTimeoutException naming the request still undecided, with no poll after it

  Scenario: an approval made before the limit is returned
    # packages/at_auth/test/enrollment_handshake_test.dart
    #   test 'an approval made before the limit is returned'
    Given an enrollment request the atServer approves 22 seconds in
    When waitForApproval runs with a limit of 25 seconds and a 10-second pause between polls
    Then the poll at 25 seconds sees the approval, and waitForApproval returns

  Scenario: a cancel ends a wait given a limit at once
    # packages/at_auth/test/enrollment_handshake_test.dart
    #   test 'a cancel ends a wait given a limit at once'
    Given an enrollment request the atServer leaves undecided
    When waitForApproval runs with a limit of 25 seconds, and its cancel completes 5 seconds in
    Then it throws as a cancel, with no poll after the cancel
