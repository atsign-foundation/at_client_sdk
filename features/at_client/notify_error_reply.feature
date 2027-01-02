Feature: A notify the atServer answers with an error reports the reply's code

  NotificationService.notify reports a failed send in its result.
  RemoteSecondary.executeVerb with a NotifyVerbBuilder throws what it threw
  before, the exception the reply's code stands for; only notify's result
  carries the typed reply. When the atServer answers the notify: verb itself
  with an error: reply that names a code, the result's exception is an
  AtNotifyErrorReplyException carrying that code, and for AT0015 also the
  AtKeyNotFoundException it was before, and its isRefusedForGood says whether
  sending the same notify again could be answered differently. Its message is
  the atServer's text, as before. The atServer did not take a notify it
  refuses with AT0009, AT0003, AT0401 or AT0033, and a notify this client refuses was
  never sent, whether its validation refuses it, its posture refuses the
  legacy send, its crypto provider is not registered, the crypto provider its
  caller named cannot handle the key, the recipient advertises no key under an
  algorithm this client seals to, the namespace it seals to has no key, its
  enrollment may not file the content key, or its sealed value is longer than
  maxDataSize, so notify asks for no final status of either. A notify refused
  while sealing for any other reason is still polled for, as before, a private
  key this enrollment does not yet hold and a public key that could not be
  fetched among them: an atServer that cannot be reached can cause either. Any
  other failure is reported, and polled for, as before.

  Races: a reply is read on the connection its notify went out on, one command
  at a time, and a notify whose reply timed out closes that connection, so a
  late reply is never read as another notify's.
  Replay: none arises; a refusal carries no secret and no freshness, and no
  send is added.
  DoS: none arises; the same reply is read once and no work is added. A caller
  that stops on isRefusedForGood sends less. A notify this client refuses
  for one of those reasons costs its atServer no notify:status.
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

  Scenario: An AT0015 reply to a notify is reported as before and with its code
    Given a client whose atServer answers its notify: with error:AT0015-<text>
    When it calls notify, directly or through AtClientBindings.notify
    Then the result's atClientException is an AtKeyNotFoundException, as in 4.1.0, and an AtNotifyErrorReplyException whose errorCode is AT0015, whose isRefusedForGood is false and whose message is the reply's text

  @forgery
  Scenario: A refusal that is not the atServer's reply to the notify is not reported as one
    Given a client whose notify is refused by something other than the reply to it: its key's sharedBy is another Atsign, a key lookup made while encrypting is answered with error AT0009, or a proxy it connects through answers the connection's preamble with error AT0009
    When it calls notify
    Then the result's atClientException is not an AtNotifyErrorReplyException

  Scenario: A notify with no reply, or a reply that names no code, is reported as before
    Given a client whose atServer does not answer its notify: in time, or answers it with an error: reply that names no code
    When it calls notify
    Then the result's atClientException is not an AtNotifyErrorReplyException, and its message is what it was

  Scenario Outline: A notify the atServer refuses before storing it asks for no final status
    Given a client whose atServer answers its notify: with error <code>, and a caller that asks for the final status, waiting for it or not
    When it calls notify
    Then notify returns the result without sending notify:status, its atClientException is the AtNotifyErrorReplyException, and onError has been called once

    Examples:
      | code   |
      | AT0009 |
      | AT0003 |
      | AT0401 |

  Scenario Outline: A notify answered with any other code is polled for, as before
    Given a client whose atServer answers its notify: with error <code>, and a caller that asks for the final status, waiting for it or not
    When it calls notify
    Then notify sends notify:status for it, as in 4.1.0, the result's atClientException is the AtNotifyErrorReplyException, unless the poll finds it delivered

    Examples:
      | code   |
      | AT0024 |
      | AT0010 |
      | AT0015 |
      | AT0021 |

  Scenario: A notify this client's validation refuses asks for no final status
    Given a client calling notify with a sharedBy that names another Atsign, and a caller that asks for the final status, waiting for it or not
    When it calls notify
    Then notify returns a result carrying the refusal without sending notify: or notify:status, and onError has been called once

  Scenario: A notify whose recipient's atDirectory lookup fails is still asked about
    Given a client whose atDirectory lookup of the recipient times out, is refused, or finds no entry, whose atServer cannot be reached, and a caller that waits for the final status
    When it calls notify
    Then onError is called once, notify asks for the final status, and throws the connection failure, as before

  Scenario: A notify to a recipient that is not a well-formed Atsign asks for no final status
    Given a client whose notify names a recipient that is not a well-formed Atsign, or one longer than an Atsign can be, whose atServer cannot be reached, and a caller that asks for the final status, waiting for it or not
    When it calls notify
    Then notify returns a result carrying the refusal, with the message it carried before, without sending notify: or notify:status, onError has been called once, and notify throws nothing

  Scenario: A notify refused while sealing asks for no final status
    Given a client whose notify is refused while sealing, because its posture refuses the legacy send, its crypto provider is not registered, the namespace it seals to has no key, or its enrollment may not file the content key, and a caller that asks for the final status, waiting for it or not
    When it calls notify
    Then notify returns a result carrying the refusal without sending notify: or notify:status, and onError has been called once

  Scenario: A notify refused while sealing is not reported as a connection failure
    Given a client whose notify is refused while sealing and whose atServer cannot be reached, and a caller that waits for the final status
    When it calls notify
    Then notify returns a result carrying the refusal, and throws nothing

  Scenario: A notify whose sealed value is longer than maxDataSize asks for no final status
    Given a client whose maxDataSize is smaller than its notify's sealed value, and a caller that asks for the final status, waiting for it or not
    When it calls notify
    Then notify returns a result carrying an AtClientException that says the value is too long, without sending notify: or notify:status, and onError has been called once

  Scenario: A notify the poll finds delivered carries no exception
    Given a client whose notify: reply is lost after its atServer took the notification, and whose notify:status then answers delivered
    When it calls notify with checkForFinalDeliveryStatus true, directly or through AtClientBindings.notify
    Then the result's status is delivered and its atClientException is null, and AtClientBindings.notify, waiting for the final status, sends it once

  Scenario Outline: executeVerb with a notify throws what 4.1.0 threw for a coded reply
    Given a RemoteSecondary whose atServer answers a notify: with error:<code>-<text>
    When an app calls executeVerb with a NotifyVerbBuilder
    Then it throws <thrown>, as in 4.1.0, whose message is the reply's text, and not an AtNotifyErrorReplyException

    Examples:
      | code   | thrown                          |
      | AT0009 | UnAuthorizedException           |
      | AT0015 | KeyNotFoundException            |
      | AT0003 | InvalidSyntaxException          |
      | AT0005 | BufferOverFlowException         |
      | AT0010 | InternalServerError             |
      | AT0011 | InternalServerException         |
      | AT0021 | SecondaryConnectException       |
      | AT0023 | AtTimeoutException              |
      | AT0024 | ServerIsPausedException         |
      | AT0028 | AtThrottleLimitExceeded         |
      | AT0031 | AtEnrollmentRevokeException     |
      | AT0401 | UnAuthenticatedException        |
      | AT0014 | AtException, and no subtype     |

  Scenario: notify reports the typed reply that executeVerb does not throw
    Given a client whose atServer answers its notify: with error:AT0024-Server is paused
    When it calls notify, and an app also calls executeVerb with a NotifyVerbBuilder on the same RemoteSecondary
    Then notify's result carries an AtNotifyErrorReplyException whose errorCode is AT0024, and executeVerb throws ServerIsPausedException

  Scenario: A notify no scheme can seal asks for no final status
    Given a client whose notify is refused while sealing, because the crypto provider its caller named cannot handle the key or the recipient advertises no key under an algorithm this client seals to, whose atServer cannot be reached, and a caller that asks for the final status, waiting for it or not
    When it calls notify
    Then notify returns a result carrying the AtEncryptionException it carried before, with the same message, without sending notify: or notify:status, onError has been called once, and notify throws nothing

  Scenario: A sealing failure an unreachable atServer can cause is still asked about
    Given a client whose notify fails while sealing because this enrollment does not yet hold the namespace's private key, or because the recipient's public key could not be fetched, whose atServer cannot be reached, and a caller that waits for the final status
    When it calls notify
    Then notify sends no notify:, asks for the final status, and throws the connection failure, as before
