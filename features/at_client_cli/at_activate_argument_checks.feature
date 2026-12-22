Feature: at_activate checks what it is given before it sends anything

  at_activate refuses an --expiry or --namespaces value it cannot send as
  typed, by name, before it prompts or connects. It applies no upper limit
  to --expiry: the atServer states its own. A failed otp exits 1. A bad
  registrar certificate is accepted only by the run that asks for it.

  Races: none; each check reads the run's own arguments.
  Replay: no protocol change.
  DoS: none new; a refused value is quoted clipped.
  Forgery: only the user at their own command line supplies these values.
  A bad registrar certificate is accepted only where the user typed
  --allow-bad-registrar-certs, for that run alone.
  Impersonation: none new.

  # --expiry

  Scenario Outline: an --expiry that cannot be sent as typed is refused before anything is sent
    Given at_activate <command> is run with --expiry <value>
    When it reads its arguments
    Then it names the value on stderr and exits 1, having prompted for nothing and connected to nothing

    Examples:
      | command | value      |
      | enroll  | 2h30m      |
      | enroll  | -1h        |
      | enroll  | 500us      |
      | enroll  | ""         |
      | spp     | -1h        |
      | spp     | 0s         |
      | otp     | 2h30m      |
      | otp     | 0s         |
      | otp     | 200000000d |

  Scenario: enroll reads --expiry 0s, or none, as keys that never expire
    Given at_activate enroll is run with --expiry 0s, or with no --expiry
    When it sends its request
    Then the request asks for keys that never expire

  Scenario: spp and otp read an empty --expiry as none given
    Given at_activate spp or otp is run with --expiry ""
    When it sends its request
    Then the request carries no expiry of the user's

  Scenario: otp with --expiry asks for a passcode that lasts that long
    Given at_activate otp is run with --expiry 10m
    When it sends its request
    Then the request asks for a passcode that lasts 10 minutes

  Scenario: an --expiry the atServer refuses ends the command with the atServer's reason
    Given at_activate otp is run with an --expiry longer than its atServer allows
    When the atServer refuses the request
    Then at_activate prints the atServer's reason on stderr and exits 1

  Scenario: an --expiry refused in an interactive session leaves the session running
    Given an at_activate interactive session at a terminal
    When the user types otp with an --expiry that cannot be sent as typed
    Then the value is named on stderr, nothing is sent, and the next line runs

  # otp

  Scenario: otp whose request fails exits 1 and prints no passcode
    Given at_activate otp is run
    When the atServer refuses its request
    Then the reason is on stderr, nothing is on stdout, and it exits 1

  # --namespaces

  Scenario Outline: a --namespaces item that names no namespace or no access is refused before anything is sent
    Given at_activate enroll is run with --namespaces <item>
    When it reads its arguments
    Then it names the item on stderr and exits 1, having sent nothing

    Examples:
      | item        |
      | :rw         |
      | sshrvd:     |
      | sshrvd:rw:x |
      | ""          |

  # help

  Scenario: at_activate help lists the arguments common to all commands
    Given at_activate
    When it is run with help
    Then the usage lists the arguments every command shares

  # The registrar's certificate

  Scenario: a bad registrar certificate is accepted only by the run that asks for it
    Given a registrar whose certificate cannot be verified
    When at_activate onboard is run with --allow-bad-registrar-certs, and again without it
    Then the first run reaches the registrar and the second refuses its certificate
