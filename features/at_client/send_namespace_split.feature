Feature: NotificationService.send reads a name's namespace as its last segment

  send(to:, idAndNamespace:) takes a record's whole name below the owner and
  splits it at the last dot into an id and a namespace, as AtKey.fromString,
  notify(NotificationParams), the receive transformer and the atServer do. So
  order42.orders.my_app is the id order42.orders in the namespace my_app. The
  name on the wire, the ciphertext binding and the level a share is sealed at
  are the same whichever dot the name is split at. A send to the client's own
  atSign picks the namespace key a put of the same name would, and
  sealToNamespace names a deeper one.

  Races: none arise; the split is a pure function of the name the caller
  passes.
  Replay: none arise; the wire command and the ciphertext are unchanged, so a
  notification means to the recipient what it meant before.
  DoS: none arise; the split is one string cut, and a send does no more work
  than before.
  Forgery and impersonation: none arise; only the client-side split changes,
  and the atServer checks the sender of every notify: as before.

  Scenario: The name is split at its last dot
    Given a client sending to bob
    When it sends order42.orders.my_app, or a.b.c
    Then the key is order42.orders and the namespace my_app, or the key a.b and the namespace c

  Scenario: A two-segment name keeps its id and namespace
    Given a client sending to bob
    When it sends note.wavi
    Then the key is note and the namespace wavi

  Scenario: The wire name is unchanged
    Given a client sending to bob
    When it sends a.b.c
    Then the notify: command names @bob:a.b.c@alice and is otherwise byte-for-byte as before

  Scenario: A share's body decrypts at the recipient whichever level the recipient's namespace key is at
    Given bob holds his namespace key only at orders.my_app, or only at my_app
    When alice sends order42.orders.my_app with a body
    Then bob decrypts the body
    And the notification names the level its content key is filed at

  Scenario: A send to this client's own atSign picks the namespace key a put of that name would
    Given alice advertises a namespace key at orders.my_app that this enrollment does not hold, and holds none at my_app
    When alice sends order42.orders.my_app to alice
    Then it is refused with NamespaceKeyUnavailableException where a put of the same name is, or uses the legacy provider where a put of the same name does
    Given this enrollment holds the key at orders.my_app
    When alice sends order42.orders.my_app to alice
    Then the body is sealed at orders.my_app, as a put of the same name is

  Scenario: sealToNamespace seals a send at a deeper namespace
    Given alice advertises a namespace key at orders.my_app that this enrollment does not hold
    When alice sends order42.orders.my_app to alice with sealToNamespace orders.my_app
    Then the body is sealed with at/symmetric/AES/GCM at orders.my_app

  Scenario: A name without an id and a namespace on either side of its last dot is refused
    Given a client sending to bob
    When it sends wavi, .wavi, wavi., a.b. or .a.b
    Then it throws ArgumentError before anything is encrypted or sent
