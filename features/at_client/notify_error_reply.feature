Feature: A notify the atServer answers with an error reports the reply's code

  NotificationService.notify reports a failed send in its result. When the
  atServer answers the notify: verb itself with an error: reply that names a
  code, the result's exception is an AtNotifyErrorReplyException carrying that
  code, and its isRefusedForGood says whether sending the same notify again
  could be answered differently. Its message is the atServer's text, as
  before. The atServer did not take such a notify, so notify asks for no
  final status of it. A failure met before the notify is sent, or with no such reply, is
  reported as before.

  Races: a reply is read on the connection its notify went out on, one command
  at a time, and a notify whose reply timed out closes that connection, so a
  late reply is never read as another notify's.
  Replay: none arises; a refusal carries no secret and no freshness, and no
  send is added.
  DoS: none arises; the same reply is read once and no work is added. A caller
  that stops on isRefusedForGood sends less.
  Forgery: only the reply to the notify: verb itself, read on this client's
  authenticated connection to its own atServer, is reported this way. A
  refusal met while validating or encrypting is not, though another Atsign's
  atServer can choose the code a key lookup comes back with; nor is a proxy's
  refusal of the connection's preamble.
  Impersonation: none arises; the reply is the client's own atServer's, and no
  key name, allow list or namespace changes.

  Scenario: A notify the atServer answers with an error is reported with the reply's code
    Given a client whose atServer answers its notify: with error AT0009, in any form an atServer writes an error
    When it calls notify
    Then the result's atClientException is an AtNotifyErrorReplyException whose errorCode is AT0009, whose isRefusedForGood is true and whose message is the reply's text

  Scenario: An error reply a resend may change is not refused for good
    Given a client whose atServer answers its notify: with error AT0024, as while it is paused
    When it calls notify
    Then the result's atClientException is an AtNotifyErrorReplyException whose errorCode is AT0024 and whose isRefusedForGood is false

  @forgery
  Scenario: A refusal that is not the atServer's reply to the notify is not reported as one
    Given a client whose notify is refused by something other than the reply to it: its key's sharedBy is another Atsign, a key lookup made while encrypting is answered with error AT0009, or a proxy it connects through answers the connection's preamble with error AT0009
    When it calls notify
    Then the result's atClientException is not an AtNotifyErrorReplyException

  Scenario: A notify with no reply, or a reply that names no code, is reported as before
    Given a client whose atServer does not answer its notify: in time, or answers it with an error: reply that names no code
    When it calls notify
    Then the result's atClientException is not an AtNotifyErrorReplyException, and its message is what it was

  Scenario: A notify the atServer answers with an error asks for no final status
    Given a client whose atServer answers its notify: with error AT0009, and a caller that leaves checkForFinalDeliveryStatus and waitForFinalDeliveryStatus at their defaults
    When it calls notify
    Then notify returns the result without sending notify:status, its atClientException is the AtNotifyErrorReplyException, and onError has been called once

  Scenario: A notify refused before anything is sent asks for no final status
    Given a client calling notify with a sharedBy that names another Atsign, and a caller that leaves checkForFinalDeliveryStatus and waitForFinalDeliveryStatus at their defaults
    When it calls notify
    Then notify returns a result carrying the refusal without sending notify: or notify:status, and onError has been called once

  Scenario: A notify the poll finds delivered carries no exception
    Given a client whose notify: reply is lost after its atServer took the notification, and whose notify:status then answers delivered
    When it calls notify with checkForFinalDeliveryStatus left at its default, directly or through AtClientBindings.notify
    Then the result's status is delivered and its atClientException is null, and AtClientBindings.notify sends it once
