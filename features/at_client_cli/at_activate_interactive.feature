Feature: an at_activate interactive session survives a failed command at a terminal and stops at one when piped

  A line typed at a terminal in at_activate interactive that fails is reported
  and the next line runs. A session that ends normally exits 1 if any request
  failed, and 0 otherwise. A session whose standard input is not a terminal,
  a pipe or a file, stops at the first line that did not work and exits 1, so
  a script never runs the lines after a failure.

  Races: none; one line runs at a time, and the loop reads the next only when
  the last has finished.
  Replay: no protocol change; a failed line is not retried.
  DoS: none new; each failed line prints one line, and the person at the
  terminal types each.
  Forgery: the cause printed may be text from the atServer the user chose; the
  one-shot commands print it the same way.
  Impersonation: none new.

  Scenario: a request the atServer refuses does not end the session
    Given an at_activate interactive session at a terminal
    When a line's request is refused by the atServer
    Then ERROR: <command> : <cause> is printed and the next line runs

  Scenario: a line with an option that does not exist is reported and the next line runs
    Given an at_activate interactive session at a terminal
    When the user types list --bogus
    Then the mistake is reported as an argument error, nothing is sent, and the next line runs

  Scenario Outline: a command a session does not run is said not to be usable there
    Given an at_activate interactive session at a terminal
    When the user types <command> with none of its options
    Then it is told the command may not be used in an interactive session

    Examples:
      | command |
      | enroll  |
      | decrypt |

  Scenario: a line that is not UTF-8 text is reported and the next line runs
    Given an at_activate interactive session at a terminal
    When a line arrives that cannot be decoded as UTF-8
    Then it is said not to be UTF-8 text, the next line runs, and the session exits 1 when it ends

  Scenario Outline: an input mistake is a usage error, in a session and as a one-shot command
    Given at_activate <line> is run as a one-shot command, or typed in an interactive session at a terminal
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
    Given an at_activate interactive session at a terminal, which reads its commands from standard input
    When the user types spp --spp-file -
    Then it is reported as an argument error and the next line runs

  Scenario Outline: any other failure of a line is reported the same way and the session carries on
    Given an at_activate interactive session at a terminal
    When a line fails with <failure>
    Then ERROR: <command> : <cause> is printed and the next line runs

    Examples:
      | failure                                                               |
      | an Error thrown while the line's request is made                      |
      | an ArgumentError thrown while the line's request is made              |
      | a RangeError thrown while the line's request is made                  |
      | a FormatException thrown by the command, not by the parse of the line |

  Scenario Outline: a session that ends normally exits 1 if any request failed, and 0 otherwise
    Given an at_activate interactive session at a terminal
    When <lines> are typed and the session ends with exit
    Then it exits <code>

    Examples:
      | lines                                    | code |
      | a refused request, then a line that runs | 1    |
      | only usage mistakes and unknown commands | 0    |
      | only lines that run                      | 0    |

  Scenario: a piped session ends at its first failed command
    Given an at_activate interactive session whose standard input is not a terminal and holds approve -i <id>, list and exit
    And the atServer refuses the approve
    When the session runs
    Then ERROR: approve : <cause> is printed and so is Stopped at line 1; the lines after it were not run.
    And no list request is sent
    And it exits 1

  Scenario Outline: a piped session ends at a line it could not run
    Given an at_activate interactive session whose standard input is not a terminal and holds <line>, list and exit
    When the session runs
    Then it prints what it prints for <line> at a terminal
    And it prints Stopped at line 1; the lines after it were not run.
    And no list request is sent
    And it exits 1

    Examples:
      | line                                            |
      | a command with an option it does not have       |
      | a command that does not exist                   |
      | enroll, which a session refuses                 |
      | a command missing a mandatory option            |
      | spp with a passcode file that cannot be read    |
      | spp with no passcode, which a terminal asks for |
      | a line that is not UTF-8 text                   |

  Scenario: the line number counts every line read
    Given an at_activate interactive session whose standard input is not a terminal and holds version, an empty line, a line that fails and list
    When the session runs
    Then it prints Stopped at line 3; the lines after it were not run.
    And no list request is sent

  Scenario: a piped session whose lines all work runs every one
    Given an at_activate interactive session whose standard input is not a terminal and holds list, an empty line, help, version, list --help and exit
    When the session runs
    Then every command runs, nothing says Stopped, and it exits 0

  Scenario Outline: a piped session that is asked to end, or runs out of lines, is not stopped
    Given an at_activate interactive session whose standard input is not a terminal and holds version and <end>
    When the session runs
    Then nothing says Stopped and it exits 0

    Examples:
      | end                   |
      | quit                  |
      | no more lines to read |
