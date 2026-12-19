Feature: A host program's at_activate command asks for the grants its keys hold
  A program that runs at_activate under its own name adds a command with
  `AtActivateCommand.inRun`. The command is handed one `AtActivateRun`: its
  arguments, the opener, and `grantsHeld()`, which answers the grants of the
  credential in the keyfile the command line names, as `Atsign.grantsHeldBy`
  does, through the run's connections. A command added the 1.3.0 way runs as
  it did.

  # Races: a command may abandon its grants ask; the ask finishes or fails on its own and nothing waits for it.
  # Replay: the ask's one connection authenticates with a fresh challenge.
  # DoS: each ask is at most one connection, made only when the command asks.
  # Forgery, impersonation: the program already holds the keyfile and its pass phrase; the answer gives it nothing more.

  Scenario: A command added with inRun is run with its arguments, the opener and the grants ask
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'A command added with inRun is run with its arguments, the opener and the grants ask'
    Given a program that adds a command with `AtActivateCommand.inRun`
    When the user runs that command
    Then the command is handed the arguments every command shares, and an opener that opens clients as a 1.3.0 command's does
    And the run exits with the code the command answers

  Scenario: A command added the 1.3.0 way is unchanged
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'A command added the 1.3.0 way is unchanged'
    Given a program that adds a command with `AtActivateCommand(name, usage:, run:)`
    When the user runs that command
    Then it is run with its arguments and an opener, as in 1.3.0
    And no pass phrase is read before it runs

  Scenario: The grants ask answers as grantsHeldBy does, on the run's connections
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'The grants ask answers as grantsHeldBy does, on the run's connections'
    Given an inRun command, and a keyfile for an approved enrollment that records no grants
    And a program that gave `AtActivate.main` its own connections
    When the command asks for its grants
    Then one authenticated connection is made through the program's connections, to the atDirectory the command line names
    And the command is told the grants the atServer holds for that enrollment
    And the keyfile is unchanged

  Scenario: Primary keys and recorded grants are answered without a connection
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'Primary keys and recorded grants are answered without a connection'
    Given an inRun command, and a keyfile that is primary or records its grants
    When the command asks for its grants
    Then it is told them, and no connection was made

  Scenario: Each ask reads afresh
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'Each ask reads afresh'
    Given an inRun command
    When it asks for its grants twice
    Then each ask is answered as a first ask would be

  Scenario: The keyfile's pass phrase is read before the command runs
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'The keyfile's pass phrase is read before the command runs'
    Given an inRun command, and a keyfile that needs a pass phrase
    When the user runs the command
    Then at_activate reads the pass phrase, by the route the command line names, before the command is called
    And the grants ask and the opener use it without reading it again

  Scenario: A keyfile that needs no pass phrase
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'A keyfile that needs no pass phrase'
    Given an inRun command, and a keyfile that needs no pass phrase, or no keyfile at all
    When the user runs the command
    Then nothing is read before the command is called

  Scenario: The pass phrase cannot be read
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'The pass phrase cannot be read'
    Given an inRun command, a keyfile that needs a pass phrase, and none to be had by the route the command line names
    When the user runs the command
    Then the command is not called
    And the failure is reported as at_activate's own commands report it, and the run exits 1

  Scenario: An interrupt while the pass phrase is read
    # packages/at_client_cli/test/at_activate_run_interrupt_test.dart
    #   test 'An interrupt while the pass phrase is read'
    Given an inRun command, a keyfile that needs a pass phrase, and a standard input that is open and silent
    When the user runs the command with `--pass-phrase-file -` and then interrupts it
    Then the process ends at once, as an interrupted program does
    And the command was never called

  Scenario: Keys the grants ask cannot use
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'Keys the grants ask cannot use'
    Given an inRun command, and a keyfile that is absent, holds no credential for the Atsign, or holds only a pending enrollment
    When the command asks for its grants and lets the refusal escape
    Then the run reports it as it reports the opener's refusal of those keys, and exits 1

  Scenario: The atServer refuses the credential
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'The atServer refuses the credential'
    Given an inRun command, and a keyfile recording no grants for an enrollment the atServer refuses
    When the command asks for its grants and lets the failure escape
    Then the run prints the failure as it prints any other exception a command throws, and exits 1

  Scenario: A command abandons its grants ask
    # packages/at_client_cli/test/at_activate_run_test.dart
    #   test 'A command abandons its grants ask'
    Given an inRun command that asks for its grants and returns without waiting for the answer
    When the ask later fails, or later answers
    Then the run exits with the code the command answered
    And nothing more is printed, and the ask's connection is closed
