Feature: at_activate shows the namespaces it approves

  auto_approve, and approve with name patterns, print the namespaces each
  matching request asks for before approving it, sorted by name, each as
  name:access.

  Races: the namespaces are read from the atServer just before the approval,
  and an atServer never changes the namespaces of a request it holds.
  Replay and impersonation: none arise; the approval goes through the client
  as before.
  DoS: one more read for each matching request auto_approve hears of.
  Forgery: the namespaces come from the atServer's record of the request, not
  from the notification that announces it, and each name is escaped and
  clipped as the app and device names are.

  Scenario: auto_approve shows the namespaces a matching request asks for before approving it
    Given auto_approve is listening
    When a matching request asking for wavi:rw and buzz:r arrives
    Then stdout names buzz:r and wavi:rw before the approval is sent
    And the request is approved

  Scenario: approve with name patterns shows each matching request's namespaces before approving it
    Given two pending requests that match the patterns
    When approve runs with those patterns
    Then stdout names each request's namespaces before that request's approval is sent
