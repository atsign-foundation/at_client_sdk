Feature: at_activate shows, and can limit, the namespaces it approves

  auto_approve, and approve with name patterns, print the namespaces each
  matching request asks for before approving it, sorted by name, each as
  name:access.

  With --namespaces <list>, in the form enroll takes, both approve only the
  requests within the list: every namespace the request asks for is covered by
  an entry of it with at least the access asked for. Names are compared
  lowercased, and * covers every namespace except __manage. A request outside
  the list is passed over: it is reported on stderr and left pending, and it
  does not count towards --limit. The list also applies to approve -i <id> and
  to auto --approve-existing.

  Races: the namespaces are read from the atServer just before the approval,
  and an atServer never changes the namespaces of a request it holds.
  Replay and impersonation: none arise; the approval goes through the client
  as before.
  DoS: one more read for each matching request auto_approve hears of, and one
  stderr line for each it passes over.
  Forgery: the namespaces come from the atServer's record of the request, not
  from the notification that announces it, and each name is escaped and
  clipped as the app and device names are. What is compared with the list is
  the name as the atServer holds it.

  Scenario: auto_approve shows the namespaces a matching request asks for before approving it
    Given auto_approve is listening
    When a matching request asking for wavi:rw and buzz:r arrives
    Then stdout names buzz:r and wavi:rw before the approval is sent
    And the request is approved

  Scenario: approve with name patterns shows each matching request's namespaces before approving it
    Given two pending requests that match the patterns
    When approve runs with those patterns
    Then stdout names each request's namespaces before that request's approval is sent

  Scenario: a request within the list is approved
    Given auto_approve is listening with --namespaces wavi:rw,buzz:r
    When a matching request asking for wavi:r and buzz:r arrives
    Then it is approved

  Scenario: a request asking for a namespace outside the list is passed over
    Given auto_approve is listening with --namespaces wavi:rw,buzz:r
    When a matching request asking for wavi:rw and notes:rw arrives
    Then no approval is sent, and stderr says notes:rw is outside the list
    And the request stays pending, does not count towards the limit, and auto_approve goes on listening

  Scenario: a request asking for more access than listed is passed over
    Given auto_approve is listening with --namespaces wavi:rw,buzz:r
    When a matching request asking for buzz:rw arrives
    Then no approval is sent, and stderr says buzz:rw is more than the list allows

  Scenario: every namespace, and managing enrollments, pass only when the list names them
    Given auto_approve is listening with --namespaces wavi:rw
    When a matching request asking for *:rw arrives, and then one asking for __manage:rw
    Then neither is approved
    And with --namespaces *:rw a request for *:rw is approved and one for __manage:rw still is not

  Scenario: a list that cannot be read is refused before anything is sent
    When auto_approve is started with --namespaces wavi
    Then it exits with the usage error enroll --namespaces gives for that text, and no connection is made

  Scenario: without the option, a matching request is approved whatever it asks for
    Given auto_approve is listening with no --namespaces
    When a matching request asking for *:rw arrives
    Then its namespaces are shown and it is approved

  Scenario: any entry of the list that covers a namespace is enough
    Given pending requests for notes:rw, *:rw and __manage:rw
    When approve runs with --namespaces *:rw,notes:r, in either order
    Then the requests for notes:rw and *:rw are approved
    And the request for __manage:rw is not
    And with notes listed twice, as notes:rw and Notes:r in either access order, a request for notes:rw is approved

  Scenario: a name in the list matches that namespace exactly
    Given pending requests for data.wavi:rw, data.wavi:r and wavi:r
    When approve runs with --namespaces wavi:r
    Then only the request for wavi:r is approved
    And stderr says data.wavi:rw and data.wavi:r are not in the list

  Scenario: approve and auto refuse a list giving an access other than r or rw, before anything is sent
    When approve or auto is started with --namespaces giving wavi the access RW, wr or w
    Then stderr gives a usage error naming that item, and the exit code is not 0
    And no connection is made

  Scenario: a request that names no namespaces is not within any list
    Given auto_approve is listening with --namespaces *:rw
    When a matching request that names no namespaces arrives
    Then no approval is sent, and stderr says it names no namespaces
    And auto_approve goes on listening

  Scenario: approve and auto take -n for --namespaces, as enroll does
    When the options of enroll, approve and auto are read
    Then -n is --namespaces in each

  Scenario: approve -i exits 1 when --namespaces passes over the request it names, where name patterns leave the exit code 0
    Given a pending request that --namespaces wavi:r passes over
    When approve -i names it with that list
    Then no approval is sent, stderr says why and nothing of an error, and it exits 1
    And approve with name patterns passes over the same request, approves the rest and exits 0
    And in an interactive session at a terminal the same approve -i line is a failed command, so the session exits 1
