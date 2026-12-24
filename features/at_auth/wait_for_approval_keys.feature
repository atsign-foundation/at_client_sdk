Feature: at_auth's wait for an enrollment's approval completes and hands back the keys
  AtEnrollment.waitForApproval polls until the enrollment is approved, then
  fetches the Atsign's encryption private key and self encryption key, decrypts
  them under the enrollment's symmetric key and adds them to the response's
  keys. Where the response's session names a store that can be written, the
  completed keys are flushed to it and the response's session names the new
  enrollment. A response lacking its Atsign, root domain or keys is refused.

  Races: a cancel that completes during the approving poll ends the wait as a
  cancel (enrollment_handshake_test). The cancel is last checked straight after
  that poll, and the key fetches and the flush follow without another check;
  no unit test in at_auth covers a cancel arriving then. at_client's
  PendingEnrollment checks again inside its own keys.update before it files
  anything. Writing the same keyfile before the flush takes a process that
  already holds it; the file store validates under a lock, and its refusal
  reaches the caller as any store error does.
  Replay: none arises; the only party able to replay an approval or a key
  record is the atServer the Atsign relies on.
  Denial of service: none arises; these scenarios add no polls. A wait given
  no limit has no bound, as documented; the limit is covered in
  enrollment_handshake_test.
  Forgery: a forged approval or key record could only come from that
  atServer. A conveyed symmetric key is kept only when it decrypts both
  records; the AES used carries no authentication, so a wrong key fails that
  almost always, not always. Whether an approved enrollment of the Atsign
  conveyed a key is the resolver's check, not at_auth's: at_client's resolver
  verifies the envelope's signature before it offers a key.
  Impersonation: the session handed back names the asking Atsign and the
  enrollment id the atServer assigned; which id and client authentication
  signing key sign pkam: is covered in enrollment_handshake_test. The store is
  the app's own choice.

  Scenario: Given an enrollment submitted with AtEnrollment.submit whose session names a keyfile that does not exist yet, when it is approved and waitForApproval returns, then the keyfile, read back through a new FileAtKeysIo, holds the APKAM keypair, the enrollment id, the encryption keypair, the self encryption key and the symmetric key
    # packages/at_auth/test/wait_for_approval_keys_test.dart
    Given an enrollment submitted with AtEnrollment.submit whose session names a keyfile that does not exist yet
    When it is approved and waitForApproval returns
    Then the keyfile, read back through a new FileAtKeysIo, holds the APKAM keypair, the enrollment id, the encryption keypair, the self encryption key and the symmetric key

  Scenario: Given the same submitted enrollment, when waitForApproval returns, then response.session names that store, the Atsign, the request's rootDomain and the enrollment id the atServer assigned
    # packages/at_auth/test/wait_for_approval_keys_test.dart
    Given an enrollment submitted with AtEnrollment.submit whose session names a keyfile that does not exist yet
    When waitForApproval returns
    Then response.session names that store, the Atsign, the request's rootDomain and the enrollment id the atServer assigned

  Scenario: Given an AtEnrollmentRequest.pq whose metadataBuilder files a key package private half and whose resolver offers the conveyed key, when it is approved and waitForApproval returns, then the resolver was handed keys holding that private half under the assigned enrollment id, and the keyfile holds that private half, the conveyed symmetric key and the two keys decrypted under it
    # packages/at_auth/test/wait_for_approval_keys_test.dart
    Given an AtEnrollmentRequest.pq whose metadataBuilder files a key package private half and whose resolver offers the conveyed key
    When it is approved and waitForApproval returns
    Then the resolver was handed keys holding that private half under the assigned enrollment id
    And the keyfile holds that private half, the conveyed symmetric key and the two keys decrypted under it

  Scenario: Given an enrollment whose session's store takes no write by the time the approval arrives, when waitForApproval runs, then it throws the store's own error
    # packages/at_auth/test/wait_for_approval_keys_test.dart
    Given an enrollment whose session's store takes no write by the time the approval arrives
    When waitForApproval runs
    Then it throws the store's own error

  Scenario: Given a response lacking its Atsign, root domain or keys, when waitForApproval runs, then it refuses it with InvalidResponseException before anything is sent
    # packages/at_auth/test/wait_for_approval_keys_test.dart
    Given a response lacking its Atsign, root domain or keys, as AtEnrollmentResponse.fromJson can produce
    When waitForApproval runs
    Then it refuses it with InvalidResponseException before anything is sent
