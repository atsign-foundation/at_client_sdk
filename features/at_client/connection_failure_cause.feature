Feature: A read that never got a reply is classified as the atServer being unreachable

  When at_client rebuilds an at_lookup error as an AtException, and when AtClient.get wraps that as an
  AtClientException, the original error is kept as the exception's originalError.
  classifyConnectionFailure, and so isTransportFailure, reads it in one case only: the original is an
  at_lookup failure that is not an atServer's error reply (the connection went away, no reply in time,
  no connection). That failure is then unreachable whichever form the caller catches. An atServer's
  error reply, a refusal, and the client's connection state are classified exactly as before. No
  thrown type and no message changes for get and getAtKeys; a listing ends with the read's own
  exception.

  Races: none arise; the original error is set where the exception is built.
  Replay and impersonation: none arise; nothing is sent or authenticated.
  Forgery: none arises; an error reply that at_lookup marks as one is not read, and whoever could
  make another failure read as unreachable could already close the connection.
  DoS: none arises; classification reads one more field.

  Scenario: a get whose connection goes away before its reply is classified unreachable
    # test: packages/at_client/test/lifecycle/connection_failure_cause_test.dart:a get whose connection goes away before its reply is classified unreachable
    Given @alice's client reading a key from her atServer with useRemoteAtServer
    When the connection goes away after the lookup is sent and before any reply
    Then AtClient.get throws an AtClientException with the message it throws today, and isTransportFailure is true for it

  Scenario: a get with no reply in time is classified unreachable
    # test: packages/at_client/test/lifecycle/connection_failure_cause_test.dart:a get with no reply in time is classified unreachable
    Given @alice's client reading a key from her atServer with useRemoteAtServer
    When the atServer sends no reply within the network timeout
    Then AtClient.get throws an AtClientException with the message it throws today, and isTransportFailure is true for it

  Scenario: a remote key listing whose connection goes away is classified unreachable
    # test: packages/at_client/test/lifecycle/connection_failure_cause_test.dart:a remote key listing whose connection goes away is classified unreachable
    Given @alice's client listing keys on her atServer with useRemoteAtServer
    When the connection goes away after the scan is sent and before any reply
    Then getAtKeys throws, and isTransportFailure is true for what it throws

  Scenario: a command sent with executeCommand whose connection goes away is classified unreachable
    # test: packages/at_client/test/lifecycle/connection_failure_cause_test.dart:a command sent with executeCommand whose connection goes away is classified unreachable
    Given @alice's client sending a command to her atServer with RemoteSecondary.executeCommand
    When the connection goes away after the command is sent and before any reply
    Then executeCommand throws the ConnectionInvalidException at_lookup threw, and isTransportFailure is true for it

  Scenario: a command sent with executeCommand and answered with an error reply keeps the reply as its original error
    # test: packages/at_client/test/lifecycle/connection_failure_cause_test.dart:a command sent with executeCommand and answered with an error reply keeps the reply as its original error
    Given @alice's client sending a command to her atServer with RemoteSecondary.executeCommand
    When her atServer answers error:AT0015
    Then executeCommand throws a KeyNotFoundException whose originalError is the error reply, and isTransportFailure is false for it

  Scenario: a get answered with an error reply is classified as it was before
    # test: packages/at_client/test/lifecycle/connection_failure_cause_test.dart:a get answered with an error reply is classified as it was before
    Given @alice's client reading a key from her atServer with useRemoteAtServer
    When her atServer answers error:AT0023 with the text "Timeout waiting for response"
    Then AtClient.get throws with the message it throws today, and classifyConnectionFailure and isTransportFailure answer for it as they do without originalError

  Scenario: a read-receipt listing whose read loses its connection is not remembered as complete
    # test: packages/at_client/test/lifecycle/connection_failure_cause_test.dart:a read-receipt listing whose read loses its connection is not remembered as complete
    Given @alice's client routed to her atServer, and an item with read receipts from five Atsigns
    When readBy is awaited and the connection goes away on the second read
    Then readBy throws, and isTransportFailure is true for what it throws
    And readBy awaited again once the atServer answers names all five Atsigns
