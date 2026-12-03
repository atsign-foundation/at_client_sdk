Feature: AtClientBindings.notify does not send again a notify the atServer refuses for good

  AtClientBindings.notify sends a notification through
  NotificationService.notify. While the result reports a failure it sends the
  same notification again, with no pause, until it has tried maxTries times,
  3 unless the caller says otherwise, or the client stops. A notify the
  atServer refuses for good, as AtNotifyErrorReplyException.isRefusedForGood
  says, is sent once: sent again unchanged it is refused again. The result
  returned is the last try's.

  Races: a grant widened between tries is no longer picked up by the same
  call; the caller's next notify sees it. Only the Atsign's own approver
  changes a grant.
  Replay: every try re-sends one notification id, and a refused notify was
  never stored, so sending it once loses and repeats nothing.
  DoS: a refused notify costs one send where it cost maxTries. The client's
  own atServer can end the tries by answering AT0009; it can already drop
  every command.
  Forgery: only the atServer's reply to the notify: verb itself is an
  AtNotifyErrorReplyException, as notify_error_reply.feature says, so another
  Atsign's atServer cannot end the tries through the code a key lookup comes
  back with.
  Impersonation: none arises; no key name, recipient or namespace changes.

  Scenario: A notify the atServer refuses for good is sent once
    Given a class with AtClientBindings, calling notify with maxTries left at its default, whose every notify's result carries an AtNotifyErrorReplyException with errorCode AT0009
    When it calls notify
    Then the notification is sent 1 time, the result returned carries that exception, and one warning says the atServer refused it and it was not sent again

  Scenario: An error reply a resend may change is sent again
    Given a class with AtClientBindings, calling notify with maxTries left at its default, whose every notify's result carries an AtNotifyErrorReplyException with errorCode AT0024
    When it calls notify
    Then the notification is sent 3 times, and the result returned carries the last try's exception

  Scenario: Any other failed notify is sent again up to maxTries
    Given a class with AtClientBindings, calling notify with maxTries 2, whose every notify's result carries a timeout
    When it calls notify
    Then the notification is sent 2 times, and the result returned carries the last try's exception
