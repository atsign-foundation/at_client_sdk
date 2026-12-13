Feature: at_activate enroll on a keyfile whose enrollment has already completed

  at_activate enroll run on a keyfile that holds no pending request, and holds
  the live keys of one enrollment recorded under the app name, device name and
  namespaces the run asks for, confirms that enrollment with the atServer by
  one PKAM instead of refusing the keyfile. When the atServer accepts it,
  enroll sends no request, opens the client and gives its start-up the 30
  seconds a first run gives it, says the Atsign is already enrolled, and exits
  0. App and device names compare exactly; namespaces compare as a set, their
  names lowercased and their access exact. Live keys recorded under other
  names, or under none, are refused as before, and a refusal leaves the
  keyfile as it was.

  Races: a run that finds the request pending while another process on this
  device files its approval ends as it does today, saying the enrollment
  already completed, and its next run exits 0. Two runs that both find live
  keys both confirm; neither can file a request, because Atsign.enroll still
  checks the store where it files.
  Replay: none arises; the confirmation is one PKAM over a fresh connection,
  answering the atServer's challenge for that connection, and the passcode is
  not sent.
  DoS: none arises; a re-run costs one PKAM, one open and up to 30 seconds of
  start-up, and files no request for the manager to decide.
  Forgery and impersonation: "already enrolled" is said only after the
  atServer accepts the keyfile's keys by PKAM. The recorded names decide only
  whether to confirm or refuse as before, and whoever can write the keyfile
  already holds the device's credential.

  Scenario: enroll on a keyfile holding the live keys it asks for confirms them and exits 0
    # packages/at_client_cli/test/enroll_already_enrolled_test.dart
    #   test 'enroll on a keyfile holding the live keys it asks for confirms them and exits 0'
    Given a keyfile holding @alice's live keys for enrollment <id>, recorded as app "buzz" on device "phone" with namespaces "buzz:rw", and no pending request
    When at_activate enroll runs for @alice with app "buzz" on device "phone" and namespaces "buzz:rw" on that keyfile, and the atServer accepts enrollment <id>
    Then it sends no enrollment request, prints "Enrollment ID: <id>" and says @alice is already enrolled as <id>, opens the client and awaits its start-up, and exits 0

  Scenario: enroll compares namespace names lowercased
    # packages/at_client_cli/test/enroll_already_enrolled_test.dart
    #   test 'enroll compares namespace names lowercased'
    Given a keyfile holding @alice's live keys for enrollment <id>, recorded as app "buzz" on device "phone" with namespaces "buzz:rw", and no pending request
    When at_activate enroll runs for @alice with app "buzz" on device "phone" and namespaces "BUZZ:rw" on that keyfile, and the atServer accepts enrollment <id>
    Then it sends no enrollment request, says @alice is already enrolled as <id>, and exits 0

  Scenario Outline: enroll on live keys the atServer refuses names the cause, changes nothing and exits 1
    # packages/at_client_cli/test/enroll_already_enrolled_test.dart
    #   test 'enroll on live keys the atServer refuses names the cause, changes nothing and exits 1'
    Given a keyfile holding @alice's live keys for enrollment <id>, recorded as app "buzz" on device "phone" with namespaces "buzz:rw", and no pending request
    When at_activate enroll runs for @alice with app "buzz" on device "phone" and namespaces "buzz:rw" on that keyfile, and the atServer refuses enrollment <id> with <code>
    Then it sends no enrollment request, says enrollment <id> <says>, leaves the keyfile as it was, and exits 1

    Examples:
      | code   | says                                                   |
      | AT0027 | is revoked, and the Atsign's manager can unrevoke it    |
      | AT0029 | has expired or the atServer no longer holds it          |
      | AT0401 | did not authenticate                                    |

  Scenario: enroll on live keys it cannot confirm because the atServer cannot be reached exits 75
    # packages/at_client_cli/test/enroll_already_enrolled_test.dart
    #   test 'enroll on live keys it cannot confirm because the atServer cannot be reached exits 75'
    Given a keyfile holding @alice's live keys for enrollment <id>, recorded as app "buzz" on device "phone" with namespaces "buzz:rw", and no pending request
    When at_activate enroll runs for @alice with app "buzz" on device "phone" and namespaces "buzz:rw" on that keyfile, and the atServer cannot be reached
    Then it sends no enrollment request, says the atServer could not be reached to confirm enrollment <id> and nothing was changed, and exits 75

  Scenario Outline: enroll on live keys recorded under other names refuses the keyfile as before
    # packages/at_client_cli/test/enroll_already_enrolled_test.dart
    #   test 'enroll on live keys recorded under other names refuses the keyfile as before'
    Given a keyfile holding @alice's live keys for enrollment <id>, recorded as app "buzz" on device "phone" with namespaces "buzz:rw", and no pending request
    When at_activate enroll runs for @alice with app "<app>" on device "<device>" and namespaces "<namespaces>" on that keyfile
    Then it makes no PKAM, sends no enrollment request, says to give a new enrollment an AtKeys store of its own, and exits 1

    Examples:
      | app  | device | namespaces       |
      | wavi | phone  | buzz:rw          |
      | buzz | tablet | buzz:rw          |
      | buzz | phone  | buzz:r           |
      | buzz | phone  | buzz:rw,wavi:rw  |

  Scenario: enroll on live keys with no recorded names refuses the keyfile as before
    # packages/at_client_cli/test/enroll_already_enrolled_test.dart
    #   test 'enroll on live keys with no recorded names refuses the keyfile as before'
    Given a keyfile holding @alice's live keys with no app, device or namespaces recorded, and no pending request
    When at_activate enroll runs for @alice with app "buzz" on device "phone" and namespaces "buzz:rw" on that keyfile
    Then it makes no PKAM, sends no enrollment request, says to give a new enrollment an AtKeys store of its own, and exits 1
