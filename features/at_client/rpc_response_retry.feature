Feature: The AtRpc response retry keeps the crypto provider

  An AtRpc answering half built without serveAskersBeneath chooses the crypto
  provider for a response before its first send: the one the request arrived
  under. It chooses this client's default where it cannot answer under that
  one: a legacy request where this client's posture refuses legacy encryption,
  a provider this client has not configured, or a post-quantum provider the
  asker has published no key for in the namespace. A request under a
  post-quantum provider, from an asker whose published key this client cannot
  seal to, gets no response. Where the app names no crypto config, the default
  at pqReady is legacy, whatever the fallback preference says. A send that
  fails is retried with the same choice; where that is the default, notify
  looks the default up at each attempt. AtRpc has no legacy fallback of its
  own: where the namespace key is unavailable and the client's preference
  allows it, notify sends the response with legacy encryption, as it does any
  notification.

  Races: what a failed attempt lacked, such as a private key, can be there for
  the next one, which is made with the same choice.
  Replay: a retry carries the same request id and payload.
  DoS: one response makes at most maxSendAttempts notifies, pausing after each
  failed one for 200 ms, then 1 s, then 5 s at most. A response that keeps
  failing holds up the rest of that request's handling for those pauses.
  Forgery and impersonation: an asker cannot make a retry ask for another
  crypto provider. What it publishes bears on the choice made before the first
  send, and on whether notify's own fallback applies, for its own responses
  only.

  Scenario: A response retry keeps the crypto provider when the private key is not held
    Given an answerer at pqReady with legacy fallback allowed, whose response send fails once with NskeyPrivateNotHeldException
    When it answers the request
    Then the next attempt goes out under the same crypto provider, and no legacy response is sent

  Scenario: A response whose sends keep failing is not sent under another crypto provider
    Given an answerer at pqReady with legacy fallback not allowed, whose every response send fails, and an asker with no key to seal to once the first send has failed
    When it answers the request
    Then every attempt asks for the same crypto provider, and nothing is sent under another
    And the failure is logged when the attempts run out, and sendResponse returns normally

  Scenario: A scheme mismatch is retried under the same crypto provider
    Given an answerer at pqReady with legacy fallback allowed, whose response send fails with SealingSchemeMismatchException
    When it answers the request
    Then every attempt asks for the same crypto provider

  Scenario: When the namespace key is unavailable, notify's own fallback decides whether a response goes with legacy encryption
    Given an answerer whose response send meets NamespaceKeyUnavailableException inside notify
    When it answers the request
    Then where its preference allows a legacy fallback, notify sends the response with legacy encryption, with no retry
    And where it does not, nothing is sent, and every attempt asks for the same crypto provider
