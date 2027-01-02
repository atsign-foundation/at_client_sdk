Feature: A refusal by a gate is final for the client

  An atServer with a gate refuses an exchange with an Atsign its rules do not
  let through. A client meets such a refusal in two places. Its own atServer
  answers its notify: with error AT0033, having stored nothing. Or its
  atServer takes the notification, a gate refuses it at delivery, whether the
  recipient's or its own, and notify:status answers refused. Neither changes
  while the rules stay as they are, so the client reports each once and sends
  nothing again.

  Races: a rule changed after a refusal is seen by the caller's next send.
  Replay: none arises; nothing is sent again, and a refusal carries no secret.
  DoS: a refused AtRpc request or AtClientBindings.notify costs one send where
  it cost every attempt.
  Forgery: both answers are read from the client's own atServer on its
  authenticated connection, and it can already withhold any notification.
  Impersonation: none arises; no key name, recipient or namespace changes.

  Scenario: A notification the client's own atServer refuses is reported once, and not sent again
    Given @alice's atServer answers a notify to @chuck with error AT0033
    When @alice's client notifies @chuck
    Then the result is undelivered, and its exception names AT0033 and is refused for good
    And the client does not ask for the notification's final status

  Scenario: A request AtRpc sends to an Atsign the gate refuses is not retried
    Given @alice's atServer answers a notify to @chuck with error AT0033
    When @alice's client sends @chuck an AtRpc request
    Then one notify is sent, and the request fails with the refusal

  Scenario: A notification a gate refuses at delivery reaches the application as a failure
    Given @alice's client has notified @chuck, asking for the final status
    When "notify:status" answers "refused"
    Then onError is called once, and the result is undelivered with an exception that says a gate refused it
