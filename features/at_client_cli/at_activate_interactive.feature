Feature: an at_activate interactive session survives a failed command

  A line typed in at_activate interactive that fails is reported and the next
  line runs. A session that ends normally exits 1 if any request failed, and 0
  otherwise.

  Races: none; one line runs at a time, and the loop reads the next only when
  the last has finished.
  Replay: no protocol change; a failed line is not retried.
  DoS: none new; each failed line prints one line, and the person at the
  terminal types each.
  Forgery: the cause printed may be text from the atServer the user chose; the
  one-shot commands print it the same way.
  Impersonation: none new.

  Scenario: a request the atServer refuses does not end the session
    Given an at_activate interactive session
    When a line's request is refused by the atServer
    Then ERROR: <command> : <cause> is printed and the next line runs

  Scenario: a line with an option that does not exist is reported and the next line runs
    Given an at_activate interactive session
    When the user types list --bogus
    Then the mistake is reported as an argument error, nothing is sent, and the next line runs

  Scenario Outline: a command a session does not run is said not to be usable there
    Given an at_activate interactive session
    When the user types <command> with none of its options
    Then it is told the command may not be used in an interactive session

    Examples:
      | command |
      | enroll  |
      | decrypt |

  Scenario: a line that is not UTF-8 text is reported and the next line runs
    Given an at_activate interactive session
    When a line arrives that cannot be decoded as UTF-8
    Then it is said not to be UTF-8 text, the next line runs, and the session exits 1 when it ends

  Scenario Outline: an input mistake is a usage error, in a session and as a one-shot command
    Given at_activate <line> is run as a one-shot command, or typed in an interactive session
    When it reads its arguments
    Then it names what is missing, as an argument error and not as ERROR

    Examples:
      | line                          |
      | fetch                         |
      | delete                        |
      | spp -s !!!!!!                 |
      | spp                           |
      | spp -s ABC123 --spp-file keys |
      | approve                       |
      | otp --expiry soon             |

  Scenario: a line that names standard input for a secret is a usage error
    Given an at_activate interactive session, which reads its commands from standard input
    When the user types spp --spp-file -
    Then it is reported as an argument error and the next line runs

  Scenario Outline: any other failure of a line is reported the same way and the session carries on
    Given an at_activate interactive session
    When a line fails with <failure>
    Then ERROR: <command> : <cause> is printed and the next line runs

    Examples:
      | failure                                                               |
      | an Error thrown while the line's request is made                      |
      | an ArgumentError thrown while the line's request is made              |
      | a RangeError thrown while the line's request is made                  |
      | a FormatException thrown by the command, not by the parse of the line |

  Scenario Outline: a session that ends normally exits 1 if any request failed, and 0 otherwise
    Given an at_activate interactive session
    When <lines> are typed and the session ends with exit
    Then it exits <code>

    Examples:
      | lines                                    | code |
      | a refused request, then a line that runs | 1    |
      | only usage mistakes and unknown commands | 0    |
      | only lines that run                      | 0    |
