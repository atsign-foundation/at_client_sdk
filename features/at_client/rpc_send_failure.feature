Feature: AtRpc.sendRequest reports a request it could not send

  sendRequest reports a failed send the same way for every asker, whether or
  not it was built with answererNameSpace. A notification whose result
  carries an exception counts as a failed attempt, as one that throws does.
  A refusal notify gives for one of the reasons AtRpc.serveAskersBeneath
  lists is thrown at once; any other failure is thrown once the attempts run
  out. A request that was not sent is not logged as sent. A throw says the
  send was not confirmed, not that the atServer never took the request.

  Races: an answer can arrive while a later attempt is still failing, when
  a first attempt timed out after the atServer took the request. An
  AtRpcClient call that holds its answer by then completes with it; a
  direct caller of sendRequest sees the throw. A client that stops during
  the attempts throws StoppedException.
  Replay: a retry re-sends the same request id as a new notification, so an
  answering half can see a request twice; with enableRequestMutex it runs
  its handler once while the request's 30-second lock holds. A request
  expires after 30 seconds, and each attempt is encrypted under a fresh IV
  or nonce.
  DoS: one sendRequest makes at most maxSendAttempts notifies, pausing 0.2,
  1 and 5 seconds between them, and a listed refusal makes one. The asker's
  own callers drive it.
  Forgery: the asker's own atServer can make a delivered send look failed,
  but it can already repeat or withhold any notification it relays. A
  failure's text can carry key algorithm names another Atsign published, so
  the log lines for a failed attempt show it quoted, escaped and clipped. A
  failed send never reads as delivered: it throws, given a maxSendAttempts
  of at least 1.
  Impersonation: none arises; no key name, allow list, namespace or answer
  matching changes.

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

  Scenario: A request the atServer refuses for good is thrown at once
    Given an asking half built without answererNameSpace, with maxSendAttempts 2, whose every notify's result carries an AtNotifyErrorReplyException with errorCode AT0009
    When it sends request 17 with sendRequest
    Then sendRequest makes 1 attempt and throws that exception, and no "sent" line is logged for the request

  Scenario: An error reply a resend may change is thrown once the attempts run out
    Given an asking half built without answererNameSpace, with maxSendAttempts 2, whose every notify's result carries an AtNotifyErrorReplyException with errorCode AT0024
    When it sends request 17 with sendRequest
    Then sendRequest makes 2 attempts and throws the exception the last one reported, and no "sent" line is logged for the request

  Scenario: A request no scheme can seal is thrown at once
    Given an asking half built without answererNameSpace, with maxSendAttempts 2, whose every notify's result carries the refusal notify gives a crypto provider that cannot handle the key, or an answerer that advertises no key under an algorithm this client seals to
    When it sends request 17 with sendRequest
    Then sendRequest makes 1 attempt and throws that exception, an AtEncryptionException as before, and no "sent" line is logged for the request

  Scenario: A sealing failure that may clear is still retried
    Given an asking half built without answererNameSpace, with maxSendAttempts 2, whose every notify's result carries a NskeyPrivateNotHeldException, an AtPublicKeyNotFoundException, or an AtEncryptionException of no listed kind
    When it sends request 17 with sendRequest
    Then sendRequest makes 2 attempts and throws the exception the last one reported

  Scenario: A request whose key name validation refuses is thrown at once
    Given an asking half built without answererNameSpace, with maxSendAttempts 2, whose every notify's result carries the refusal notify's validation gives a key name it does not take, or a recipient that is not a well-formed Atsign
    When it sends request 17 with sendRequest
    Then sendRequest makes 1 attempt and throws that exception, an AtClientException with the message it had before, and no "sent" line is logged for the request

  Scenario: A request whose recipient the atDirectory cannot answer for is still retried
    Given an asking half built without answererNameSpace, with maxSendAttempts 2, whose every notify's result carries a timed-out atDirectory lookup
    When it sends request 17 with sendRequest
    Then sendRequest makes 2 attempts and throws the exception the last one reported
