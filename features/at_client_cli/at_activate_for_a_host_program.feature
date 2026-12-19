Feature: a program runs at_activate as its own, with its own defaults and commands

  A program that ships at_activate under its own name, as NoPorts does, runs
  it through AtActivate.main and gives it the posture and KEMs its commands
  default to, the KEM every list must hold, commands of its own, and the
  version its Version: line names, so it no longer copies at_activate's
  commands to change them. at_activate itself, given none of these, behaves
  as it does today.

  Races: each run builds its own parser, and every command but onboard and
  enroll its own in-memory store; the log level a run sets holds for the
  whole process. A client a host's command is still opening when the command
  ends is stopped once it opens, so none outlives the run.
  Replay: no protocol change.
  DoS: none new; a host's command is the host's own code in its own process.
  Forgery: a refused --kems or --namespaces item is quoted clipped, as other
  messages quote what the user typed, and only the user at their own
  command line can supply it. --kems chooses only among KEMs at_client
  mints, and narrowing it refuses a peer rather than falling back to legacy
  encryption.
  Impersonation: none new; the program names itself on every from: as
  today, and a host's command opens a client only on the keyfile the user
  names.

  # Default posture

  Scenario Outline: a host's default posture applies when --posture is unset
    Given a program runs AtActivate.main with default posture pqActive
    When it runs <command> with no --posture
    Then <command>'s client is opened with posture pqActive

    Examples:
      | command |
      | onboard |
      | enroll  |
      | approve |

  Scenario: a host's default posture applies to the onboard a command line implies
    Given a program runs AtActivate.main with default posture pqActive
    When it runs with -a and -c and no command word
    Then the onboard it runs opens its client with posture pqActive

  Scenario: --posture overrides a host's default posture
    Given a program runs AtActivate.main with default posture pqActive
    When it runs enroll with --posture legacy
    Then enroll's client is opened with posture legacy

  Scenario: a command that takes a host's default posture says nothing about it
    Given a program runs AtActivate.main with default posture pqActive
    When it runs enroll with no --posture
    Then it prints no notice about the posture

  Scenario: the --posture help states the default in force
    Given a program runs AtActivate.main with default posture pqActive
    When its usage is printed
    Then the --posture help says that, unset, every command runs at pqActive

  Scenario: at_activate with no host default keeps at_client's default
    When at_activate runs enroll with no --posture
    Then it runs at at_client's default posture and says so, as today

  # KEMs

  Scenario: --kems sets the KEMs an enrollment mints
    When at_activate enroll runs with --posture pqActive --kems ml-kem-1024
    Then the enrollment it requests advertises an ML-KEM-1024 key and no X-Wing key

  Scenario: --kems sets the KEMs an approving command seals to
    When at_activate approve runs with --posture pqActive --kems ml-kem-1024
    Then its client seals to ML-KEM-1024 only

  Scenario: a host's default KEMs apply when --kems is unset
    Given a program runs AtActivate.main with default posture pqActive and default KEMs ml-kem-1024,x-wing
    When it runs enroll with no --kems
    Then the enrollment it requests advertises an ML-KEM-1024 key, and its client mints for and seals to ML-KEM-1024 and X-Wing, preferred in that order

  Scenario: --kems overrides a host's default KEMs
    Given a program runs AtActivate.main with default posture pqActive and default KEMs ml-kem-1024,x-wing
    When it runs enroll with --kems ml-kem-1024
    Then the enrollment it requests advertises an ML-KEM-1024 key and no X-Wing key

  Scenario: with no --kems and no host default, the posture's own KEMs apply
    When at_activate enroll runs with --posture pqActive and no --kems
    Then the enrollment it requests advertises the KEMs pqActive mints, as today

  Scenario: --kems reads xwing as x-wing
    When at_activate enroll runs with --posture pqActive --kems ml-kem-1024,xwing
    Then its client mints for and seals to ML-KEM-1024 and X-Wing, preferred in that order

  Scenario: --kems changes nothing in a legacy enrollment
    When at_activate enroll runs with --posture legacy --kems ml-kem-1024
    Then the enrollment it requests is the one --posture legacy requests without --kems, advertising no KEM key

  Scenario: --kems naming a KEM at_client does not mint is refused
    When at_activate enroll runs with --kems ml-kem-768
    Then it exits 1 naming ml-kem-768 and the KEMs --kems accepts, before anything is sent

  Scenario: --kems naming no KEM is refused
    When at_activate enroll runs with --kems ","
    Then it exits 1 saying --kems names no KEM, before anything is sent

  Scenario: a host's required KEM is enforced
    Given a program runs AtActivate.main requiring ml-kem-1024 in every KEM list
    When it runs enroll with --kems x-wing
    Then it exits 1 saying a list must hold ml-kem-1024, before anything is sent

  # A host's own commands

  Scenario: a host's command is run with the arguments it was given
    Given a program runs AtActivate.main with a command of its own named conveyor
    When it runs conveyor with -a, -k, --kems ml-kem-1024 and the arguments every command shares
    Then conveyor's handler runs once with those arguments, and the number it returns is the run's exit code

  Scenario: a host's command opens a client at the posture and KEMs in force
    Given a program runs AtActivate.main with a command of its own named conveyor
    When conveyor's handler opens a client naming no posture
    Then the client is opened on the keyfile -k named, at the posture and KEMs in force, naming the program on its from:

  Scenario: a host's command can open a client at a posture it names
    Given a program runs AtActivate.main with a command of its own named conveyor
    When conveyor's handler opens a client naming posture legacy
    Then the client is opened on the keyfile -k named, at posture legacy with the KEMs in force

  Scenario: a host's command's client opens in no namespace unless it names one
    Given a program runs AtActivate.main with a command of its own named conveyor
    When conveyor's handler opens a client naming no namespace, stops it, and opens another naming namespace sshnp
    Then the first client has no namespace and the second has sshnp, while at_activate's own commands open theirs in at_activate

  Scenario: at_activate stops the clients a host's command leaves open
    Given a program runs AtActivate.main with a command of its own named conveyor
    When conveyor's handler opens a client, stops it, opens another and returns without stopping it
    Then both clients are stopped when the run ends

  Scenario: a client a host's command is still opening when it returns is stopped once it opens
    Given a program runs AtActivate.main with a command of its own named conveyor
    When conveyor's handler starts opening a client and returns before it has opened
    Then the client is stopped once it opens

  Scenario: a host's command that throws an ArgumentError ends as a built-in command does
    Given a program runs AtActivate.main with a command of its own named conveyor whose handler throws an ArgumentError
    When it runs conveyor
    Then the run prints "Argument error for command conveyor: " and the error, then conveyor's usage, and exits 1

  Scenario: a host's command that finds its keyfile unusable is reported as a built-in command's is
    Given a program runs AtActivate.main with a command of its own named conveyor
    When conveyor's handler opens a client on a passphrase-protected keyfile with no pass phrase
    Then the run prints the keys report a built-in command prints for that keyfile, and exits 1

  Scenario: a host's command is listed in the usage
    Given a program runs AtActivate.main with a command of its own named conveyor
    When its usage is printed
    Then conveyor is listed by name
    And conveyor --help prints the usage the program gave it

  Scenario: a host's command cannot take a built-in command's name
    When a program runs AtActivate.main with a command of its own named enroll
    Then AtActivate.main throws an ArgumentError naming enroll, and nothing runs

  # Usage and version name the host

  Scenario: the version line names the program's version and at_client_cli's
    Given a program runs AtActivate.main at version 6.1.0
    When it prints a Version: line
    Then every Version: line reads Version: 6.1.0 (at_client_cli <its version>)

  Scenario: at_activate's own version line is unchanged
    When at_activate prints a Version: line
    Then it reads Version: <at_client_cli's version>, as today

  # Fixes the host's copy carried

  Scenario: a --namespaces item with no access is refused by name
    When at_activate enroll runs with --namespaces "sshnp:rw,sshrvd"
    Then it exits 1 saying sshrvd names no access, such as sshrvd:rw, before anything is sent

  # Testing a host program

  Scenario: a host's test runs at_activate's own commands on the connections it gives
    Given a host's test passes AtActivate.main an AtActivateConnections from package:at_client_cli/testing.dart
    When it runs enroll, a command of the host's that opens a client, and status
    Then each connects through the test's lookUps, status asks the test's atDirectory, and nothing reaches the atDirectory -r names

  # Storage

  Scenario: a client createAtClient opens leaves nothing on disk
    Given a program opens a client with createAtClient
    When the client stops
    Then no storage directory was made for it, on any operating system
