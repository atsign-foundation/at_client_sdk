Feature: A call refused before it is sent says nothing about the connection

  A client reads its connection state from what its remote calls come back
  with: a reply from the atServer says online, as does an error reply that is
  about the request and not about the connection. A command at_lookup refuses
  before sending it, such as one holding a line feed before its end, is no
  reply: the state stays as it was, and a client that has never reached its
  atServer stores no "has been online" marker.

  Races, replay and DoS: none arise; nothing is sent and one state is read.
  Forgery and impersonation: none arise; the refusal is raised on this
  device, about the caller's own command.

  Scenario: A remote call refused before anything is sent leaves the connection state as it was
    Given a client that has never reached its atServer
    When a remote call is refused by at_lookup before anything is sent
    Then the client's connection state is unchanged
    And no "has been online" marker is stored
