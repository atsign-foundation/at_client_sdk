Feature: AtRpcClient.call stops waiting for an answer when its caller says how long to wait

  AtRpcClient.call sends a request and completes with the answerer's response.
  A request that is sent and never answered leaves the call waiting until the
  client stops. A caller that passes answerTimeout bounds that wait: once the
  request has been sent the call waits that long for the answer, then throws
  AtTimeoutException, forgets the request and takes no later answer to it; a
  zero or negative answerTimeout throws as soon as the request has been sent.
  A call given no answerTimeout waits as before. The timeout does not cover
  what comes before the send: a call still waits for the notification listener
  to come up, at most listenerReadyTimeout, 30 seconds unless changed, and if
  it does not, throws AtTimeoutException when the caller passed answerTimeout
  and dart:async TimeoutException, as before, when it passed none; and a
  failure to send is thrown as the send's own failure, with or without
  answerTimeout, and the request is forgotten. A caller's own .timeout on the
  returned future ends only the caller's wait: the client still holds the
  request, and an asking half built with answererNameSpace still counts it
  among the 1000 it remembers.

  Races: an answer and the timeout can fall in the same instant, and the
  event loop runs one first: the answer completes the call and the timer does
  nothing, or the timeout throws and the answer is dropped as an answer to no
  request. The clock starts once the request has been sent, so it never ends
  a call whose send is still being attempted. A client that stops completes
  the call with StoppedException, as before.
  Replay: a timed-out request is forgotten, so an answer to it that is
  captured and sent again is dropped like any answer to a request not asked.
  DoS: the answerer, or an atServer between, can withhold an answer. A caller
  that passes answerTimeout no longer waits until the client stops, and its
  timed-out requests are forgotten, as are requests that could not be sent,
  so they do not pile up among the 1000 an asking half remembers. While it
  holds 1000, a new request still pushes out the oldest. A caller that passes
  none waits as before.
  Forgery: nothing new is read; which answers complete a request is
  unchanged, and an answer timeout's message carries only the request id, the
  Atsign the caller named and the wait; a listener timeout's carries only
  this client's Atsign and the wait.
  Impersonation: none arises; no key name, allow list, namespace or answer
  matching changes.

  Scenario: A call whose answer never comes throws when its timeout passes
    Given an AtRpcClient whose request is sent and never answered
    When it calls with answerTimeout 1 second
    Then the call throws AtTimeoutException 1 second after the request was sent, and the client holds nothing for the request

  Scenario: A call given no timeout waits as before
    Given an AtRpcClient whose request is sent and never answered
    When it calls with no answerTimeout
    Then the call has not completed 1.5 seconds later, and it completes with the answer when one arrives

  Scenario: A call answered within its timeout completes with the answer
    Given an AtRpcClient whose request is answered 100 milliseconds after it is sent
    When it calls with answerTimeout 1 second
    Then the call completes with the answer's payload, and nothing is thrown when the timeout passes

  Scenario: An answer that arrives after the timeout is not taken
    Given an AtRpcClient whose call has thrown AtTimeoutException
    When the answer to that request arrives
    Then no call completes with it, and the client holds nothing for the request

  Scenario: The timeout starts once the request has been sent
    Given an AtRpcClient whose first send attempt fails and whose second is taken 200 milliseconds later
    When it calls with answerTimeout 100 milliseconds
    Then the request is sent, and the call throws AtTimeoutException 100 milliseconds after it was sent and not before

  Scenario: A request that cannot be sent throws the send's failure, not a timeout
    Given an AtRpcClient whose every send attempt fails
    When it calls with an answerTimeout shorter than the attempts take
    Then the call throws the failure the last attempt reported

  Scenario Outline: A call whose listener never comes up throws once listenerReadyTimeout has passed
    Given an asking AtRpcClient whose notification listener never comes up
    When it calls <with>
    Then the call throws <thrown> once listenerReadyTimeout has passed and not before, nothing has been sent, and the client holds nothing for the request

    Examples:
      | with                                                    | thrown                      |
      | with an answerTimeout shorter than listenerReadyTimeout | AtTimeoutException          |
      | with none                                               | TimeoutException, as before |

  @dos
  Scenario: Timed-out calls do not pile up among the 1000 an asking half remembers
    Given an asking half built with answererNameSpace with one call waiting for its answer
    When 1000 more calls are made one after another and each times out
    Then the first call completes when its answer arrives, and no answer is dropped

  Scenario: A call given a zero or negative answerTimeout throws once the request is sent
    Given an AtRpcClient whose request is sent and never answered
    When it calls with answerTimeout 0, or with answerTimeout -5 seconds
    Then the request is sent, the call throws AtTimeoutException as soon as it was sent, and the client holds nothing for the request

  @dos
  Scenario: A request whose every send fails is forgotten
    Given an asking half built with answererNameSpace, with maxSendAttempts 2, whose every send fails
    When call is made
    Then it throws the last send's exception, and the request is no longer remembered, so a later answer to it is dropped

  Scenario: A timed call waits for the notification listener once
    Given an asking AtRpcClient whose notification listener is up when the call starts and down a moment later
    When it calls with answerTimeout 100 milliseconds, 0, or -1 millisecond
    Then the listener's state is read once, the request is sent, and the call throws AtTimeoutException, never TimeoutException

  Scenario: A stop while a timed call waits for the listener throws StoppedException
    Given an asking AtRpcClient whose notification listener is not up
    When it calls with answerTimeout 300 milliseconds and the client stops while the call waits for the listener
    Then the call throws StoppedException, not a timeout, and nothing has been sent
