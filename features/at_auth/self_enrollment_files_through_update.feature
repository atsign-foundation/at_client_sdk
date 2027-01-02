Feature: A self-enrollment files its keys through update
  A self-enrollment reads the keyfile, asks the atServer for a new
  enrollment and then files that enrollment's keys. It files them through
  the store's update, on a fresh read of the keyfile, so whatever another
  writer added meanwhile is kept, and a keyfile removed meanwhile is not
  written again. The request to the atServer stays outside the update, since
  update may run its change more than once.

  Races: another writer's update can land between the self-enrollment's read
  and its filing; the filing runs on what the store holds then, so both
  writes are kept. A live enrollment filed meanwhile refuses this filing,
  and the enrollment the self-enrollment created stays approved and is named
  in the error. Two self-enrollments of one keyfile are serialised only where
  the process sets a retrofit serializer, as at_client_cli does in its auth
  command and in CliKeys.fileFor, and the keys are a keyfile. Elsewhere both
  may send a request, and the second to file is refused and its enrollment
  stays approved.
  Replay: nothing the atServer sent is stored for reuse; the enrollment id
  comes from its answer to this request, and a re-run of the change files
  the same keys, minted once, or finds them there and files nothing.
  Denial of service: a writer that removes the keyfile meanwhile makes the
  self-enrollment fail; such a writer could remove the keyfile at any other
  time too. A failed filing changes nothing on the atServer: the enrollment
  stays approved, nobody can use it without its private key, and the error
  names it. Start the client again first: if it then runs as that
  enrollment, the keys were stored and nothing more is needed; only if it
  runs as a different enrollment is the named one unused, and safe to revoke
  from an enrollment holding __manage.
  Forgery and impersonation: the connection authenticates as the keyfile's
  enrollment, and the filing checks that the keys still hold the
  authentication keypair read before the request: a keyfile replaced
  meanwhile by one holding another credential is refused, and the enrollment
  the self-enrollment created stays approved and is named in the error.
  Nobody can use it without its private key, which the replacement does not
  hold. A keyfile that already holds another live typed enrollment refuses
  the filing too.

  Scenario: A key another writer adds while a self-enrollment waits on the atServer is kept
    # packages/at_auth/test/at_self_enrollment_test.dart
    Given @alice's keyfile on disk, which a self-enrollment has read
    When another writer adds an active namespace key to the keyfile before the atServer answers the self-enrollment's request
    Then the self-enrollment succeeds
    And the keyfile holds the added key and the new enrollment's keys

  Scenario: A keyfile removed while a self-enrollment waits on the atServer is not written again
    # packages/at_auth/test/at_self_enrollment_test.dart
    Given @alice's keyfile on disk, which a self-enrollment has read
    When the keyfile is removed before the atServer answers the self-enrollment's request
    Then no keyfile exists afterwards
    And no revoke is sent
    And it throws AtEnrollmentException saying the keys could not be written and naming the enrollment, which stays approved

  Scenario: A second live enrollment filed while a self-enrollment waits is refused
    # packages/at_auth/test/at_self_enrollment_test.dart
    Given @alice's keyfile on disk, holding no live typed enrollment, which a self-enrollment has read
    When another writer files a live enrollment into the keyfile before the atServer answers the self-enrollment's request
    Then the keyfile holds the other writer's enrollment and not the new enrollment's keys
    And no revoke is sent
    And it throws AtEnrollmentException saying the keys could not be written and naming the enrollment, which stays approved

  Scenario: A keyfile replaced by one holding a different credential while a self-enrollment waits on the atServer is not filed into
    # packages/at_auth/test/at_self_enrollment_test.dart
    Given @alice's keyfile on disk, which a self-enrollment has read
    When the keyfile is replaced by one holding a different credential before the atServer answers the self-enrollment's request
    Then the keyfile holds the replacement's credential and not the new enrollment's keys
    And no revoke is sent
    And it throws AtEnrollmentException saying the keys could not be written and naming the enrollment, which stays approved

  Scenario: A self-enrollment whose keys cannot be written leaves the new enrollment approved
    # packages/at_auth/test/at_self_enrollment_test.dart
    Given a keys store whose update throws
    When a self-enrollment is approved by the atServer
    Then no revoke is sent
    And it throws AtEnrollmentException naming the enrollment and saying it stays approved

  Scenario: A store that runs the change again after its first write was kept is not refused
    # packages/at_auth/test/at_self_enrollment_test.dart
    Given a keys store whose update stores the change's result, then runs the change again on a fresh read
    When a self-enrollment is approved by the atServer
    Then the second run returns false
    And the self-enrollment succeeds with the new enrollment's keys and no revoke is sent

  Scenario: A self-enrollment run again after its keys were stored returns that enrollment
    # packages/at_auth/test/at_self_enrollment_test.dart
    Given a keys store whose update stores the change's result and then throws
    When the self-enrollment is approved by the atServer, fails, and is run again
    Then the second run returns the first run's enrollment with its keys
    And one enrollment request was sent in all, and no revoke

  Scenario: A key another writer adds to the keychain while a self-enrollment waits on the atServer is kept
    # packages/at_client_flutter/test/self_enrollment_files_through_update_test.dart
    Given @alice's keys in the keychain, which a self-enrollment has read
    When another writer adds an active namespace key to the keychain before the atServer answers the self-enrollment's request
    Then the self-enrollment succeeds
    And the keychain holds the added key and the new enrollment's keys
