Feature: A failed notify's result says what was thrown

  NotificationService.notify reports a failed send as an AtClientException in
  its result. A failure raised as some other AtException, a timeout or a
  connection failure among them, is reported as a plain AtClientException
  with the same message. The result now also holds the exception as it was
  thrown, in thrown, so a caller can tell a timeout from a refusal without
  reading the message. thrown is null when the result holds no failure, or
  holds one notify made itself. It is for reporting: nothing decides from it
  whether to send again.

  Races: a poll nobody waits for writes thrown and atClientException
  together, so neither is read without the other.
  Replay: none arises; nothing is sent or read.
  DoS: none arises; a result holds one reference, released with it.
  Forgery: a key lookup made while sealing is answered by another Atsign's
  atServer, and the code it answers with picks the exception thrown, so that
  atServer can choose what thrown says of a send it can already make fail.
  Whether a notify is sent again is decided only from failures this client's
  own checks raise and from its own atServer's reply to the notify.
  Impersonation: none arises; no key name, recipient or namespace changes.

  Scenario: A failure notify reports as a plain AtClientException keeps what was thrown
    Given a client whose lookup of the recipient in the atDirectory times out while notify validates
    When it calls notify
    Then the result's atClientException is an AtClientException, its thrown is the AtTimeoutException, and neither notify: nor notify:status is sent

  Scenario: A failure raised as an AtClientException is what thrown holds
    Given a client whose notify is refused while sealing
    When it calls notify
    Then the result's thrown is its atClientException

  Scenario: A result with no failure has no thrown
    Given a client whose notify: reply is lost after its atServer took the notification, and whose notify:status then answers delivered
    When it calls notify with checkForFinalDeliveryStatus true
    Then the result's atClientException and its thrown are both null
