Feature: AtClientBindings.notify does not send again a notify the atServer refuses for good

  AtClientBindings.notify sends a notification through
  NotificationService.notify. While the result reports a failure it sends the
  same notification again, with no pause, until it has tried maxTries times, 3
  unless the caller says otherwise, or the client stops. A notify the atServer
  refuses for good, as AtNotifyErrorReplyException.isRefusedForGood says, is
  sent once: sent again unchanged it is refused again. A notify that notify
  itself refuses is tried once, for the same reason: its validation refuses
  what its key names (a name the key validator does not take, a sharedBy
  that is not this client's Atsign, or a recipient that is not a well-formed
  Atsign), the posture refuses the legacy send, the
  crypto provider is not registered, the crypto provider the caller named
  cannot handle the key, the recipient advertises no key under an algorithm
  this client seals to, the namespace it seals to has no key, the enrollment
  may not file the content key, or the sealed value is longer than
  maxDataSize. A notification whose final status was not known when notify
  stopped asking for it is sent once too: its atServer took it and still holds
  it. The result returned is the last try's. A notify whose private key this
  enrollment does not yet hold, or whose recipient's public key could not be
  fetched, is still tried maxTries times. A notify whose recipient the
  atDirectory could not be asked about, or does not list, is still tried
  maxTries times.

  Races: a grant widened between tries is no longer picked up by the same
  call; the caller's next notify sees it. Only the Atsign's own approver
  changes a grant. A namespace key published between tries is no longer
  picked up by the same call; the caller's next notify finds it. The same
  holds for this client's own namespace key while its start-up has not yet
  published it: the call is not tried again, and a later notify succeeds once
  it is published.
  Replay: every try re-sends one notification id, and a refused notify was
  never stored, so sending it once loses and repeats nothing. A notification
  still queued when notify stops asking is not sent again while its atServer
  holds the first.
  DoS: a refused notify costs one send where it cost maxTries. The client's
  own atServer can end the tries by answering AT0009; it can already drop
  every command. A notify that notify itself refuses is sealed once where it
  was sealed maxTries times.
  Forgery: only the atServer's reply to the notify: verb itself is an
  AtNotifyErrorReplyException, as notify_error_reply.feature says, so another
  Atsign's atServer cannot make a key lookup's error pass for the atServer's
  refusal of the notify, nor for a value too large. The recipient's atServer
  can end the tries by returning no key for the namespace the notify seals
  to; it can already refuse to deliver to its own Atsign.
  Impersonation: none arises; no key name, recipient or namespace changes.

  Scenario: A notify the atServer refuses for good is sent once
    Given a class with AtClientBindings, calling notify with maxTries left at its default, whose every notify's result carries an AtNotifyErrorReplyException with errorCode AT0009
    When it calls notify
    Then the notification is sent 1 time, the result returned carries that exception, and one warning says the atServer refused it and it was not sent again

  Scenario: A notify refused while sealing is tried once
    Given a class with AtClientBindings, calling notify with maxTries left at its default, whose every notify's result carries a LegacyEncryptionRefusedException, a CryptoProviderNotRegistered, a NamespaceKeyUnavailableException or a ContentKeyFilingRefusedException
    When it calls notify
    Then notify is called 1 time, the result returned carries that exception, and one warning says notify refused it and it was not sent again

  Scenario: A notify whose sealed value is longer than maxDataSize is tried once
    Given a class with AtClientBindings, calling notify with maxTries left at its default, on a client whose maxDataSize is smaller than the notify's sealed value
    When it calls notify
    Then notify is called 1 time, no notify: is sent, and the result returned carries the failure

  Scenario: An error reply a resend may change is sent again
    Given a class with AtClientBindings, calling notify with maxTries left at its default, whose every notify's result carries an AtNotifyErrorReplyException with errorCode AT0024
    When it calls notify
    Then the notification is sent 3 times, and the result returned carries the last try's exception

  Scenario: Any other failed notify is sent again up to maxTries
    Given a class with AtClientBindings, calling notify with maxTries 2, whose every notify's result carries a timeout
    When it calls notify
    Then the notification is sent 2 times, and the result returned carries the last try's exception

  Scenario: A notify no scheme can seal is tried once
    Given a class with AtClientBindings, calling notify with maxTries left at its default, naming a crypto provider that cannot handle the key, or sealing to a recipient that advertises no key under an algorithm this client seals to
    When it calls notify
    Then notify is called 1 time, no notify: is sent, the result returned carries the AtEncryptionException it carried before, and one warning says notify refused it and it was not sent again

  Scenario: A sealing failure that may clear is still tried maxTries times
    Given a class with AtClientBindings, calling notify with maxTries left at its default, whose every notify's result carries a NskeyPrivateNotHeldException or an AtPublicKeyNotFoundException
    When it calls notify
    Then notify is called 3 times, and the result returned carries the last try's exception

  Scenario: A notify validation refuses for what its key names is tried once
    Given a class with AtClientBindings, calling notify with maxTries left at its default, with a key name the key validator does not take, a sharedBy that names another Atsign, or a recipient that is not a well-formed Atsign
    When it calls notify
    Then notify is called 1 time, no notify: is sent, the result returned carries an AtClientException with the message it had before, and one warning says notify refused it and it was not sent again

  Scenario: A notify whose recipient the atDirectory cannot answer for is still tried maxTries times
    Given a class with AtClientBindings, calling notify with maxTries left at its default, whose atDirectory lookup of the recipient times out, cannot connect, or finds no entry
    When it calls notify
    Then notify is called 3 times, and the result returned carries the last try's exception, a plain AtClientException as before

  @forgery
  Scenario: A key lookup answered AT0009 while sealing does not end the tries
    Given a class with AtClientBindings, calling notify with maxTries left at its default, whose key lookup made while sealing is answered with error AT0009 each time
    When it calls notify
    Then notify is called 3 times, and the result's exception is the plain AtClientException it was before

  Scenario: A notification still queued when notify stops asking is not sent again
    Given a class with AtClientBindings, calling notify with maxTries left at its default and waiting for the final status, whose atServer took the notification and answers every notify:status with queued
    When it calls notify, and the limit passes
    Then the notification is sent 1 time, the result returned says the final status was not known, and one warning says it may still be delivered and was not sent again
