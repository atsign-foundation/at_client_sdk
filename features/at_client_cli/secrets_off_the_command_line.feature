Feature: at_client_cli takes its secrets from a file, standard input or a hidden prompt

  The enrollment passcode, the semi-permanent passcode, the CRAM secret and an
  atKeys file's pass phrase can each come from a file or standard input, so
  they stay off the command line, where other users of the machine and the
  system journal can see them. A person at a terminal is asked for a secret,
  with the input hidden, when it is needed and was given no other way.
  -s, -c and -P keep working as before.

  Races: none; each secret is read once, when it is first needed. Whoever
  could change the file meanwhile already acts as the user running the
  command, who holds the atKeys file.
  Replay: no protocol change; the atServer accepts a passcode exactly as
  before. A secret left in a file can be read by whoever its permissions
  allow, so it is kept readable by its owner only; root already holds more.
  DoS: only the prompt waits, and only when standard input is a terminal; a
  run with no terminal never waits for input it was not told to read.
  Forgery and impersonation: every source is the user's own command line,
  file or standard input; a passcode still only files a request, which the
  approver decides.

  # Enrollment passcode

  Scenario: a passcode piped on standard input sends the request
    Given an atKeys file path where no keyfile exists yet
    When at_activate enroll runs with --passcode-file - and the passcode on standard input
    Then the enrollment request is sent with that passcode
    And the passcode is not among the command's arguments

  Scenario: a passcode in a file sends the request
    Given a file holding the passcode followed by one newline
    When at_activate enroll runs with --passcode-file naming that file
    Then the enrollment request is sent with the passcode, without the newline

  Scenario: a resumed request needs no passcode
    Given a keyfile holding a pending enrollment request
    When at_activate enroll runs with no passcode given any way
    Then it goes on waiting for that request without asking for a passcode

  Scenario: a new request with no passcode and no terminal is refused before anything is sent
    Given no keyfile exists yet and standard input is not a terminal
    When at_activate enroll runs with no passcode given any way
    Then it exits 1 naming -s and --passcode-file
    And no enrollment request is sent

  Scenario: a new request at a terminal asks for the passcode with the input hidden
    Given no keyfile exists yet and standard input is a terminal
    When at_activate enroll runs with no passcode given any way
    Then it asks for the passcode without echoing what is typed
    And sends the enrollment request with what was typed

  Scenario: a passcode given two ways is refused
    When at_activate enroll runs with both -s and --passcode-file
    Then it exits 1 saying the passcode was given twice
    And no enrollment request is sent

  Scenario: an empty passcode file is refused
    Given a file that is empty, or holds only a newline
    When at_activate enroll runs with --passcode-file naming it
    Then it exits 1 saying the file holds no passcode
    And no enrollment request is sent

  # Pass phrase of an atKeys file

  Scenario: a pass phrase piped on standard input opens an encrypted keyfile
    Given an atKeys file encrypted with a pass phrase
    When an at_activate command that reads the keyfile runs with --pass-phrase-file - and the pass phrase on standard input
    Then the keyfile opens

  Scenario: a CLIBase program takes its pass phrase from a file
    Given an atKeys file encrypted with a pass phrase, and a file holding that pass phrase
    When a program built on CLIBase runs with --pass-phrase-file naming that file
    Then the keyfile opens

  Scenario: an encrypted keyfile with no pass phrase and no terminal is refused
    Given an atKeys file encrypted with a pass phrase and standard input is not a terminal
    When an at_activate command that reads the keyfile runs with no pass phrase given any way
    Then it exits 1 naming -P and --pass-phrase-file

  Scenario: an encrypted keyfile at a terminal asks for the pass phrase with the input hidden
    Given an atKeys file encrypted with a pass phrase and standard input is a terminal
    When an at_activate command that reads the keyfile runs with no pass phrase given any way
    Then it asks for the pass phrase without echoing what is typed
    And the keyfile opens with what was typed

  Scenario: a keyfile that is not encrypted is opened without asking
    Given an atKeys file with no pass phrase and standard input is a terminal
    When an at_activate command that reads the keyfile runs with no pass phrase given any way
    Then the keyfile opens and nothing is asked

  Scenario: the cancel command named for a pass phrase from a file names the file option
    Given at_activate enroll waits on a request, its keyfile's pass phrase given with --pass-phrase-file
    When it names the at_activate cancel command
    Then that command carries --pass-phrase-file <file>, never the pass phrase or -P

  Scenario: the cancel command named for a pass phrase typed at the prompt names no pass phrase option
    Given at_activate enroll waits on a request, its keyfile's pass phrase typed at the hidden prompt
    When it names the at_activate cancel command
    Then that command carries neither -P nor --pass-phrase-file, since at_activate cancel asks for the pass phrase again

  Scenario: a pass phrase given two ways is refused
    When an at_activate command runs with both -P and --pass-phrase-file
    Then it exits 1 saying the pass phrase was given twice

  # Semi-permanent passcode and CRAM secret

  Scenario: a semi-permanent passcode from standard input is set
    When at_activate spp runs with --spp-file - and the passcode on standard input
    Then the atServer is asked to set that semi-permanent passcode

  Scenario: spp at a terminal with no passcode asks with the input hidden
    Given standard input is a terminal
    When at_activate spp runs with no semi-permanent passcode given any way
    Then it asks for it without echoing what is typed

  Scenario: spp with no passcode and no terminal is refused before anything is sent
    Given standard input is not a terminal
    When at_activate spp runs with no semi-permanent passcode given any way
    Then it exits 1 naming -s and --spp-file

  Scenario: a CRAM secret from a file onboards the atSign
    Given a file holding the CRAM secret
    When at_activate onboard runs with --cramkey-file naming that file
    Then onboarding authenticates with that CRAM secret

  Scenario: onboard with no CRAM secret still uses the emailed code
    When at_activate onboard runs with no CRAM secret given any way
    Then it asks the registrar to email a verification code, as today, and does not ask for a CRAM secret

  Scenario: a CRAM secret from a file skips the key-backup question, as -c does
    When at_activate onboard runs with --cramkey-file naming a file holding the CRAM secret
    Then it does not ask whether the keys will be backed up

  Scenario: the key-backup question ends the run when standard input ends
    Given standard input ends before Y or N is entered
    When at_activate onboard asks whether the keys will be backed up
    Then it exits 1 saying the input ended before Y or N was entered

  # Standard input used once

  Scenario: standard input named for two secrets is refused
    When an at_activate command runs with - for two of its secret options
    Then it exits 1 saying standard input can carry only one secret

  Scenario: - for a secret at a terminal is read as one hidden line
    Given standard input is a terminal
    When an at_activate command runs with - for one of its secret options
    Then it asks for that secret without echoing what is typed
    And uses the line that was typed

  Scenario: onboard with no CRAM secret refuses - for a secret
    When at_activate onboard runs with --pass-phrase-file - and no CRAM secret
    Then it exits 1 saying onboard reads the emailed verification code from standard input, before anything is sent

  Scenario: interactive refuses - for a secret
    When at_activate interactive runs with - for a secret option
    Then it exits 1 saying interactive reads its commands from standard input
