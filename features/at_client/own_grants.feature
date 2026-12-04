Feature: A client reads its own grants, from its keys store first

  client.ownGrants(), on the exported AtClientEnrollments extension, gives
  the grants of the credential a client authenticates with: whether they are
  its Atsign's primary keys, and the namespaces and access its enrollment
  holds. It answers, or it throws an AtException; it never guesses. The one
  exception it throws that is not an AtException is StoppedException, when a
  stopped client must ask its atServer.

  An approved enrollment's namespaces never change, so grants the keys store
  records for the client's enrollment are the atServer's. The client reads
  them there first, for ownGrants and for its own local access check, and
  asks the atServer for the enrollment record only when the keys store
  records none. A post-quantum start records grants only where none are
  recorded, only from the atServer's well-formed answer, and never replaces
  them. A retrofit whose recorded grants name no app or device takes those
  two names, and nothing else, from the atServer's record, and writes them
  nowhere.

  A revoked or expired enrollment whose keys store records its grants is
  therefore not told so by its first local operation: the refusal comes from
  its first operation that reaches the atServer, or from sync.

  Races: reads that arrive together share one fetch, and the answer kept is
  kept for one enrollment id; scenarios below.
  Replay: nothing new is sent. A read with grants recorded sends nothing; one
  without, or a due retrofit missing a name, sends the enroll:fetch the
  client sends today, on a connection authenticated with a fresh challenge.
  DoS: only the client's own atServer can delay a read, and only when the keys
  store records no grants, for the network timeout; a failure is not kept,
  so a retry loop is the caller's. A scenario below. A due retrofit missing a
  name waits the same timeout on the atServer it is about to enroll with.
  Forgery: recorded grants are written by whoever holds the keys store, who
  holds the keys already; a false value changes only what this client
  believes, and the atServer decides every operation. A malformed record is
  refused, never read as a grant or as no limit. A scenario below. A retrofit
  takes only the app and device names from the atServer's record, never its
  grants; that atServer approves the retrofit, so it holds more than the
  names.
  Impersonation: the read takes no id; it reads the client's own enrollment,
  and the answer kept for one id is not given for another. Scenarios below.

  Scenario: A client on its Atsign's primary keys has no limit, and asks nothing
    Given a client whose keys name no enrollment, or name "primary"
    When it reads its own grants
    Then they say they are primary keys, with "*: rw" and "__manage: rw"
    And the atServer was asked nothing

  Scenario: An enrolled client whose keys store records its grants reads them there, and asks nothing
    Given an enrolled client whose keys store records "sshrvd: r" then "sshnp: rw" for its enrollment
    When it reads its own grants twice
    Then both answers are "sshrvd: r" then "sshnp: rw", in the recorded order, and are not primary keys
    And neither answer can be changed
    And the atServer was asked nothing

  Scenario: The enrollment record read from the keys store says approved
    Given an enrolled client whose keys store records "sshnp: rw" for its enrollment
    When the client reads its enrollment record
    Then the record holds "sshnp: rw", the recorded app and device names, and the status approved
    And the atServer was asked nothing

  Scenario: An enrolled client whose keys store records no grants fetches its enrollment record, once
    Given an enrolled client whose keys store records no grants for its enrollment
    And an atServer whose record for it holds "sshnp: rw"
    When it reads its own grants twice
    Then both answers are "sshnp: rw"
    And one enrollment record was fetched, for the client's own enrollment

  Scenario: Grants recorded as an empty set read as an empty map
    Given an enrolled client whose keys store, or whose atServer's record, holds an empty set of namespaces
    When it reads its own grants
    Then they are an empty map and are not primary keys

  @dos
  Scenario: A silent atServer does not delay a client whose keys store records its grants
    Given an enrolled client whose keys store records "sshnp: rw"
    And an atServer that takes the connection and never answers
    When it reads its own grants
    Then they are "sshnp: rw", answered without waiting for the atServer

  Scenario: With no grants recorded and no atServer in reach, the record local storage holds answers, until the atServer is back
    Given an enrolled client whose keys store records no grants
    And local storage holds the enrollment record an older onboarding left, granting "sshnp: r"
    And an atServer that cannot be reached
    When it reads its own grants
    Then they are "sshnp: r"
    And the next read asks the atServer again

  @forgery
  Scenario: The record local storage answered is not given once the atServer is back
    Given an enrolled client that read "sshnp: r" from the record local storage holds, while no atServer was in reach
    And an atServer that is back, whose answer is not an enrollment record
    When it reads its own grants twice more
    Then each read throws an AtException and asks the atServer again

  @forgery
  Scenario: A client that cannot tell what its grants are gets an AtException, never a guess
    Given an enrolled client whose keys store records no grants
    And one of: no atServer in reach and no record in local storage; an
      atServer that refuses the fetch; an answer that is not an enrollment
      record; a record with no namespaces; a record with an access that is
      not text
    When it reads its own grants
    Then an AtException is thrown that names the enrollment and the cause
    And it does not hold the reply's text
    And the next read asks the atServer again

  Scenario: A stopped client's read ends as its stop
    Given an enrolled client whose keys store records no grants, and that has stopped
    And its keys store is open, or has been closed by the stop
    When it reads its own grants
    Then a StoppedException is thrown

  Scenario: A stopped client whose keys store records its grants still answers them
    Given an enrolled client whose keys store records "sshnp: rw", and that has stopped
    When it reads its own grants
    Then they are "sshnp: rw"

  @race
  Scenario: Reads that arrive together share one fetch
    Given an enrolled client whose keys store records no grants, and whose atServer has not yet answered
    When two reads of its own grants are made at once
    Then one enrollment record is fetched and both reads get it

  @race @impersonation
  Scenario: The record kept for one enrollment is not given for another
    Given a client that has read its enrollment record as enrollment e-1, granted "sshnp: rw"
    When its enrollment id becomes e-2, granted "sshrvd: r", and it reads its own grants
    Then they are "sshrvd: r", read for e-2

  @impersonation
  Scenario: A client with no local store does not read as primary
    Given an enrolled client with no local secondary
    When it reads its own grants
    Then an AtException is thrown

  Scenario: A revoked enrollment whose keys store records its grants still writes locally
    Given an enrolled client whose keys store records "sshnp: rw"
    And an atServer that has revoked its enrollment
    When it puts x.sshnp locally
    Then the put is accepted, without asking the atServer for the enrollment record

  Scenario: A post-quantum start leaves recorded grants as they are
    Given a client at a post-quantum posture whose keys store records "sshnp: rw" for its enrollment
    When it starts
    Then the keys store's grants for its enrollment are not written
    And no warning says the grants have changed

  Scenario: A post-quantum start records grants where none are recorded
    Given a client at a post-quantum posture whose keys store holds its enrollment's keys but no grants
    And an atServer whose record for it holds "sshnp: rw"
    When it starts
    Then the keys store records "sshnp: rw" for its enrollment
    And at_auth's keys store reader reads the written entry, its keys included, and finds "sshnp: rw"

  @forgery
  Scenario: A post-quantum start records only grants its local store keeps as the atServer's
    Given a client at a post-quantum posture whose keys store holds its enrollment's keys but no grants
    And the record it reads is the one local storage answers while no atServer is in reach, or one with an access that is not text
    When it starts
    Then the keys store records no grants for its enrollment

  Scenario: A retrofit takes the app and device name its keys store does not record from the atServer
    Given an enrolled client whose keys store records its grants but no app or device name, and a retrofit is due
    When it starts and the atServer answers enroll:fetch
    Then the retrofit requests the new enrollment with the app and device name from the atServer's record and the recorded grants
    And the keys store's recorded grants are unchanged

  Scenario: A retrofit whose atServer cannot name the app and device comes up on the current enrollment
    Given an enrolled client whose keys store records its grants but no app or device name, and a retrofit is due
    When it starts and the atServer's enroll:fetch fails, or answers a record that names no app or device
    Then it logs that the record names no app and device to carry over, comes up on its current enrollment, and nothing is written

  Scenario: A retrofit whose keys store records the app and device name asks the atServer nothing for them
    Given an enrolled client whose keys store records its grants and its app and device name, and a retrofit is due
    When it starts
    Then no enrollment record is fetched
    And the retrofit requests the new enrollment with the recorded names and grants

  @forgery
  Scenario: An approver whose own enrollment record is missing conveys nothing
    Given an enrolled approver whose keys store records no grants, and whose atServer has no record of its own enrollment
    When it approves a request, whose key it mints or which carries its own
    Then an AtException is thrown, and no envelope is written
    And a request whose key it would mint stays pending
    And for one already approved, the exception carries the approval
