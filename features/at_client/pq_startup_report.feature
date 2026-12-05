Feature: A program can tell what post-quantum start-up did, not only that it finished

  A client's post-quantum start-up runs its steps after the client opens, and
  each step logs what fails rather than throwing, so finishing says nothing
  about what worked. The client's PQ start-up (pqBootstrap) now also gives a
  report, a future that completes in the same moment as startupComplete,
  whatever start-up did. A program may await either; it bounds the wait
  itself, with timeout. The report says four things: how start-up ended
  (finished, stopped, failed before its steps ran, or nothing was asked of
  it), the retrofit's outcome, whether every signing key this enrollment
  holds has a link recorded in its own advertisement (not whether that link
  verifies to the signing root), and which signing keys this enrollment
  holds and this build can sign with.
  It states facts and decides nothing: what to refuse on is the program's
  choice. Whether each namespace's key is published and held stays with
  ensureReachable, which asks live.

  The retrofit, which replaces an enrollment whose authentication key is
  weaker than the posture asks for, runs before start-up begins, so its
  outcome is also readable at once from the client after it opens: a program
  can refuse an enrollment that was not replaced without waiting for
  start-up.

  Races: the report is taken once, when start-up ends, and never changes
  after; a fact that changes later (a link made by a later start, a key
  conveyed afterwards) is not in it. The retrofit's outcome is settled before
  the client opens. Replay: nothing new crosses the wire, and reading the
  report makes no request. DoS: only the client's own atServer, or whatever
  holds the keyfile's lock, can hold start-up up, and both already hold more;
  start-up always ends, so the report always completes. Forgery and
  impersonation: the report records what this client did and was told by its
  own atServer, which could already refuse it everything; it names the atSign
  and the enrollment it is about, and carries no key material.

  Scenario: The report completes when start-up finishes
    Given a pqActive client whose start-up runs every step
    When start-up finishes
    Then the report completes at the same moment as startupComplete, saying start-up finished, and naming the atSign and the enrollment

  Scenario: A replaced enrollment is reported at once and in the report
    Given a pqActive client opened on an enrollment whose authentication key is weaker than the posture asks for
    When the retrofit replaces that enrollment
    Then the client reports at once that it was replaced, naming the old and the new enrollment, and the report says the same

  Scenario: An enrollment that needs no retrofit says so
    Given a pqActive client whose enrollment already authenticates as the posture asks
    When it opens
    Then the client reports at once that no retrofit was due

  Scenario: A retrofit that does not happen is reported with its reason
    Given a pqActive client whose enrollment is due a retrofit
    When the retrofit fails
    Then the client still opens on the enrollment it had, and reports at once that the enrollment was not replaced, with the reason

  Scenario: Linked own keys are reported
    Given a pqActive client whose start-up links this enrollment's keys to the atSign's signing root
    When start-up finishes
    Then the report says this enrollment's own keys are linked

  Scenario: Own keys start-up could not link are reported
    Given a pqActive client whose atServer refuses to link this enrollment's keys
    When start-up finishes
    Then the report says this enrollment's own keys are not linked, and start-up still finished

  Scenario: The signing keys in use are reported
    Given a pqActive client whose enrollment holds an ML-DSA-65 data signing key
    When start-up finishes
    Then the report names ML-DSA-65 among the signing keys this enrollment holds

  Scenario: A stopped client's report says so
    Given a pqActive client whose start-up has steps still to run
    When the client is stopped
    Then the report completes, saying start-up was stopped

  Scenario: A client asked to do no post-quantum start-up says nothing was asked
    Given a client at the legacy posture
    When it opens
    Then the report completes, saying nothing was asked of start-up

  Scenario: Start-up that fails before its steps still ends
    Given a pqActive client whose start-up throws before its first step
    When start-up runs
    Then startupComplete and the report both complete, the report saying start-up failed before its steps, with the error

  Scenario: A program can name the sealing-scheme refusal
    Given a program that imports package:at_client/at_client.dart
    When a send is refused because the recipient advertises no key this client can seal to
    Then the program can catch it as SealingSchemeMismatchException
