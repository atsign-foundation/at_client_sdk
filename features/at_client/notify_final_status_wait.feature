Feature: notify stops asking for a queued notification's final status after 5 minutes

  NotificationService.notify, when its caller asks for the final delivery
  status, asks the atServer for it until the answer is no longer queued. A
  notification whose recipient cannot be reached stays queued until it
  expires, 24 hours later unless the caller says otherwise, and notify asked
  every 2 seconds for as long, whether or not its caller was waiting. It now
  asks half a second after the send, then after pauses of 2, 3, 5, 8, 13, 20
  and 30 seconds, then every 30 seconds, and asks for the last time 5
  minutes after the send. If the notification is still queued then, the
  result is undelivered and its atClientException says the final status was
  not known within 5 minutes and that the notification may still be
  delivered; onError is called, once for each notify, and nothing is thrown.
  This is the same whether the caller waits for the final status or not. The
  notification is not withdrawn. Nobody is told of a delivery made after
  notify stops asking; getStatus says whether one was made.
  When the atServer reports a notification expired or errored, or holds no
  such notification, the result is undelivered with no exception, as before,
  and onError is now called, once for each notify. getStatus reports a
  notification the atServer still holds queued as undelivered, as before:
  from getStatus, undelivered means not reported delivered, which a
  notification still queued is.

  Races: whether to stop is decided between two asks, never during one, so a
  status the atServer has already sent is always read, and the last ask is
  made at the limit, not before it. A notification delivered after notify
  stops asking is still delivered; a caller that sends it again on the
  result can deliver it twice, and AtClientBindings.notify does not. A
  delivery made between two asks is heard at the next one, at most 30
  seconds later.
  Replay: none arises; no command is added, and notify:status carries only
  the notification's id.
  DoS: a recipient whose atServer cannot be reached, or the sender's own
  atServer answering queued, cost each notify one notify:status every 2
  seconds until the notification expired, about 43,200 in 24 hours, and held
  a waiting caller as long. Each notify now asks at most 16 times and ends
  within 5 minutes.
  Forgery: the status is the reply of the client's own atServer on its
  authenticated connection, which can already withhold the notification; by
  answering queued for 5 minutes it has the client report the status as not
  known, which is what it was told.
  Impersonation: none arises; no key name, recipient or namespace changes.

  Scenario: A notify with the flags left at their defaults stops asking at the limit
    Given a client whose atServer took its notification and answers every notify:status with queued
    When it calls notify, passing no flag and no callback
    Then notify returns once it has waited the limit, with a result whose status is undelivered and whose atClientException says the final status was not known and that the notification may still be delivered, and it throws nothing

  Scenario: notify:status is asked after half a second, then after pauses of 2, 3, 5, 8, 13, 20 and 30 seconds, then every 30 seconds
    Given a client whose atServer answers every notify:status with queued
    When it calls notify
    Then each pause before the next ask is half a second, then 2, 3, 5, 8, 13, 20 and 30 seconds, and 30 seconds from then on

  Scenario: The last ask is made at the limit, and none after it
    Given a client whose atServer answers every notify:status with queued, and a limit that falls inside a pause
    When it calls notify, and the limit passes
    Then that pause ends at the limit, notify:status is asked once more then, and it is not asked again

  Scenario: An ask answered after the limit is the last
    Given a client whose atServer answers a notify:status with queued only after the limit has passed
    When it calls notify
    Then notify:status is not asked again, and the result says the final status was not known

  Scenario: A notification delivered before the limit is reported delivered
    Given a client whose notify:status answers queued twice and then delivered
    When it calls notify with the flags left at their defaults
    Then the result's status is delivered, and onSuccess has been called once

  Scenario: A notification the last ask finds delivered is reported delivered
    Given a client whose notify:status answers queued until the ask made at the limit, and delivered at that one
    When it calls notify with the flags left at their defaults
    Then the result's status is delivered and its atClientException is null, and onSuccess has been called once

  Scenario: A poll that stops at the limit calls onError once, whether or not the caller waits
    Given a client whose atServer took its notification and answers every notify:status with queued
    When it calls notify with onSuccess and onError, waiting for the final status or with waitForFinalDeliveryStatus false, and the limit passes
    Then onError has been called once with the result notify returned, whose atClientException says the final status was not known, and onSuccess has not been called

  Scenario: A notification the atServer reports expired or errored, or no longer holds, is reported to onError
    Given a client whose atServer took its notification and whose notify:status answers expired, errored, or null
    When it calls notify, awaited or not
    Then the result's status is undelivered and its atClientException is null, and onError has been called once

  Scenario: A notify whose failure was already reported calls onError once
    Given a client whose notify: reply is lost, or answered with a code the atServer may have stored it under, so onError has been called, and whose notify:status then answers expired, null, undelivered, or queued until the limit, or whose poll ends because its notify:status call throws or the service stops
    When it calls notify with the flags left at their defaults
    Then onError has been called once in all, and after queued until the limit the result's atClientException says the final status was not known

  Scenario: getStatus reports a notification still queued as undelivered
    Given a client whose atServer answers notify:status with queued
    When it calls getStatus
    Then the result's status is undelivered and its atClientException is null
