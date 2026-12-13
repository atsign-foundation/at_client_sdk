Feature: at_auth's wait for an enrollment decision can be given a limit

  AtEnrollment.waitForApproval takes an optional limit. Given none, it waits
  for the decision without bound, as before. Given one, it ends on it only
  when a poll that started at or after the limit answers that the request is
  still undecided, and throws AtEnrollmentApprovalTimeoutException, an
  AtEnrollmentException; the pause before that poll is shortened to end at
  the limit. An approval made before the limit passes is always returned, and
  the wait can run past the limit by the length of one poll. A cancel still
  ends the wait at once, with no further poll, whatever the limit.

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
