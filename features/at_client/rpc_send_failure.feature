Feature: AtRpc.sendRequest reports a request it could not send

  sendRequest reports a failed send the same way for every asker, whether or
  not it was built with answererNameSpace. A notification whose result
  carries an exception counts as a failed attempt, as one that throws does.
  A refusal notify gives for one of the reasons AtRpc.serveAskersBeneath
  lists is thrown at once; any other failure is thrown once the attempts run
  out. A request that was not sent is not logged as sent. A throw says the
  send was not confirmed, not that the atServer never took the request.

  Scenario: A failure notify reports is thrown once the attempts run out
    Given an asking half built without answererNameSpace, with maxSendAttempts 2, whose every notify's result carries a timeout
    When it sends request 17 with sendRequest
    Then sendRequest makes 2 attempts and throws the exception the last one reported, and no "sent" line is logged for the request

  Scenario: A request notify refuses to encrypt is thrown at once
    Given an asking half built without answererNameSpace, with maxSendAttempts 2, at pqActive, whose answerer has published no key at its namespace
    When it sends request 17 with sendRequest
    Then sendRequest makes 1 attempt and throws NamespaceKeyUnavailableException, and no "sent" line is logged for the request

  Scenario: A request whose every attempt throws is thrown once the attempts run out
    Given an asking half built without answererNameSpace, with maxSendAttempts 2, whose every notify throws a timeout
    When it sends request 17 with sendRequest
    Then sendRequest makes 2 attempts and throws the last attempt's exception

  Scenario: An AtRpcClient call completes with the error when its request cannot be sent
    Given an AtRpcClient built without answererNameSpace whose request cannot be sent
    When it calls with a payload
    Then the call completes with the refusal, and no answer is waited for
