Feature: An invitations call that loses its connection while listing throws and changes nothing

  Invitations calls list their collections and act on what they find. A listing whose read loses its
  connection to the atServer ends with that error, which reaches the caller. Each call lists
  everything it needs before it acts (processAcceptances lists the acceptances and the sent
  invitations first), so a listing that fails changes nothing. Only a record that cannot be read is skipped.

  Races: none arise; a failed listing throws before the call acts, and a repeated call lists again.
  Replay: none arises; nothing is sent or authenticated.
  Forgery: none arises; a failed listing adds nothing for the call to act on.
  DoS: the party that ends a connection could already stall a call by not answering; the call now
  reports it instead of acting on a short list.
  Impersonation: none arises; no Atsign's identity is checked or changed.

  Scenario: an invitations listing whose read loses its connection throws and changes nothing
    # test: packages/at_client/test/invitations_flow_test.dart:an invitations listing whose read loses its connection throws and changes nothing
    Given @bob's client routed to his atServer, holding a received invitation he has accepted
    When decline runs for that invitation and the connection goes away while his acceptances are listed
    Then decline throws, isTransportFailure is true for what it throws, and the received invitation and the acceptance are as they were
