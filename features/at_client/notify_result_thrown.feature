Feature: A failed notify's result says what was thrown

  NotificationService.notify reports a failed send as an AtClientException in
  its result. A failure raised as some other AtException, a timeout or a
  connection failure among them, is reported as a plain AtClientException with
  the same message, except that a key not found is an AtKeyNotFoundException
  and a refusal met before validation passes is an unexported AtClientException
  subtype. The result now also holds the exception as it was thrown, in
  thrown, so a caller can tell a timeout from a refusal without reading the
  message. thrown is null when the result holds no failure, or holds one
  notify made itself, with one exception: when notify stops asking for a final
  status, thrown is the exception the result carries, a timeout. A send that
  timed out leaves a timeout in thrown too, so the stop is told by the
  result's atClientException being an AtTimeoutException, which nothing else
  leaves there. thrown is for reporting: nothing decides from it whether to
  send again.

  Races: a poll nobody waits for writes thrown and atClientException
  together, so neither is read without the other.
  Replay: none arises; nothing is sent or read.
  DoS: none arises; a result holds one reference, released with it.
  Forgery: a key lookup made while sealing is answered by another Atsign's
  atServer, and the code it answers with picks the exception thrown, so that
  atServer can choose what thrown says of a send it can already make fail.
  Whether a notify is sent again is decided only from failures this client's
  own checks raise and from its own atServer's reply to the notify.
  A notify's own atServer, by answering queued until notify stops asking, has
  thrown say timeout; it can already withhold the notification.
  Impersonation: none arises; no key name, recipient or namespace changes.

  Scenario: A failure notify reports as a plain AtClientException keeps what was thrown
    Given a client whose lookup of the recipient in the atDirectory times out while notify validates, and whose atServer holds no notification with its id
    When it calls notify
    Then the result's atClientException is an AtClientException, its thrown is the AtTimeoutException, notify: is not sent, and notify:status is asked once

  Scenario: A failure raised as an AtClientException is what thrown holds
    Given a client whose notify is refused while sealing
    When it calls notify
    Then the result's thrown is its atClientException

  Scenario: A result with no failure has no thrown
    Given a client whose notify: reply is lost after its atServer took the notification, and whose notify:status then answers delivered
    When it calls notify with checkForFinalDeliveryStatus true
    Then the result's atClientException and its thrown are both null

  Scenario: A notify that stopped asking for the final status reports a timeout in atClientException and thrown
    Given a client whose atServer took its notification and answers every notify:status with queued
    When it calls notify, and the limit passes
    Then the result's atClientException is an AtTimeoutException, and its thrown is that same exception

  Scenario: A send whose reply timed out does not look like the stop
    Given a client whose notify: reply does not arrive in time, and whose atServer holds no notification with its id
    When it calls notify
    Then the result's thrown is an AtTimeoutException, and its atClientException is not one
