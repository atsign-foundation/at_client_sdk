Feature: notify sends to another atSign and subscribe delivers only genuine events

  notify sends a value on a key shared with another atSign and resolves true
  when it was delivered. subscribe registers when called and calls the event
  callback with each event and returns the function that unsubscribes. A
  notification this session sent, or one whose key owner is not its sender, is
  never delivered.

  These scenarios describe the Dart bridge that @atsign/at_client_web wraps; the
  npm package turns {code, message} into AtError and the callbacks into async
  iterators, and specifies that in at_js.

  # Threats. Each answer names the scenario that holds it.
  #
  # Race: an echo arriving before notify returns is still suppressed ("drops an
  #   echo that arrives before notify resolves"), a notify interrupted by close
  #   while polling rejects closed ("notify interrupted by close rejects with
  #   closed"), and subscribe stops delivering once close starts and cancels if
  #   closed during startListening ("close stops delivering subscription events
  #   and errors even if the stream emits before cancel settles", "subscribe
  #   cancels immediately if close occurs during startListening", "bridge
  #   subscribe drops notifications and errors after session is closed").
  # Replay: the last 1024 sent notification ids are remembered for the session's
  #   own atSign and failed sends do not evict live ids ("remembers only the last
  #   1024 sent ids", "failed notify does not evict sent echo ids").
  # DoS: invalid keys, invalid regexes, and non-function callbacks are refused
  #   before sending or subscribing ("notify with empty or invalid key or
  #   invalid sharedWith rejects with bad_key and sends nothing", "bridge
  #   notify takes key text and refuses a non-string key", "subscribe
  #   with invalid regex rejects naming regex", "subscribe with non-function
  #   callback returns {code: invalid_argument} without throwing"), and the
  #   envelope's peer-chosen id and key take the message bound so neither can
  #   carry control characters or unbounded text into JS ("a peer-chosen
  #   notification id and key are bounded in the envelope").
  #   A subscribe or collection watch callback that throws, an onError callback
  #   included, is logged instead of escaping, so one bad callback cannot stop
  #   delivery ("a subscribe callback that throws is logged and delivery
  #   continues", "a collection watch callback that throws is logged and
  #   delivery continues", "a subscribe onError that throws is logged and the
  #   stream keeps delivering", "a collection watch onError that throws is
  #   logged and the watch keeps delivering").
  # Forgery: malformed notification keys (multiple @, bare @name.ns, cached:
  #   without recipient, wrong sharedWith, injected text keys) and mismatched
  #   sender/key owner are dropped ("delivers only a notification sent by the
  #   key owner", "subscribe drops notifications with malformed keys or wrong
  #   sharedWith").
  #   Outbound key text cannot widen a key: it carries its own recipient,
  #   owner and namespace, parsed once, and the text's namespace is what is
  #   sent, never the session's ("notify sends the key text's namespace, not
  #   the session's").
  #   Another Atsign's atServer can choose whether a failed send reads as
  #   offline or a timeout, through the code it answers a key lookup with,
  #   and gains only that label ("a send that failed on a timeout, or on a
  #   connection failure, is reported as that kind").
  # Impersonation: outbound notify refuses a mismatched owner, a public or
  #   cached key, a recipient not written with @, and text the parsers refuse,
  #   before any lookup, and inbound notifications compare canonical sender and
  #   owner ("notify with mismatched sharedBy rejects with bad_key and sends
  #   nothing", "notify with public or cached flag rejects with bad_key and
  #   sends nothing", "notify with empty or invalid key or invalid sharedWith
  #   rejects with bad_key and sends nothing", "matches the sender and the key
  #   owner by canonical atSign").

  Scenario: notify resolves true when delivered and false when not
    Given an open session and a recipient
    When notify is called on a key shared with the recipient
    Then it resolves true when the notification was delivered
    And it resolves false when it was not

  Scenario: without sharedWith it is a bad key and sends nothing
    Given an open session
    When notify is called on key text with no recipient
    Then it fails with a bad key
    And nothing is sent to the atServer

  Scenario: notify with mismatched sharedBy rejects with bad_key and sends nothing
    Given an open session as @alice
    When notify is called on key text whose owner is @carol
    Then it rejects with bad_key
    And nothing is sent to the atServer

  Scenario: notify with public or cached flag rejects with bad_key and sends nothing
    Given an open session
    When notify is called on public: or cached: key text
    Then each rejects with bad_key
    And nothing is sent to the atServer

  Scenario: notify with empty or invalid key or invalid sharedWith rejects with bad_key and sends nothing
    Given an open session
    When notify is called on empty or malformed key text, text with an invalid recipient or one not written with @, or a key name with an empty segment
    Then each rejects with bad_key
    And nothing is sent to the atServer

  Scenario: notify sends the key text's namespace, not the session's
    Given an open session in namespace wavi, as @alice
    When notify is called on @bob:k.other@alice and then on @bob:k@alice
    Then the notified keys are @bob:k.other@alice and @bob:k@alice
    And the session namespace is not applied

  Scenario: bridge notify takes key text and refuses a non-string key
    Given an open bridge session
    When notify is called with an object, a number or an array as the key
    Then each rejects with bad_key naming key
    And the session receives nothing

  Scenario: notify interrupted by close rejects with closed
    Given an open session with an in-flight undelivered notify
    When close is called before notify completes
    Then notify rejects with closed

  Scenario: failed notify does not evict sent echo ids
    Given an open session that sent 1024 notifications followed by failed notify calls
    When the atServer delivers the echo of the first sent notification
    Then the subscription still drops that echo

  Scenario: drops the echo of a notification this session sent
    Given a subscription on every key and a notification this session has sent
    When the atServer delivers that notification back
    Then the subscription does not deliver it
    And a notification from the key owner that this session did not send is delivered

  Scenario: delivers a peer notification that reuses an id this session sent
    Given a subscription on every key and a notification this session has sent
    When another atSign's notification arrives carrying that same id
    Then the subscription delivers it with that atSign as from
    And this session's own echo of the id is still dropped

  Scenario: drops an echo that arrives before notify resolves
    Given a subscription and a notify still waiting for the atServer
    When the echo of that notification arrives before notify resolves
    Then the subscription does not deliver it

  Scenario: drops the echo of a notification this session sent, when its send reply was lost and the poll found it delivered
    Given a session whose notify send's reply is lost, and whose final-status poll then finds the notification delivered
    When the echo of that notification arrives after notify resolves
    Then the session's subscribers do not receive it

  Scenario: remembers only the last 1024 sent ids
    Given a session that has sent 1025 notifications
    When the atServer delivers notifications for the first, second and last sent ids
    Then only the first, whose id has been forgotten, is delivered

  Scenario: delivers only a notification sent by the key owner
    Given a subscription on every key
    When a notification arrives from an atSign that is not the key's owner
    Then it is not delivered
    And a notification from the key's owner is

  Scenario: sanitizes control and bidi characters in dropped notification logs
    Given a subscription that drops a notification whose id holds a line break and bidirectional formatting characters
    When the warning for the drop is logged
    Then the warning is one line and shows those characters as \u escapes

  Scenario: a dropped notification warning names its id and claims no cause, for every rejection reason
    Given a subscription that drops a notification for each of a malformed key, another atSign, an owner that is not an atSign and a wrong sender
    When the warning for each drop is logged
    Then each warning names the notification id, says its key failed the sender check, and carries neither the key nor the value

  Scenario: matches the sender and the key owner by canonical atSign
    Given a subscription on every key
    When notifications arrive whose sender and key owner differ only in case, spacing or a missing @
    Then they are delivered with from as the canonical atSign
    And a notification with no key owner is not delivered

  Scenario: subscribe drops notifications with malformed keys or wrong sharedWith
    Given a subscription on every key
    When notifications arrive with multiple @s, a bare @name.ns key, cached: without recipient, wrong sharedWith, or injected text keys
    Then none of them is delivered

  Scenario: notification keys with bidirectional control characters are dropped like other unsafe keys
    Given a subscription on every key
    When notifications arrive whose keys hold U+061C, U+200E, U+200F, U+202A to U+202E or U+2066 to U+2069, and one ordinary key
    Then only the ordinary key's notification is delivered

  Scenario: subscribe with invalid regex rejects naming regex
    Given an open session
    When subscribe is called with an invalid regular expression
    Then it returns {code: invalid_argument} naming regex without starting the monitor

  Scenario: subscribe with non-function callback returns {code: invalid_argument} without throwing
    Given an open session
    When subscribe is called with a non-function callback or a non-function onError
    Then it returns {code: invalid_argument} naming that parameter without throwing

  Scenario: subscribe errors go to onError as {code, message}
    Given a subscription with an onError function
    When the session reports a subscription error that no code maps
    Then onError receives {code: internal, message: 'internal error'}

  Scenario: a stream error reaches onError and the subscription survives
    Given a subscription with an onError function
    When the notification stream reports an error and then a notification
    Then onError receives the error
    And the notification is still delivered

  Scenario: subscribe with no onError does not throw
    Given a subscription with no onError
    When the session reports a subscription error
    Then nothing is thrown

  Scenario: a subscribe callback that throws is logged and delivery continues
    Given a subscription whose onEvent throws
    When two notifications arrive
    Then both are attempted, each throw is logged, and nothing escapes the zone

  Scenario: a collection watch callback that throws is logged and delivery continues
    Given a collection watch whose onEvent throws
    When two collection events arrive
    Then both are attempted, each throw is logged, and nothing escapes the zone

  Scenario: a subscribe onError that throws is logged and the stream keeps delivering
    Given a subscription whose onError throws
    When two errors and then a notification arrive on the stream
    Then both errors are attempted, each throw is logged, nothing escapes the zone, and the notification is delivered

  Scenario: a collection watch onError that throws is logged and the watch keeps delivering
    Given a collection watch whose onError throws
    When two errors and then a collection event arrive
    Then both errors are attempted, each throw is logged, nothing escapes the zone, and the event is delivered

  Scenario: close stops delivering subscription events and errors even if the stream emits before cancel settles
    Given an active subscription whose stream emits an event or error after close starts
    When close is called
    Then neither onEvent nor onError receives post-close deliveries

  Scenario: a subscription whose stream completes is removed
    Given an active subscription
    When its notification stream completes
    Then the session no longer holds that subscription

  Scenario: warns when the subscription of a failed start fails to cancel
    Given a subscription whose start fails and whose cancel then throws
    When close is called
    Then the failure is logged and close still completes

  Scenario: subscribe cancels immediately if close occurs during startListening
    Given an open session whose startListening triggers close synchronously
    When subscribe is called
    Then the subscription is cancelled immediately without leaking into active subscriptions

  Scenario: bridge subscribe drops notifications and errors after session is closed
    Given a BridgeSession subscription and a session marked closed
    When the underlying session emits a notification or error
    Then neither the JS event callback nor the JS error callback is invoked

  @dos @forgery
  Scenario: a peer-chosen notification id and key are bounded in the envelope
    Given a subscription on every key
    When a notification arrives whose id and key carry a newline, a direction character and 600 characters
    Then both come back on one line, at most the rejection bound long
    And its from, value, epochMillis and operation are unchanged

  Scenario: a send at_client reports failed is a send failure
    Given a session whose notification service reports a failed send, wrapped as at_client wraps it
    When notify sends a valid key
    Then it rejects with notify_failed carrying the send-failed kind

  Scenario: a notify that cannot reach the atServer is an offline failure, or a timeout when it does not answer
    Given a session whose notification service throws a connection failure, or a timeout, while it reads the final status
    When notify sends a valid key
    Then it rejects with offline for the connection failure and timeout for the timeout

  Scenario: a send that failed on a timeout, or on a connection failure, is reported as that kind
    Given a session whose notification service reports a failed send whose thrown is a timeout, or a connection failure to its atServer
    When notify sends a valid key
    Then it rejects with timeout for the timeout and offline for the connection failure

  Scenario: a notification still queued when notify stops asking is reported as a timeout
    Given a session whose notification service reports a sent notification undelivered, with a thrown that is a timeout
    When notify sends a valid key
    Then it rejects with timeout

  Scenario: a failure where an atServer answered is not an offline failure
    Given a session whose notification service throws an unauthorized, unauthenticated, handshake or no-atServer failure
    When notify sends a valid key
    Then the failure reaches the caller as at_client raised it

  Scenario: a notify failure is worded from its kind, never from at_client text
    Given a notify failure of each kind
    When the bridge writes the message JS sees
    Then the wording names the kind and never repeats text at_client wrote

  Scenario: resolves false when the notification is not delivered
    Given a session whose notification service reports the notification was not delivered
    When notify sends a valid key
    Then it resolves false and does not throw
