Feature: AtRpc for a narrow asker, as an alternative to the existing construction

  An answering half can serve askers that each hold a namespace exactly one
  label beneath the answerer's role namespace, as a device enrollment holding
  only pump.dev.x.atsc does beneath a policy service's dev.x.atsc. It is
  built with serveAskersBeneath: true and its role namespace as
  baseNameSpace, and only as an answer-only instance. An asking half is built
  with its own namespace as baseNameSpace and is told the answerer's level
  with answererNameSpace, which baseNameSpace must equal or lie exactly one
  label beneath. Each request carries the asker's namespace in its name; the
  answer goes under the namespace the request arrived in, and the request
  handler reads that namespace from the request's arrivedUnder. AtRpc built
  without these is unchanged, from a developer's point of view: key
  names, subscription patterns, the namespace sealed to, what the handler is
  given, the mutex key and which answers complete a request.
  The __rpcs label stays in every name: a namespace-key share skips any level
  with a __ label, it tells an rpc from a data key, and hand-written askers
  match on it.

  The request mutex key and the answer matching below change only in the
  new construction; AtRpc built without them keeps its mutex key and
  answer matching. In the new construction a request names no crypto
  provider unless its caller does. To another Atsign it carries
  sealToNamespace set to the answerer's level unless the asker's posture is
  legacy, so it goes with legacy encryption at legacy, and otherwise under
  the namespace-key provider, sealed to the answerer's key at that level, as
  any send that requires a namespace and names no crypto provider is. An
  answer to a legacy request names the legacy crypto provider and no
  sealToNamespace. An answer to any other names the crypto provider its
  request arrived under and, to another Atsign, carries sealToNamespace set
  to the namespace the request arrived under. AtRpc asks nothing about keys:
  notify encrypts each send as the client's posture allows, and refuses what
  conflicts with it. A send notify refuses because its validation refuses the
  key's name, it cannot take the pin, the posture refuses legacy, the crypto
  provider is not registered, the crypto provider it names cannot handle the
  key, the other Atsign advertises no key under an algorithm this client seals
  to, the namespace it seals to has no key, the enrollment may not file the
  content key, or the sealed value is longer than maxDataSize, is not retried,
  and nor is one the atServer refuses for good;
  any other failure is retried as in the existing construction. The
  request mutex key is a SHA-256 digest of the asker's Atsign, the namespace
  the request arrived under and the request id. The hand-written C and Arduino
  askers can do all of this when asking another Atsign: their key builders
  and monitor patterns change with the names.
  When the answerer is the asker's own Atsign, neither send is pinned to a
  namespace: each is written as data the Atsign writes to itself, which at
  pqActive notify seals at the asker's namespace.
  Races: nothing new; answerers sharing a role serialise on each request
  through the request mutex, as in the existing construction.
  Replay: nothing new to capture; an answered request is forgotten, so a
  repeat of the right answer is not handed on, and a warning names it.
  DoS: an answer pinned to an asker's namespace has notify look for the
  asker's key there once for each request being answered while it finds none,
  then at most once in 30 seconds, as a share does. Each answering
  process holds at most one current content key per asker Atsign and namespace
  that Atsign has published a key at; a key is replaced yearly by default, or
  sooner when either side's namespace key changes, and a replaced one is
  removed by the next collection, at a start or after a replacement, once
  nothing cites it and at least 8 days after it was replaced. An asking
  enrollment can name only namespaces its own grant allows, as its atServer
  checks; under allowAll any Atsign can ask. In the new construction one asker
  cannot block another's request by choosing the same id, since the mutex key
  names the asker. A request whose answer's name would be too long, or, with
  the request mutex on, whose lock name would be, is refused on receipt,
  without the answer's retry loop. A request notify refuses on its first
  attempt is forgotten at once, unless an earlier send of it still waits, so
  refused requests do not pile up among the 1000 an asking half remembers.
  While it holds 1000, the first refused request still pushes out the oldest.
  A call that times out, or whose every send fails, forgets its request too.
  Forgery: arrivedUnder is set by the answering half from the request's key
  name and never read from the request's payload. A request is taken only
  from exactly one label beneath the role namespace, so a name such as
  x.pump.dev.x.atsc, which pump's grant allows, cannot pass for another
  device x's.
  Impersonation: the handler is told the sender's Atsign and the namespace
  the request arrived in, so it can check that the device named inside a
  request is the device that sent it. An asking half built the new way takes
  an answer only from the Atsign the request went to, under that request's
  namespace.
  On one Atsign every request and answer comes from the Atsign itself, so the
  answering half tells devices apart by arrivedUnder alone. That rests on the
  atServer refusing a send under a label the sending enrollment's grant does
  not cover. A request that arrives before the answering enrollment holds the
  asker's private waits, parked, for at most six minutes, and is then dropped
  with a warning. Replay: nothing new; an answer still counts only for a
  request this half sent.
  The background the scenarios name: @plant has enrollments pump, holding
  pump.dev.x.atsc:rw, and valve, holding valve.dev.x.atsc:rw; @alice has
  enrollment policy, holding dev.x.atsc:rw, which has published
  public:__nskey.dev.x.atsc@alice; every client runs at pqActive; policy runs
  the answering half and pump the asking half of an rpc named auth_check.

  Scenario: The answering half answers under the namespace a request arrived in
    Given the answering half is constructed with the role namespace dev.x.atsc and the rpc name auth_check
    When pump's asking half, constructed with its own namespace pump.dev.x.atsc and told the answerer's level dev.x.atsc, sends request 17 to @alice
    Then the request is @alice:request.17.auth_check.__rpcs.pump.dev.x.atsc@plant, sent with sealToNamespace dev.x.atsc
    And the answer is @plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@alice, sent with sealToNamespace pump.dev.x.atsc and the crypto provider the request arrived under, at/symmetric/AES/GCM, and pump opens it
    And neither send asks any atServer about a level named after the request id
    And given pump has published no key at pump.dev.x.atsc, notify refuses the ack and the answer, as it refuses any notification pinned to a namespace with no key there at pqActive; the answering half logs each refusal once, and pump is sent nothing

  Scenario: One answering half serves every asker under its role
    Given the answering half of the first scenario
    When pump and valve each send a request
    Then each is answered under its own namespace, and neither is handed the other's request or answer

  @impersonation
  Scenario: The request handler is told the namespace a request arrived under
    Given the answering half of the first scenario
    When pump sends a request
    Then the handler receives the sender's Atsign and pump.dev.x.atsc

  @dos
  Scenario: One asker cannot block another by claiming its request id
    Given the answering half of the first scenario, with its request mutex on
    When valve sends request 17, and within 30 seconds pump sends its own request 17, and within the same 30 seconds a pump on another Atsign does the same
    Then all three are handled

  @impersonation
  Scenario: An answer completes a request only if it comes from the Atsign that was asked
    Given one asking half, built the new way, that has sent request 17 to @alice and request 18 to @carol
    When @carol sends success.17
    Then request 17 is not completed by it
    When @alice sends success.17 under a namespace other than the one request 17 went out under
    Then request 17 is not completed by it
    When @alice sends the same right answer twice
    Then the second is not handed on, and a warning names it, since an answered request is forgotten

  Scenario: AtRpc built without the new parameters is unchanged
    Given both halves constructed without the new parameters, with baseNameSpace, domainNameSpace and the default __rpcs, and a handler written for AtRpc built that way
    Then key names, subscription patterns, the namespace sealed to, what the handler is given, the mutex key and which answers complete a request are all unchanged, and the handler needs no change

  Scenario: A request is taken only from exactly one label beneath the role
    Given the answering half of the first scenario
    When pump sends @alice:request.17.auth_check.__rpcs.x.pump.dev.x.atsc@plant, which its grant allows
    Then it is not handled: the handler is not called, nothing is answered, and a warning names the request and its sender
    When a request arrives whose answer's name could not be sent, being too long or holding a character a key may not hold
    Then it is refused the same way on receipt, without the answer's retry loop
    When pump sends a request whose payload names another request id than its key
    Then it is not handled, and the nack goes under the key's id, which was checked, not the payload's

  Scenario: An asking half built the new way is told when its request cannot be sent
    Given pump's asking half, built the new way, whose request to @alice notify refuses for one of the reasons the description names, as when @alice has no key at dev.x.atsc
    When pump calls auth_check
    Then the call completes at once with the error notify gave, and no answer is waited for

  Scenario: A request under a crypto provider that seals to no namespace key is not answered
    Given the answering half of the first scenario, and pump's asking half built without the new parameters, sending under an app's own crypto provider that both clients register and that seals to no namespace key
    When the answering half answers request 17
    Then the answer names that crypto provider and sealToNamespace pump.dev.x.atsc, notify refuses the pin, nothing is retried, and pump is sent nothing

  Scenario: A legacy request is answered with the legacy crypto provider
    Given the answering half of the first scenario running at pqReady, and request 17 arriving from pump with legacy encryption
    When the answering half answers request 17
    Then the ack and the answer name the legacy crypto provider and no sealToNamespace, go with legacy encryption, and pump opens them
    And where the answering half runs at pqActive, whose posture refuses legacy, notify refuses both, neither is retried, and pump is sent nothing, on one Atsign as on two

  Scenario: An asking half at legacy sends its request with legacy encryption
    Given pump's asking half of the first scenario running at legacy, and the answering half running at legacy or pqReady
    When pump sends request 17 to @alice
    Then the request names no crypto provider and no sealToNamespace, goes with legacy encryption, and policy opens it
    And the answer goes with legacy encryption and no sealToNamespace, and pump opens it, as every enrollment of @plant holds @plant's legacy encryption key

  Scenario: An asking half at pqReady sends its request under the namespace-key provider
    Given pump's asking half of the first scenario running at pqReady, and the answering half running at pqReady or pqActive
    When pump sends request 17 to @alice
    Then the request names no crypto provider and carries sealToNamespace dev.x.atsc, is sealed under the namespace-key provider to @alice's key there, and policy opens it
    And the answer names that crypto provider and sealToNamespace pump.dev.x.atsc, and pump opens it

  Scenario: An asking half at pqReady or above whose caller names the legacy crypto provider is refused
    Given pump's asking half of the first scenario running at pqReady or pqActive, and @alice holding a key at dev.x.atsc
    When pump calls auth_check naming the legacy crypto provider
    Then the call completes at once with the error notify gave, the request is not retried, and @alice is sent nothing
    And at pqReady the error says the legacy crypto provider seals to no namespace key, since the request carries sealToNamespace dev.x.atsc; at pqActive it is the refusal of legacy encryption

  Scenario: Both halves on one Atsign
    Given @plant has enrollments pump, holding pump.dev.x.atsc:rw, and policy, holding dev.x.atsc:rw, and policy holds the private of pump's key at pump.dev.x.atsc
    And policy runs the answering half at the role namespace dev.x.atsc with @plant on its allowList, and pump the asking half told the answerer's level dev.x.atsc
    When pump sends request 17 to @plant
    Then the request is @plant:request.17.auth_check.__rpcs.pump.dev.x.atsc@plant, sent with no sealToNamespace and sealed as @plant's own data at pump.dev.x.atsc, and policy opens it
    And the handler receives @plant and pump.dev.x.atsc
    And the answer is @plant:success.17.auth_check.__rpcs.pump.dev.x.atsc@plant, sent with no sealToNamespace and sealed at pump.dev.x.atsc, and pump opens it

  @race
  Scenario: A request on one Atsign arrives before the answerer holds the asker's private
    Given the Atsign of the scenario above, except policy does not yet hold the private of pump's key
    When pump sends request 17, and the private reaches policy within six minutes
    Then policy handles request 17 once, and answers it as in the scenario above

  Scenario: An answer the atServer refuses for good is not sent again
    Given an answering half built with serveAskersBeneath, with maxSendAttempts 2, whose atServer answers the notify of its answer to request 17 with error AT0009
    When it answers request 17
    Then the answer is sent once, one warning names the refusal, quoted, and nothing more is sent for request 17

  Scenario: An answer the atServer refuses for good is still retried by a half built without serveAskersBeneath
    Given an answering half built without serveAskersBeneath, with maxSendAttempts 2, whose atServer answers the notify of its answer to request 17 with error AT0009
    When it answers request 17
    Then the answer is sent 2 times

  @dos
  Scenario: A request notify refuses does not take the place of one still waiting
    Given one asking half, built the new way, that has sent request 17 to @alice and is waiting for its answer
    When it sends 1000 further requests, each of which notify refuses for one of the reasons the description names
    Then @alice's success.17 still completes request 17

  Scenario: An answer naming a request notify refused is not handed on
    Given one asking half, built the new way, whose request 19 to @alice notify refused on its first attempt for one of the reasons the description names
    When @alice sends success.19
    Then it is not handed on, and a warning names it, since a request refused on its first attempt is forgotten

  @race
  Scenario: A request refused on a later attempt can still be answered
    Given one asking half, built the new way, with maxSendAttempts 2, whose request 17 to @alice timed out on its first attempt and was refused by notify on its second
    When @alice sends success.17
    Then request 17 is completed by it, since the atServer may have taken the first attempt

  @race
  Scenario: A request sent again and refused keeps the place its first send holds
    Given one asking half, built the new way, that has sent request 17 to @alice and is waiting for its answer
    When it sends request 17 to @alice again and notify refuses it, and @alice then sends success.17
    Then request 17 is completed by it

  Scenario: An answer no scheme can seal is not sent again
    Given an answering half built with serveAskersBeneath, with maxSendAttempts 2, whose notify of its answer to request 17 is refused because the crypto provider the request arrived under cannot handle the answer's key
    When it answers request 17
    Then the answer is tried once, one warning names the refusal, quoted, and nothing more is tried for request 17

  Scenario: An answer no scheme can seal is still retried under the default by a half built without serveAskersBeneath
    Given an answering half built without serveAskersBeneath, with maxSendAttempts 2, whose preference allows a legacy fallback, and whose notify of its answer to request 17 is refused because the crypto provider the request arrived under cannot handle the answer's key
    When it answers request 17
    Then the answer is tried 2 times, the second under this client's default
