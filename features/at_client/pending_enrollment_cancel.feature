Feature: An app ends a pending enrollment's wait with stop() or cancel()

  PendingEnrollment.stop() ends the wait awaitApproval or client() is in,
  which throws StoppedException, and keeps the request: its pending keys stay
  in the store, so Atsign.resumeEnrollment picks it up again, whatever app
  and device it was filed under. stop() closes every handshake connection
  its waits built that is still in use, leaves one the app supplied open,
  sends nothing, and does nothing once the wait has ended.

  PendingEnrollment.cancel() ends the wait awaitApproval or client() is in.
  The wait throws AtEnrollmentCancelledException, an AtEnrollmentException,
  once this enrollment's pending keys have left the store, as a denial's do.
  A cancel that cannot remove them throws, and a later cancel tries again.
  Nothing withdraws the request on the atServer: the atSign's manager can
  still approve it, and that approval names keys nobody holds.

  An expired request, which the atServer answers with AT0028 or AT0029, has
  its pending keys removed as a denial does. A denial is the atServer's
  AT0025 alone: a refusal whose text says "denied" keeps the request.

  A store a cancel, a denial or an expiry left with no credential is refused
  by Atsign.open at once with AtNoCredentialException, which says to enroll
  again, before it writes anything or opens a connection.

  AtEnrollmentPendingException's message names each pending enrollment id the
  keyfile records in double quotes, its control characters escaped and each
  clipped at 180 characters, so the message stays on one line. The
  AtEnrollmentException enroll throws for a store already waiting names the
  id, app and device it holds the same way.

  Races: a stop or a cancel and an approval resolve at the write to the
  store. One that lands first leaves nothing written. stop then cancel
  removes the keys; cancel then stop changes nothing. An approval written first
  stands, and if a stop or a cancel lands before client() returns, the
  client it opened is stopped before the stop or cancel returns. A cancel and
  a denial at once both remove the pending keys, once. Of two enroll calls
  into one store at once, one is filed: the check is repeated where the
  request is filed, in the store's one update, or in a create-only write when
  the store has no document yet. The losing call has already sent its
  request, and its message names that enrollment id for the atSign's manager
  to deny. Only the device's own processes can race it. A second
  PendingEnrollment for the same request, in this process or another, that
  cancels it while the first waits leaves the first's approval unfiled: that
  wait throws AtEnrollmentCancelledException. One that files the approval
  first leaves the first to end approved as well. Two waits on one
  PendingEnrollment each build a connection, and stop or cancel stops every
  one still in use, whichever wait started or ended first.
  Replay: none arises; stop and cancel send nothing, and a resume polls the
  same enrollment as before.
  DoS: no poll runs after stop or cancel, on any connection; expiry ends a
  wait that every restart would otherwise resume into the same answer. Of
  the atServer's answers, only AT0025, AT0028 and AT0029 remove a request's
  keys, so no other answer, whatever its text, discards a request.
  Forgery and impersonation: cancel, a denial and expiry remove only this
  enrollment's pending keys, found by atSign and enrollment id. Only the
  atServer the wait polls answers AT0025, and it already decides the
  request. A resume trusts the store it is given, as open does: a pending
  entry planted there still needs the manager's approval, and a passcode
  from an enrolled app to have been submitted at all.

  Scenario: Cancel ends a wait for approval
    Given a pending enrollment waiting in awaitApproval
    When the app calls cancel
    Then awaitApproval throws AtEnrollmentCancelledException, the enrollment's pending keys are gone from the store, and no further poll reaches the atServer

  Scenario: The cancelled wait throws only after the pending keys are gone
    Given a pending enrollment waiting in client(), in a program that exits as soon as client() throws
    When the program calls cancel() without awaiting it
    Then when client() throws AtEnrollmentCancelledException the keyfile holds none of the enrollment's pending keys
    And an approval of the request afterwards leaves nothing for resumeEnrollment or CLIBase to open

  Scenario: Cancel leaves no copy of the pending keys beside a keyfile
    Given a pending enrollment filed in a keyfile
    When the app calls cancel
    Then neither the keyfile nor the copy the file store keeps beside it holds the enrollment's pending keys

  Scenario: An approval that arrives after cancel writes nothing
    Given a pending enrollment whose wait was cancelled
    When the atSign's manager then approves the request
    Then the store holds nothing for the enrollment, and no client is opened

  Scenario: A cancel that lands between the atServer's approval and the write
    Given an approval the atServer has given, not yet written to the store
    When the app calls cancel
    Then nothing is written, the pending keys are gone, and the wait throws AtEnrollmentCancelledException

  @race
  Scenario: A cancel while client() opens the approved client
    Given an approval already written to the store, and client() opening a client on it
    When the app calls cancel
    Then cancel returns once that client has stopped, so the atSign opens again on the approved keys at once; client() throws AtEnrollmentCancelledException saying the approval was written, approved is true, and the approved keys stay in the store

  Scenario: Cancel after approval does nothing
    Given a pending enrollment whose client() has returned an open client
    When the app calls cancel
    Then the client keeps running and the store keeps the approved keys

  Scenario: A repeat cancel does nothing
    Given a pending enrollment whose wait was cancelled
    When the app calls cancel again
    Then it completes without error and nothing more changes

  Scenario: A cancel that cannot remove the pending keys throws
    Given a pending enrollment waiting in awaitApproval, in a store that cannot be updated
    When the app calls cancel
    Then the wait throws AtEnrollmentCancelledException, and cancel throws the store's failure

  Scenario: A cancel after one that failed removes the pending keys
    Given a pending enrollment whose cancel threw because the store could not be updated
    When the app calls cancel again once the store can be updated
    Then the enrollment's pending keys are gone from the store

  Scenario: A wait the atServer refuses for another reason keeps the request, even when its text says denied
    Given a pending enrollment waiting in awaitApproval, and an atServer that refuses the wait with an error other than AT0025 whose text contains "denied"
    When the wait ends
    Then awaitApproval throws an AtEnrollmentException that is not an AtEnrollmentDeniedException, and the enrollment's pending keys stay in the store for resumeEnrollment

  Scenario: A connection the app supplied is left open
    Given a pending enrollment built with a connection the app supplied, waiting in awaitApproval
    When the app calls cancel
    Then the wait throws AtEnrollmentCancelledException, no further poll runs on that connection, and the connection is neither stopped nor closed

  Scenario: Cancel before anyone waits
    Given a pending enrollment nobody is waiting on
    When the app calls cancel
    Then its pending keys are gone, and a later awaitApproval throws AtEnrollmentCancelledException

  Scenario: A stopped connection ends the wait at once
    Given at_auth waiting for approval on a connection
    When the connection is stopped
    Then the wait throws StoppedException at the next poll, without spending its retry budget

  Scenario: A cancel signal that fails ends the wait
    Given at_auth waiting for approval with a cancel signal
    When the signal completes with an error
    Then the wait throws StoppedException, at once during a pause and otherwise once the poll in flight has answered, and no error escapes it

  Scenario: Stop ends a wait and keeps the request
    Given a pending enrollment waiting in awaitApproval, on a connection it built
    When the app calls stop
    Then awaitApproval throws StoppedException, no further poll reaches the atServer, the connection is closed, and the pending keys stay in the store

  Scenario: A stopped request resumes
    Given a pending enrollment whose wait was stopped
    When the app calls Atsign.resumeEnrollment
    Then it waits again on the same enrollment id, with no new request

  Scenario: Stop leaves a connection the app supplied open
    Given a pending enrollment waiting on a connection the app supplied
    When the app calls stop
    Then the wait throws StoppedException, and the connection is neither stopped nor closed

  Scenario: A repeat stop does nothing
    Given a pending enrollment whose wait was stopped
    When the app calls stop again
    Then it completes without error, and nothing more changes

  Scenario: Stop before anyone waits
    Given a pending enrollment nobody is waiting on
    When the app calls stop
    Then a later awaitApproval throws StoppedException, and the pending keys stay

  Scenario: Cancel after stop abandons
    Given a pending enrollment whose wait was stopped
    When the app calls cancel
    Then the pending keys are gone

  Scenario: An approval landing as stop does is not written, and the next resume completes it
    Given an approval the atServer has given, not yet written to the store
    When the app calls stop
    Then nothing is written, the pending keys stay, and the wait throws StoppedException; a later resume finds the request approved and completes the keys

  @race
  Scenario: Stop while client() opens the approved client
    Given an approval already written, and client() opening a client on it
    When the app calls stop
    Then stop returns once that client has stopped, so the atSign opens again on the approved keys at once; client() throws StoppedException saying the approval was written, approved is true, and the approved keys stay

  @race
  Scenario: A second stop or cancel while the first waits for client()
    Given a stop or cancel waiting for client() to stop the client it opened
    When the app calls stop or cancel again
    Then that call also returns once the client has stopped

  @race
  Scenario: A stop or cancel awaited inside client()'s own work
    Given client() awaiting a key store or connection that awaits stop or cancel
    When that call runs
    Then it returns without waiting for client(), which then ends leaving no client live

  Scenario: An AT0025 denial ends the wait with AtEnrollmentDeniedException and removes the pending keys
    Given a pending enrollment whose request the atServer answers with AT0025
    When the wait polls
    Then awaitApproval throws AtEnrollmentDeniedException, and the enrollment's pending keys are gone from the store

  Scenario: An expired request's keys go, as a denial's do
    Given a pending enrollment whose request the atServer reports as expired, with AT0028 or AT0029
    When the wait polls
    Then awaitApproval throws AtEnrollmentExpiredException, and the enrollment's pending keys are gone from the store

  Scenario: The one pending enrollment resumes with no names
    Given a store holding one pending enrollment
    When the app calls resumeEnrollment with no app or device
    Then it gets that enrollment

  Scenario: The one pending enrollment resumes whatever app and device are given
    Given a store holding one pending enrollment for app wavi on device phone
    When the app calls resumeEnrollment naming app buzz on device tablet
    Then it gets that enrollment, with app wavi and device phone

  Scenario: A store holding two pending requests resumes the one its enrollmentId field names, else the first, with a warning
    Given a store holding two pending requests, e-one and e-two
    When the app calls resumeEnrollment
    Then it gets the one the store's enrollmentId field names, else e-one, and a warning says the store holds 2 pending enrollments and names the one resumed

  Scenario: Cancelling each request in turn empties a store holding two
    Given a store holding two pending requests
    When the app resumes and cancels, and again
    Then it cancels e-one, then e-two, and the store holds none

  Scenario: A resume refuses keys it cannot read, as open does
    Given an AtKeys store for @alice that cannot be read
    When an app calls Atsign.resumeEnrollment for @alice
    Then it throws AtKeysUnusableException with cause unreadable, naming the AtKeys store, and opens no connection

  Scenario: A resume refuses keys recorded for another Atsign
    Given an AtKeys store whose atsign is @bob, holding @bob's pending enrollment
    When an app calls Atsign.resumeEnrollment for @alice
    Then it throws AtKeysUnusableException with cause anotherAtsign, the store is unchanged, and it opens no connection

  Scenario Outline: A store already waiting on an enrollment for an Atsign refuses another, before anything is sent
    Given a store holding a pending enrollment for @alice from app wavi on device phone
    When app <app> on device <device> asks to enroll @alice into that store
    Then enroll throws AtEnrollmentException naming that enrollment, wavi and phone, and nothing is sent to the atServer
    Examples:
      | app  | device |
      | wavi | phone  |
      | wavi | laptop |
      | buzz | phone  |

  Scenario: A refusal to enroll into a waiting store names what it holds quoted and escaped
    Given a store holding a pending enrollment for @alice whose id holds a line feed, filed by app "wa<ESC>vi" on device "phone"
    When app buzz on device tablet asks to enroll @alice into that store
    Then enroll throws AtEnrollmentException naming the id, the app and the device in double quotes on one line, the line feed shown as \u000a and the ESC as \u001b, and nothing is sent to the atServer

  @race
  Scenario: An approval of a request another wait has cancelled files nothing
    Given a pending enrollment waiting in awaitApproval, and a second PendingEnrollment for the same request from resumeEnrollment
    When the second cancels and then the manager approves the request
    Then the first wait throws AtEnrollmentCancelledException naming the enrollment and saying the manager can revoke it, and the store holds no pending keys and no live keys

  @race
  Scenario: Two waits on one request both end approved when the manager approves it
    Given a pending enrollment waiting in awaitApproval, and a second PendingEnrollment for the same request from resumeEnrollment, also waiting
    When the manager approves the request
    Then both waits end approved, and the store holds the enrollment's live keys and nothing pending

  @race
  Scenario Outline: stop reaches every connection the waits on one pending enrollment built
    Given two waits on one pending enrollment, each on a connection awaitApproval built, <state>
    When stop is called
    Then every wait still running has its connection stopped by that call, makes no further poll, and throws StoppedException

    Examples:
      | state                                            |
      | both still waiting                               |
      | the second started after the first and has ended |
      | the first has ended                              |

  @race
  Scenario Outline: cancel reaches every connection the waits on one pending enrollment built
    Given two waits on one pending enrollment, each on a connection awaitApproval built, <state>
    When cancel is called
    Then every wait still running has its connection stopped by that call, makes no further poll, and throws AtEnrollmentCancelledException

    Examples:
      | state                                            |
      | both still waiting                               |
      | the second started after the first and has ended |
      | the first has ended                              |

  @race
  Scenario: Two enrolls on one store at once file one request
    Given keys for @alice that do not exist yet
    When the device enrolls @alice as "wavi" and as "buzz" at once
    Then one enroll returns its pending enrollment
    And the other throws AtEnrollmentException naming the enrollment id it sent, for the atSign's manager to deny
    And the keys hold only the returned enrollment's request

  Scenario: A keyfile left empty by a denial or a cancel is refused at once
    Given a keyfile whose enrollment request was denied, or cancelled, and so holds no credential
    When a program opens it
    Then the open throws at once a refusal saying the keyfile holds no credential and to enroll again, nothing is written to the keyfile, and no connection is attempted

  Scenario: Atsign.open names the pending enrollment ids a keyfile records quoted and escaped
    Given a keyfile holding two pending enrollments for @alice, one whose id holds a line feed
    When Atsign.open runs for @alice
    Then the AtEnrollmentPendingException's message names each id in double quotes on one line, the line feed shown as \u000a
