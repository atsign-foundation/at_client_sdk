Feature: notify stops waiting for a queued notification's final status

  NotificationService.notify, when its caller asks for the final delivery
  status, asks the atServer for it until the answer is no longer queued. A
  notification whose recipient cannot be reached stays queued until it
  expires, 24 hours later unless the caller says otherwise. A caller that
  waits for the final status now waits at most 60 seconds: then notify throws
  AtTimeoutException, which says the notification was still queued and its
  final status is not known. The notification is not withdrawn and may still
  be delivered. A caller that does not wait is still told: the poll goes on
  until the status is final and then calls onSuccess or onError, asking every
  2 seconds for the first 60 seconds and once every 60 seconds after that.
  When the atServer reports a notification expired or errored, or holds no
  such notification, the result is undelivered with no exception, as before,
  and onError is now called, once for each notify. getStatus reports a
  notification the atServer still holds queued as undelivered, as before:
  from getStatus, undelivered means not reported delivered, which a
  notification still queued is.

  Races: the limit is checked between two asks, never during one, so a status
  the atServer has already sent is always read. A notification delivered
  after the throw is still delivered; a caller that sends it again on the
  timeout can deliver it twice, and AtClientBindings.notify does not. A
  delivery made between two asks is heard at the next one.
  Replay: none arises; no command is added, and notify:status carries only
  the notification's id.
  DoS: a recipient whose atServer cannot be reached, or the sender's own
  atServer answering queued, held a waiting caller until the notification
  expired, and cost one notify:status every 2 seconds for as long, about
  43,200 in 24 hours. A waiting caller now waits 60 seconds and asks at most
  31 times. A poll nobody waits for asks about 1,470 times in 24 hours.
  Forgery: the status is the reply of the client's own atServer on its
  authenticated connection, which can already withhold the notification.
  Impersonation: none arises; no key name, recipient or namespace changes.

  Scenario: An awaited notify whose notification stays queued throws at the limit
    Given a client whose atServer took its notification and answers every notify:status with queued
    When it calls notify with checkForFinalDeliveryStatus and waitForFinalDeliveryStatus left at their defaults
    Then notify throws AtTimeoutException once it has waited the limit, and neither onSuccess nor onError has been called

  Scenario: A notification delivered before the limit is reported delivered
    Given a client whose notify:status answers queued twice and then delivered
    When it calls notify with the flags left at their defaults
    Then the result's status is delivered, and onSuccess has been called once

  Scenario: A notify that is not awaited asks less often after the limit
    Given a client whose atServer answers every notify:status with queued
    When it calls notify with waitForFinalDeliveryStatus false, and the limit passes
    Then notify:status is asked every 2 seconds until the limit and once for each limit's length after it, and neither onSuccess nor onError has been called

  Scenario: A notify that is not awaited is told of a delivery made after the limit
    Given a client whose notify:status answers queued until the limit has passed and then delivered
    When it calls notify with waitForFinalDeliveryStatus false
    Then onSuccess is called once, at the first ask after the delivery

  Scenario: A notification the atServer reports expired or errored, or no longer holds, is reported to onError
    Given a client whose atServer took its notification and whose notify:status answers expired, errored, or null
    When it calls notify, awaited or not
    Then the result's status is undelivered and its atClientException is null, and onError has been called once

  Scenario: A notify whose failure was already reported calls onError once
    Given a client whose notify: reply is lost, so onError has been called, and whose notify:status then answers expired, or null
    When it calls notify with the flags left at their defaults
    Then onError has been called once in all

  Scenario: getStatus reports a notification still queued as undelivered
    Given a client whose atServer answers notify:status with queued
    When it calls getStatus
    Then the result's status is undelivered and its atClientException is null
