Feature: A client's start-up adds KEM keys to its enrollment and never retires one
  A client's KEM list is AtClientPreference.keyEstablishmentAlgorithms. At
  start-up the client files and advertises an encapsulation key for each
  algorithm its list names and the enrollment has no active key for. It retires
  nothing: a key whose algorithm the list omits stays active and stays in the
  published key package. A program retires a key by asking for it, with
  AtClientSecretSharing.retireKeyEstablishmentAlgorithm. A running client
  holds, within a minute, at its periodic sweep, whatever another process filed in a
  file or keychain keyfile; a client on AtServerAtKeysIo, which serves reads
  from memory, holds it once it next updates its own keys, or at its next
  start. Until it holds the change, when the change moves the key the
  published key package is addressed at, its kpid, which is the first active
  key in algorithm order (X-Wing, then ML-KEM-1024), the client's secret
  requests name its old key, and responders ignore them.

  Races: two programs with different lists settle on one active key per
  algorithm; the retire call waits for the client's own start-up and refuses
  once the client has stopped; a periodic reload that read the keyfile before
  a retire never puts the retired key back; a retire whose publish failed is
  finished by calling it again. A second program
  starting at the moment of a retire can advertise the retired key as active
  until its next start, and nothing sealed is lost; the start reads the
  keyfile again just before it publishes, so the window is that publish.
  Replay, forgery and impersonation each need the enrollment's credential or
  keyfile, whose holder already holds more than a defence would deny it.
  An envelope sealed to a key the client does not hold comes only from a
  hand-built envelope signed by another enrollment of the same Atsign, which
  already holds more; the client warns and leaves it.
  DoS: only the keyfile's holder can file or retire a key, and an unchanged
  keyfile costs a running client one keyfile read per sweep.

  Rule: Start-up only adds

    Scenario: A client whose KEM list omits an algorithm the enrollment holds leaves both keys active
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'A client whose KEM list omits an algorithm the enrollment holds leaves both keys active'
      Given an enrollment with active X-Wing and ML-KEM-1024 keys
      When a client whose KEM list is [ml-kem-1024] starts on it
      Then both keys are still active in the keyfile and in the published key package
      And the keyfile is not written

    Scenario: A start says that an active key its KEM list omits stays advertised
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'A start says that an active key its KEM list omits stays advertised'
      Given an enrollment holding active X-Wing and ML-KEM-1024 keys
      And a client whose KEM list names ML-KEM-1024 alone
      When the client starts
      Then it logs once that the X-Wing key stays advertised and that the retire call retires it

    Scenario: A client whose KEM list names an algorithm the enrollment lacks adds a key for it
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'A client whose KEM list names an algorithm the enrollment lacks adds a key for it'
      Given an enrollment with an active ML-KEM-1024 key only
      When a client whose KEM list is [ml-kem-1024, x-wing] starts on it
      Then the keyfile and the published key package gain an active X-Wing key
      And the ML-KEM-1024 key is unchanged

    @race
    Scenario: Two clients with different KEM lists on one keyfile settle on one active key per algorithm
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'Two clients with different KEM lists on one keyfile settle on one active key per algorithm'
      Given two clients on one keyfile, one with KEM list [ml-kem-1024] and one with [x-wing]
      When each starts in turn, three times over
      Then the enrollment holds exactly one active key of each algorithm
      And it holds no retired key

    Scenario: A client whose KEM list names an algorithm that was retired adds a new key for it
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'A client whose KEM list names an algorithm that was retired adds a new key for it'
      Given an enrollment whose X-Wing key was retired by the retire call
      When a client whose KEM list names x-wing starts on it
      Then a new active X-Wing key is filed and advertised
      And the retired key stays retired

    Scenario: A client with nothing to add publishes a key package that differs from the keyfile again
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'A client with nothing to add publishes a key package that differs from the keyfile again'
      Given an enrollment whose published key package differs from the keyfile
      When a client starts on it with nothing to add
      Then the key package is published again from the keyfile

  Rule: A program retires a KEM key by asking

    Scenario: The retire call retires the named algorithm's key in the keyfile and the published key package
      # packages/at_client/test/pairwise_secret_sharing_test.dart
      #   test 'The retire call retires the named algorithm's key in the keyfile and the published key package'
      Given a started client whose KEM list is [ml-kem-1024] on an enrollment with active ML-KEM-1024 and X-Wing keys
      When it asks to retire x-wing
      Then the X-Wing key is retired in the keyfile and in the published key package
      And an envelope already sealed to the X-Wing key still opens
      And a sender reading the key package afterwards seals to ML-KEM-1024

    Scenario: The retire call refuses an algorithm the client's own KEM list names
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'The retire call refuses an algorithm the client's own KEM list names'
      Given a client whose KEM list names x-wing
      When it asks to retire x-wing
      Then the call refuses, saying its own list names x-wing
      And nothing is written or published

    @race
    Scenario: The retire call acts only after the client's start-up has finished
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'The retire call acts only after the client's start-up has finished'
      Given a client whose start-up has not finished
      When it asks to retire an algorithm
      Then the call acts only after start-up has finished

    @race
    Scenario: The retire call refuses once its client has stopped
      # packages/at_client/test/pq_client_bootstrap_test.dart
      #   test 'The retire call refuses once its client has stopped'
      Given a retire call waiting for the client's start-up
      When the client stops before start-up completes
      Then the call throws StoppedException
      And the keyfile and the published key package are as they were

    Scenario: The retire call refuses the enrollment's last active key
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'The retire call refuses the enrollment's last active key'
      Given an enrollment whose only active key is X-Wing
      When a client asks to retire x-wing
      Then the call refuses
      And nothing is written or published

    @race
    Scenario: Asking again finishes a retire whose publish failed
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'Asking again finishes a retire whose publish failed'
      Given a retire that wrote the keyfile and then failed to publish
      When the client asks to retire the same algorithm again
      Then the key package is published with the key retired

    Scenario: The retire call changes nothing when no key of the algorithm is active
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'The retire call changes nothing when no key of the algorithm is active'
      Given an enrollment with no active key of the named algorithm and an up-to-date key package
      When a client asks to retire that algorithm
      Then the call returns
      And nothing is written or published

    Scenario: The retire call refuses a client that runs as the primary enrollment or cannot write its keys
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'The retire call refuses a client that runs as the primary enrollment or cannot write its keys'
      Given a client running as the primary enrollment, or one whose keys cannot be written
      When it asks to retire an algorithm
      Then the call refuses and says why

  Rule: A running client holds what another process filed

    Scenario: A running client holds a key another process added, at its next periodic sweep
      # packages/at_client/test/pairwise_secret_sharing_test.dart
      #   test 'A running client holds a key another process added, at its next periodic sweep'
      Given a running client holding an ML-KEM-1024 key
      And another process that files and advertises an X-Wing key for the same enrollment
      When the running client's next periodic sweep runs
      Then it holds the X-Wing key
      And it opens an envelope sealed to that key, without a restart

    Scenario: A running client holds as retired a key another process retired, at its next periodic sweep
      # packages/at_client/test/pairwise_secret_sharing_test.dart
      #   test 'A running client holds as retired a key another process retired, at its next periodic sweep'
      Given a running client, and another process that retires one of its keys with the retire call
      When the running client's next periodic sweep runs
      Then it holds that key as retired
      And it still opens what was sealed to it

    @race
    Scenario: A reload that read the keyfile before a retire does not put the retired key back
      # packages/at_client/test/key_package_minting_test.dart
      #   test 'A reload that read the keyfile before a retire does not put the retired key back'
      Given a running client whose periodic reload has read its keyfile and not yet finished
      And the retire call files and publishes a retirement meanwhile
      When the periodic reload finishes
      Then the client holds the key as retired, as the keyfile and the published key package list it

    @dos
    Scenario: A running client whose keyfile has not changed reloads nothing
      # packages/at_client/test/pairwise_secret_sharing_test.dart
      #   test 'A running client whose keyfile has not changed reloads nothing'
      Given a running client whose keyfile has not changed
      When a background sweep runs
      Then nothing is reloaded

    @dos
    Scenario: A running client does not read its keyfile on a wake-up or sync sweep
      # packages/at_client/test/pairwise_secret_sharing_test.dart
      #   test 'A running client does not read its keyfile on a wake-up or sync sweep'
      Given a running client, and a key another process added to its keyfile
      When wake-up and sync sweeps run before the next periodic sweep
      Then the keyfile is not read
      And the key is held from the next periodic sweep
