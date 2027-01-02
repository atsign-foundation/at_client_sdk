## 4.2.2

- fix: a self-enrollment whose keys could not be written after the atServer
  approved it leaves that enrollment approved and names it in the error. Start
  again, and revoke it only if the client then runs as a different enrollment.

## 4.2.1

- fix: requires `at_chops` 3.10.0 or later.

## 4.2.0

- feat: the one-off copy of a flat keyfile is now written as
  `<keyfile>.pre-pq`; a `.pre-v1` copy written by an earlier version keeps its
  name, and a keyfile that already has one gets no second copy. Both copies
  hold key material, so anything that ignores or cleans up `.pre-v1` by name
  needs `.pre-pq` too.
- chore: no longer depends on `crypton`. Needs `at_chops` 3.9.0.
- feat: `AtEnrollment.waitForApproval` can be given a limit,
  `approvalTimeout`. When the first poll after it finds the request still
  undecided, or cannot reach the atServer, it throws
  `AtEnrollmentApprovalTimeoutException`, whose `lastPoll` says which.

## 4.1.0

What changes for an app upgrading from 4.0.0. The 4.1.0-rc.1 and 4.1.0-rc.2
sections below list every change before this release.

- feat: `package:at_auth/passkey.dart` is a new library for passkey-held
  keys. Its HKDF labels and sealed record layout change after this release
  only with a compatibility path.
- feat: `package:at_auth/at_registrar.dart` exports `RegistrarAdminService`,
  which gains `registerAtsign`, a request timeout and a 64 KiB response cap,
  and `RegistrarException`, whose `reason` says what failed.
- fix: the `RegistrarAdminService` constructor refuses a `registrarUrl`
  carrying user info and a `superApiKey` holding a byte outside
  `0x20`-`0x7E`. 4.0.0 sent a request for a URL with user info, and for a
  key holding a tab or DEL. `RegistrarAdminService.superApiKey` is
  deprecated, for removal in 5.0.0.
- feat: `AtKeysUnusableException` says why an Atsign's keys cannot be used
  and where they were looked for. `AtAuth.onboard`, and so `activateAtSign`,
  throws it for keys it cannot read, and a `FileSystemException` for a
  keyfile it cannot write, before sending anything.
- feat: a class that implements `WrittenAtKeysIo` rather than extending it
  must add `describeSource` and `checkWritable`.
- feat: an atServer's `error:` reply to a `from:`, `pkam:` or `cram:` throws
  `AtAuthErrorReplyException`, whose `errorCode` is the reply's code.
- feat: a wait for enrollment approval ends with
  `AtEnrollmentDeniedException` when the atServer denies it, and
  `AtEnrollmentExpiredException` when it has expired.
- feat: `AtEnrollmentRequest`, `AtOnboardingRequest` and `activateAtSign`
  take an optional `apkamKeyPair` to enroll in place of a freshly minted one.
- feat: every `from:` names the app and the SDK in its clientConfig;
  `activateAtSign` and `AtEnrollment.create` take a `clientConfig`, and
  `clientConfigFor` builds one.
- feat: `completeActivationOf` finishes an activation started with
  `completeActivation: false`, and `AtAuth.completeActivation()` no longer
  throws when the atServer reports the CRAM secret as not found.
- feat: a passphrase envelope refused for its passphrase throws
  `AtKeysPassphraseException`, and `AtKeysFormatException` gains `badField`
  and `parsed`.
- fix: an activation whose connection is stopped while it authenticates
  throws `StoppedException`.
- fix: a self-enrollment keeps a key another writer adds to the AtKeys store
  while it waits on the atServer.
- build: requires at_lookup 4.1.0, at_chops 3.8.0, at_commons 5.26.0 and
  `http` ^1.5.0.

Since 4.1.0-rc.2:

- breaking: `AtKeysFormatException.isJson`, new in 4.1.0-rc.1, is renamed
  `parsed`. 4.0.0 has neither.

## 4.1.0-rc.2

- fix: a self-enrollment files the new enrollment's keys on a fresh read of
  the AtKeys store, so a key another writer adds while it waits on the
  atServer is kept. A keyfile or keychain entry removed meanwhile is no
  longer written again: the self-enrollment fails and tries to revoke the
  enrollment it created. Keys that hold no authentication keypair are now
  refused before the request is sent.

## 4.1.0-rc.1

- fix: keys messages name where the keys are as "the AtKeys store
  (<path>)", "the AtKeys store (this device's keychain)" or "the AtKeys
  store"; `AtKeysIo.describeSource` is empty by default.
- feat: `theAtKeysStore(source)` names an AtKeys store as keys messages do:
  "the AtKeys store (<source>)", or "the AtKeys store" for no source.
- fix: activation refusing keys already in the store names the store in its
  `AtAuthenticationException`: the keyfile's path, or the store's name.
- chore: requires at_commons 5.26.0 and at_chops 3.8.0-rc.1.
- feat: `AtKeysFormatException.badField` reports a JSON object, or the
  `kind` of data it is given, whose field is missing or not what it must be.
- feat: a passphrase envelope refused for its passphrase, missing or one
  that does not open it, throws `AtKeysPassphraseException`, an
  `AtDecryptionException`; every other refusal of an envelope is still a
  plain `AtDecryptionException` saying what is wrong.
- fix: where there is no home directory, `FileAtKeysIo`'s default keyfile
  path throws an `AtException` saying so, which activation and open report
  as unreadable keys (`AtKeysUnusableException`); give it a `filePath`.
- feat: an enrollment's wait for approval that the atServer denies (AT0025) throws `AtEnrollmentDeniedException`, an `AtEnrollmentException`, so a caller can tell a denial from a wait that ended for another reason without reading the message.
- docs: the passkey HKDF labels (`at_auth/custody/<name>/v1`) and the sealed passkey record layout (`v: 2`) are promised from the first stable release: after it they change only with a compatibility path, since a changed label or layout locks out every Atsign onboarded with a passkey.
- docs: `WrittenAtKeysIo.update` says an implementation may run its mutate more than once, each time on a fresh read, keeping only the last run's changes.
- feat: `completeActivationOf` finishes an activation started with `completeActivation: false`, on a connection the caller holds: it publishes the encryption public key it is given, when it is given one, and deletes the CRAM secret. It refuses a key holding a carriage return or a line feed before it sends anything, and counts a CRAM secret the atServer reports as not found as deleted. `AtAuth.completeActivation()` now behaves the same, so it no longer throws when the atServer reports the CRAM secret as not found, and it refuses a multi-line key before it sends anything.
- feat: passkey registration and unlock refuse a PRF output that is missing, the wrong length or all zeroes, with `PrfUnavailableException` and the one message "The authenticator did not return a usable PRF result". A passkey that registration created but could not use is reported to the platform as unknown where the port supports it, without delaying the error.
- feat: `PrfSecret(...)` throws `ArgumentError` for 32 zero bytes, and `PrfSecret.output` throws `StateError` once `wipe()` has run.
- feat: `prfUnsupportedMessage` reads "This platform or authenticator does not support passkey PRF. Use one that does."
- feat: `passkeyDisplayName` and `passkeyDisplayNameMaxBytes` in `package:at_auth/passkey.dart` are the display-name rule for a passkey, which the browser's passkey port uses and another platform's port can: the enrollment time in UTC to the minute, then the device name, within 64 UTF-8 bytes.
- feat: a sealed passkey record is bound to its atSign and record type, so it opens only for the atSign and type it was sealed for. `PasskeyVault` takes a required `atSign`, and its `seal` and `open` take the record type.
- feat: `PasskeyVault` holds its Atsign in canonical form, so a record sealed for `@Alice` opens for `@alice`.
- feat: `PasskeyVault.wipeAuthSeed()` zeroes the auth seed, immediately or when the last in-flight use ends. Afterwards `withAuthSeed` throws `StateError`, while `seal` and `open` keep working until `close()`.
- feat: passkey error messages show text read from the wire quoted, escaped and clipped, so each stays on one line: the text is in double quotes, each quote, backslash and control, format or line-separator character in it is escaped, and it is cut after 180 characters, escapes included. A sealed record's `iv` or `ct` that is not base64 is named, not shown. `clipForMessage` in `package:at_commons/at_commons.dart` does the escaping and clipping, and escapes the quote character it is given.
- feat: `UnknownCredentialSignal` is a capability interface in `package:at_auth/passkey.dart` for a `PasskeyPort` that can tell the platform a passkey no longer belongs to an account. `PasskeyPrf.signalUnknownCredential` calls it when the port implements it, does nothing otherwise, and ignores a failing signal.
- feat: `package:at_auth/passkey.dart` is a new library for passkey-held keys.
  It runs the passkey PRF ceremonies (register, then unlock) and keeps a
  PRF-unavailable flag, which is set only when the platform definitely reports
  no PRF, never on a cancelled or failed ceremony, and can be cleared to try
  again. Records are sealed and opened through a caller-supplied sealer in a
  versioned format that names its type. `PasskeyVault` is built from one
  derivation of a PRF output: it names the record and pointer namespace, seals
  and opens records, and lends the APKAM auth seed to callers until `close()`,
  which overwrites the seed with zeroes and closes the sealer; a derivation
  whose auth seed is not 32 bytes is refused with `ArgumentError`, and an
  atSign that is not one with `InvalidAtSignException`, either way with the
  seed zeroed and the sealer closed. The setup lock and `PasskeyHintStore`, which keeps a passkey's credential id and
  the enrollment id per atSign and writes the two in one `putHint` call, are
  ports the caller implements. `setupLockName(prefix, atSign)` takes its prefix from the
  caller, and `recordPrfSalt()` is synchronous. The four HKDF labels (record id,
  pointer namespace, seal key, auth seed) share the form
  `at_auth/custody/<name>/v1`.
- feat: an atServer's `error:` reply to a `from:`, `pkam:` or `cram:` throws
  `AtAuthErrorReplyException`, an `UnAuthenticatedException` whose
  `errorCode` is the reply's code. `AtAuth.onboard` still reports a failed
  PKAM as `AtAuthenticationException`. Requires at_lookup 4.1.0-rc.1.
- fix: an `error:` answer to the `from:` of a PKAM or a CRAM activation ends
  it with that exception, and nothing is signed or digested.
- fix: a failed PKAM during onboarding says what failed, with no stack
  trace in its message; the trace is logged at fine.
- feat: an enrollment's wait for approval ends at once with
  `AtEnrollmentExpiredException`, both an `AtEnrollmentException` and an
  `AtInvalidEnrollmentException`, when the atServer refuses its PKAM with
  AT0028 or AT0029, in any form.
- fix: an activation whose connection is stopped while it authenticates by
  PKAM, or while it waits for its atServer once the atDirectory has
  answered, throws `StoppedException`, not `AtTimeoutException` or
  `AtAuthenticationException`. Stopped after the PKAM has succeeded, it
  throws `StoppedException` with its keys already written and the
  activation incomplete; `completeActivationOf` finishes it.
- fix: a clientConfig given to an authenticator, `activateAtSign` or
  `AtEnrollment.create` whose top-level `version` is null, empty or only
  whitespace sends no `version`, as `clientConfigFor` already did.
- feat: every `from:` at_auth sends names the program and the SDK in its
  clientConfig: `appName`, `appVersion`, `sdkName` and `sdkVersion`. A
  caller's values win; absent or blank ones are the program file's name,
  `unknown`, `atsign.dart.at_auth` and at_auth's version. Every string value,
  nested ones included, is sent on one line and cut to 64 UTF-16 code units,
  and every key is sent on one line.
- feat: `clientConfigFor` builds that clientConfig, with `version` only when
  its caller gives one, and `activateAtSign` and `AtEnrollment.create` take a
  `clientConfig` for their `from:`.
- fix: an enrollment's wait for approval reads an atServer's refusal the
  same whether it arrives as plain text or as JSON, so it keeps waiting or
  ends as the refusal says.
- feat: `AtEnrollmentRequest` takes an optional `apkamKeyPair`, which the
  enrollment enrolls in place of a freshly minted APKAM keypair. A pair whose
  private half does not sign for its public half is refused with
  `AtSigningException` before `enroll:request` is sent.
- fix: `KeyEntryStatus.fromWire` takes a `String?`, and `apskSigningKeys`
  skips an entry whose `status` is present, not null and not a string, as it
  skips one whose other fields are of the wrong kind.
- fix: `AtKeys.discardEnrollment` refuses an enrollment holding any material
  that is not pending (retired, dead, or a status this build doesn't know),
  not only active material.
- fix: `AtKeys.activatePending` validates each activated key against the
  cumulative batch, preventing duplicate pending keys for the same role and
  algorithm from activating simultaneously.
- fix: `AtKeys.authenticationKeyPairFor` ensures both halves come from the same
  keyId and share the same algorithm, and that the public half is active.
- fix: an enrollment request advertising a signing key whose algorithm the keyfile
  cannot file is refused before `enroll:request` is sent.
- fix: `AtKeysAssurance.validateKeyMaterials` indexes active materials by
  typed `(role, algorithm)` record pair to avoid delimiter collisions.
- fix: rewriting a typed keyfile compares the stored `atsign` and the new one
  in canonical form.
- fix: `fileRetrofitSerializer` waits up to 3 minutes for the keyfile lock,
  up from 30 seconds, so the wait outlasts the 2-minute staleness threshold.
- feat: `AtKeysIo.describeSource` says where an Atsign's keys are kept (for
  `FileAtKeysIo`, the keyfile path), and `WrittenAtKeysIo.checkWritable`
  throws when the store could not take new keys now (`FileAtKeysIo` checks;
  by default it checks nothing). A class that implements `WrittenAtKeysIo`
  rather than extending it must add both.
- feat: `AtKeysUnusableException`, with an `AtKeysUnusableCause`, says why an
  Atsign's keys cannot be used (`cause`) and where they were looked for
  (`source`).
- feat: `AtKeysUnusableException` shows the Atsign a keyfile records, and why
  reading the keys or finding their keypair failed, with their control
  characters escaped, clipped at 180 characters.
- feat: `AtKeysFormatException.isJson` says whether the document parsed, as
  JSON that is not an object or not one of the shape it must have, or as the
  `kind` of data `badField` was given.
- fix: `AtAuth.onboard`, and so `activateAtSign`, throws before sending
  anything when its AtKeys store holds keys it cannot read
  (`AtKeysUnusableException`, naming the store and why) or when a
  `FileAtKeysIo` keyfile cannot be written there (`FileSystemException`
  naming its path). The check creates the keyfile's directory if it is
  missing.
- fix: `AtAuth.onboard` refuses a request with no `atKeysIo`, or a read-only
  one, before it sends anything to the atServer.
- fix: a message about an atKeys date that does not parse gives the
  parser's reason and holds none of the date's text.
- fix: a message about an atKeys file that cannot be read quotes none of
  its values. A passphrase-protected file whose hashing algorithm is
  unknown, or whose key derivation cannot run, says so rather than that
  the passphrase may be incorrect.
- fix: a passphrase envelope whose `kdfParams` `memory`, `iterations` or
  `parallelism` is not a positive integer, or whose `memory` is under 8 times
  its `parallelism`, is refused with an `AtDecryptionException` saying which.
- feat: `AtOnboardingRequest` takes an optional `apkamKeyPair`, which the first
  activation enrolls in place of a freshly minted APKAM keypair, as
  `AtEnrollmentRequest` does. A pair that does not sign for its public half, or
  is not of `signingAlgoType`, is refused with `AtSigningException` before the
  enrollment is sent. `activateAtSign` and `mintOnboardingKeys` take it too.
  A supplied pair is checked before the atServer is contacted. If activation
  fails after the enrollment is accepted (the PKAM login or the keyfile
  write), retrying with the same pair is refused by the atServer while that
  enrollment's record exists: retry with a different pair, or with none so one
  is minted. The CRAM secret stays valid until an activation completes.
- feat: `RegistrarAdminService.registerAtsign`, registering an Atsign under
  the super API key alongside the existing `/manage-atsigns/` delete flow.
  Returns a `RegisteredAtsign`, whose `registeredAtsign` is the Atsign the
  registrar actually registered (read from its cramkey; a super key may add
  a prefix or postfix to the `requestedAtsign`) and must be the one a caller
  activates. Not idempotent: a failure other than `authentication` or
  `registrarError` may mean the registrar already committed the registration,
  leaving the Atsign registered under a CRAM secret nobody holds — reconcile
  (look it up, or run the delete flow) before retrying with the same Atsign.
- feat: `RegistrarAdminService` requests the registrar over an abortable,
  non-redirect-following `http` request bounded by a `requestTimeout`
  (default 30s; zero or less is refused with an `ArgumentError`), and caps
  its response body at 64 KiB, enforced before a chunk is buffered rather
  than after. Both apply to `registerAtsign` and the `/manage-atsigns/`
  delete methods alike; a timed-out or over-cap request's body stream and
  underlying connection are torn down rather than drained, including when the
  stream itself errors, a late response arrives after the timeout already
  fired, or a `.cancel()`'s `onCancel` throws (requires `http: ^1.5.0`).
- fix: a `RegistrarAdminService` built without an `httpClient` closes the
  client it opens for each call once the call ends, so no idle registrar
  connection outlives it; a client passed as `httpClient` is never closed.
- feat: `RegistrarException` carries `endpoint`, `statusCode` and a `reason`
  (`RegistrarFailure`), thrown consistently by every `RegistrarAdminService`
  call — `registerAtsign` and both delete methods — including on a rejected
  super API key, a connection failure (`RegistrarFailure.network`), any
  other non-200 status including a redirect
  (`RegistrarFailure.unexpectedStatus`), and a missing or unrecognized
  `status`, or a `"success"` status whose `data` is null or not a map
  (`RegistrarFailure.malformedResponse`). A non-200 status is reported before
  its body is read, so a large or slow error page is never reported as
  `responseTooLarge` or `timeout`. Exception text never carries the
  registrar's `message`, the raw cramkey or the super key.
- feat: the `RegistrarAdminService` constructor refuses a `registrarUrl`
  with an `ArgumentError` that never echoes the offending value, only when
  `Uri.https` rejects it, it names no host or one of only whitespace and
  dots, it carries user info (a change from 4.0.0, which sent a request to
  whichever host `Uri.https` picked out of it), or its port is outside
  1-65535. A `superApiKey` must be `0x20`-`0x7E`; any other byte, including
  a tab, DEL or a non-ASCII character, is refused with an `ArgumentError`
  naming `superApiKey`, which never echoes the key (a key holding a tab or
  DEL is a change from 4.0.0, which sent it).
- deprecated: `RegistrarAdminService.superApiKey` will be removed in at_auth
  5.0.0.
- feat: `package:at_auth/at_registrar.dart`, a library exporting
  `RegistrarAdminService`, `RegistrarException` and `RegistrarFailure`.
  `RegistrarException` is still catchable as `AtException` through
  `at_auth.dart` alone; catching it by type needs `at_registrar.dart`.

## 4.0.0

- docs: [Upgrading to at_client 4.0](https://github.com/atsign-foundation/at_client_sdk/blob/trunk/docs/upgrade-to-4.md) takes an app from at_client 3 to 4.
- feat: an atKeys file that is not a JSON object is read as
  `AtKeysFormatException`, a `FormatException` whose `reason` and `position`
  say why and at which character, and which holds none of the file's text. A
  JSON value that is not an object no longer fails as a `TypeError`.
- fix: after `CramAuthenticator.authenticate` the lookup's own authenticator
  is back in place, and a second CRAM authentication on a lookup already
  running one throws `StateError`.
- breaking: `AtAuth.create` takes no `atChops`, and its `atLookUp` is a
  required `AtLookupMuxable`.
- breaking: `PkamAuthenticator.authenticate` takes no `enrollmentId`; the
  lookup's authenticator decides which enrollment logs in.
- breaking: `ServerEnrollmentRequest` and `EnrollmentServerResponse` are
  removed; at_client's `client.enrollments.list()` returns each `Enrollment`.
- breaking: `KeyAlgorithmType`, `CryptographicKeyType`, `KeyPartStatus` and
  `AtKeysMaterial` are removed; `CryptographicMaterialAlgorithm`,
  `CryptographicMaterialRole` and `KeyEntryStatus` replace them.
- breaking: `RegistrarApiEndpoint` loses `getFreeAtsign`,
  `getFreeAtsignByCategory`, `registerPerson` and `validatePerson`, and
  `HttpMethod` loses `get`, with the `RegistrarService` methods that used
  them.
- breaking: `authenticatorForChops` is removed, and `authenticatorFor` no
  longer takes `chops` or `signingAlgo`: it signs with the keypair the keys
  hold, under the algorithm they name.
- breaking: `AtKeys.authenticationFor` is removed; use
  `authenticationKeyPairFor`.
- feat: `waitForApproval` takes `cancelled`: once it completes, with a value
  or an error, no further poll starts and the wait throws `StoppedException`. A stopped connection
  ends the wait at once, rather than spending the retry budget.
- build: requires `at_utils` ^4.0.0 and `at_lookup` ^4.0.0.
- feat: `AtKeys.unfileLegacyEnrollment` drops what `fileLegacyMaterial`
  filed for an enrollment that is gone, and nothing another enrollment
  filed.
- breaking: `AtEnrollmentRequest` and `AtEnrollmentRequest.pq` require a
  `session`. Their deprecated `atSign`, `rootDomain`, `apkamPublicKey` and
  `encryptedAPKAMSymmetricKey` parameters are removed, as is the
  `encryptedAPKAMSymmetricKey` field, which nothing read.
- breaking: `AtEnrollmentRequest.pq` refuses `rsa2048` with an
  `ArgumentError`, before anything is sent: an enrollment that takes its keys
  post-quantum authenticates with `mldsa65`. An `rsa2048` request uses the
  legacy key exchange.
- fix: on Linux and macOS, a keyfile, and the `.bak` and `.pre-v1` copies
  written beside it, are readable and writable by their owner alone (mode
  0600), whatever mode the keyfile had before.
- fix: on Linux and macOS, when root rewrites a keyfile, the keyfile and the
  `.bak` and `.pre-v1` copies written beside it take the owner and group of
  the keyfile as it was read, and root does not rewrite a keyfile that is a
  symbolic link or anything other than a regular file.
- fix: a keyfile write that removes a pending enrollment, as a cancelled or
  denied request's does, keeps no copy of it in `.bak`.
- fix: a keyfile at_auth 3.3.0 wrote, which carries `version`, its atSign and
  an empty `keys` array, can be updated or flushed without adding typed key
  material; it is rewritten in the flat shape.
- fix: `FileAtKeysIo` refuses to write keys for one atSign over a keyfile
  that holds no credential and names another atSign.
- fix: a self-enrollment whose keyfile cannot be written fails before it
  sends anything. When the keyfile refuses the save after the request is
  approved, the enrollment it created is revoked, and the error names that
  enrollment and says whether the revoke succeeded.
- build: requires `ffi` ^2.1.0.
- chore: constructing `InMemoryAtKeysIo` outside a test draws an analyzer
  warning: nothing it holds survives the process, and the store a client runs
  on must be durable.

## 4.0.0-rc7

- fix: a refused CRAM authentication reports "Cram authentication failed for
  <atSign>: <reason>", with the reason the atServer gave.
- fix: a keyfile field that does not hold valid base64 is reported by its name
  and the offset of the first bad character.
- fix: a keyfile, or a passphrase-protected keyfile's decrypted content, that
  is not valid JSON is reported with the parser's reason and the character
  where it stopped.
- fix: a passphrase-protected keyfile whose envelope `salt` is not valid
  base64 is refused with `AtDecryptionException`, as its `iv` and `content`
  are.
- build: requires `at_lookup` ^3.7.0-rc4.

## 4.0.0-rc6

- fix: an atSign whose RSA PKAM key is 1024 bits authenticates again, rather
  than failing with "Cannot sign with a 1024-bit key". RSA PKAM keys of other
  sizes than 1024 or 2048 bits are still refused.
- build: requires `at_chops` ^3.7.0.

## 4.0.0-rc5

- feat: `RegistrarService.registerAtSign` (v4 `/register-atsign/`).
- feat: `RegistrarAdminService` for the v4 `/manage-atsigns/` delete flow
  (Super API key).
- refactor: `registrarApiRequest`'s `data` is now `Map<String, dynamic>`.
- BREAKING: removed `getFreeAtSign`, `getFreeAtSignByCategory`,
  `registerPerson` and `validatePerson`; use `registerAtSign`.

## 4.0.0-rc4

- fix: waiting for an enrollment's approval ends at once, with the atServer's
  reason, when the enrollment has expired or the atServer has no record of it
  (`AT0028`), instead of after the whole retry budget.
- chore(deps): at_utils ^4.0.0-rc1

## 4.0.0-rc3

- fix: a keyfile lock left behind by a process that stopped mid-write is
  released within 5 seconds, instead of blocking every other writer for 30.

## 4.0.0-rc2

Logging in and managing enrollments moved to at_client (`Atsign.open`,
`Atsign.enroll` and `client.enrollments`); this release removes what they
replace.

- BREAKING: `AtAuth` and its request and response objects (`AtAuthRequest`,
  `AtAuthResponse`, `AuthRequest`, `AuthResponse`, `AtOnboardingRequest` and
  `AtOnboardingResponse`) are removed. Activate with `activateAtSign(...)`;
  log in with at_client's `Atsign.open`, or check credentials with
  `Atsign.authenticatesAs`. `RetryOptions` is still exported.
- BREAKING: `AtEnrollment` keeps `submit`, `approve` and `waitForApproval`.
  `deny`, `revoke`, `list`, `generateOtp` and `setSpp`, with `Otp` and
  `defaultOtpExpiry`, are at_client's `client.enrollments`; `update` and
  `EnrollmentUpdateRequest` are at_client's `EnrollmentUpdater`.
- BREAKING: `activateAtSign` requires `atLookUp` and
  `AtEnrollment.waitForApproval` requires `atLookup`, each an
  `AtLookupMuxable` it neither builds nor closes.
- BREAKING: `AtEnrollment.approve` requires `approverKeys`, an
  `ApproverKeyMaterial`; `approverChops` is removed, and `approve` no longer
  writes the APKAM symmetric key into the caller's `AtChops`.
- BREAKING: no caller names the enrollment to authenticate as: the keys decide,
  through `AtKeys.enrollmentToAuthenticateAs()`, and a retrofitted keyfile
  authenticates as its successor. A keyfile holding several live enrollments
  throws, naming them.
- BREAKING: `apkamSymmetricKeyResolver` on `AtEnrollmentRequest.pq` and
  `AtEnrollmentResponse` returns a `Stream<String>` rather than one key.
- BREAKING: a self-enrollment no longer approves its own request; a `pending`
  answer is denied and thrown.
- BREAKING: `AtAuthSession` no longer carries `atLookUp`.
- BREAKING: `httpsProbe`, `defaultProbe` and `secureSocketProbe` are removed;
  the check before an activation uses at_lookup's `checkAtSignServer`. at_auth
  no longer depends on at_server_status.
- BREAKING: `AtKeys.toAtChops` and `toAtChopsForEnrollment` are private; use
  `AtKeys.authenticationFor`, or `authenticationKeyPairFor`,
  `encryptionKeyPair` and `selfEncryptionKey` for the material itself.
- BREAKING: `AtKeys.copyWith` is removed; use `addKey`.
- BREAKING: `KeyIOMixin` is removed; read and write a `.atKeys` file with
  `FileAtKeysIo.read` and `write`, or use `AtKeysIo.passphraseCodec` for the
  passphrase envelope alone.
- BREAKING: the registrar's `ActivateApiEndpoint` and
  `RegistrarApiEndpoint.login`/`validate` are removed; use
  `RegistrarApiEndpoint.requestOtp`/`validateOtp`.
- feat: `activateAtSign(...)` activates an atSign with its CRAM secret and
  answers the new enrollment's id.
- feat: `CryptographicMaterialStatus.pending` marks an enrollment's keys between
  submission and approval, managed with `AtKeys.activatePending`,
  `discardEnrollment` and `pendingEnrollmentIds`.
- feat: `AtKeys.holdsAuthenticationMaterial`, `authenticationKeyPairFor`,
  `encryptionKeyPair` and `selfEncryptionKey`.
- feat: `AtKeys.fileLegacyMaterial`, `AtKeys.legacy`,
  `enrollmentSymmetricKey` and `storedEnrollmentId` reach a keyfile's flat
  legacy fields without the deprecated members.
- feat: `InMemoryAtKeysIo.holding(atSign, keys)`, an in-memory store already
  holding a key set.
- feat: the first time `FileAtKeysIo` writes typed keys into a flat keyfile, it
  keeps a `<keyfile>.pre-v1` copy.
- fix: a typed keyfile is written with `"keys": []` again, so an application on
  at_auth 3.3.0 can still read it.
- fix: an approval can fill legacy fields its submission left empty, and a
  keyfile emptied by a denial can take the next request.
- fix: a keyfile whose atSign keys are typed produces working encryption keys.
- fix: activation works with at_lookup's `close()`, which now ends a lookup.
- fix: `waitForApproval` with `logProgress` set no longer waits 500 ms before
  each attempt.
- fix: `AtKeys.metadata` is no longer deprecated.
- build: requires `at_lookup` ^3.7.0-rc2 and `at_commons` ^5.18.0.

## 4.0.0-rc1

A release candidate: adopt it deliberately. The headline is post-quantum
credentials, with an enrollment able to authenticate with ML-DSA-65 while
deployed peers still read what it advertises.

- BREAKING: `package:at_auth/at_auth.dart` no longer reaches `dart:io`.
  `FileAtKeysIo`, and anything else needing a filesystem, a socket or HTTP, is
  in `package:at_auth/at_auth_io.dart`.
- BREAKING: `AtEnrollmentRequest` requires `signingAlgo`.
- BREAKING: `AtOnboardingRequest.atKeysIo` no longer defaults to
  `FileAtKeysIo()`.
- BREAKING: `authenticatorForChops` requires `signingAlgo` and `hashingAlgo`.
- BREAKING: the `.atKeys` typed document groups keys by enrollment, role and
  algorithm. Legacy keyfiles, and those written by 3.3.0, still read.
- BREAKING: a keyfile's role, algorithm and status values are types, and
  `CryptographicMaterialStatus` and `KeyEntryStatus` read values a newer client
  writes rather than refusing them.
- BREAKING: `_apsk` advertises a list. One active `rsa2048` key is still the
  bare public key every deployed peer reads; anything else is a JSON array,
  which deployed peers cannot read.
- BREAKING: `AtKeys.authenticationAlgorithmFor` throws for an algorithm this
  build cannot sign with, rather than returning null.
- BREAKING: `AtOnboardingRequest.atKeys`, `AtAuthRequest.encryptedKeysMap` and
  `AtKeysIo.generateKeyPairs`'s `atSign` are removed; the other members marked
  for removal in v4 now say v5.
- feat: post-quantum self-retrofit: `AtSelfEnrollmentRequest` moves an
  enrollment to an ML-DSA-65 APKAM key, and `AtEnrollment.update` sends the
  `enroll:update` with the possession proof the atServer checks.
- feat: a CRAM activation can mint an ML-DSA-65 APKAM key from the start, and
  `mintLegacyMaterial` opts out of classical keys beside it.
- feat: an enrollment holds one signing key per algorithm and advertises them
  all at `_apsk`; a retired key stays advertised, so what it signed still
  verifies.
- feat: `AtAuthenticator`: at_lookup is handed an authenticator for a PKAM
  key, an `AtChops`, a CRAM secret or an enrollment, rather than credential
  fields.
- feat: `AtEnrollmentRequest.pq(...)` has the approver seal the symmetric key
  to the request's key package, so nothing RSA-wrapped rides the enrollment.
- feat: a keyfile holding several live enrollments is read, and
  `resolveAuthenticatingEnrollment()` lists them rather than choosing one.
- feat: a self-enrollment from an atSign that holds no enrollment approves
  itself over the connection that requested it.
- fix: two processes sharing a keyfile no longer lose each other's writes:
  `FileAtKeysIo` locks across processes, and `WrittenAtKeysIo.update` is one
  operation.
- fix: the `.atKeys` passphrase envelope uses a random salt and carries a
  version; files without one still open.
- fix: `FileAtKeysIo.update` no longer recreates a keyfile deleted while it
  ran, and throws `AtKeysSourceAbsentException`.
- fix: an OTP enrollment that advertises a signing key keeps its private half,
  so the next start no longer mints and advertises a second one.
- fix: `waitForApproval` stops on a refusal it cannot resolve, counts its
  retries as consecutive failures, and opens key records written without an
  `iv`.
- fix: an aborted self-retrofit denies the pending enrollment it created.
- build: requires `at_commons` ^5.16.0, `at_chops` ^3.6.0 and `at_lookup`
  ^3.7.0-rc1.

## 3.3.0
- feat: add `AtAuthSession` (exported) — the explicit auth→client hand-off artifact: the confirmed subset of an auth request that client creation actually needs (`atSign`, `rootDomain`, `namespace`, `atKeysIo`, `enrollmentId`), promoted to its own type so "request" no longer doubles as "session". Keys cross the boundary as an `AtKeysIo` *source*, not as live crypto state: the client derives its own `AtKeys` via `atKeysIo.read(atSign)` rather than adopting auth's `AtChops`/`AtLookUp`. The session also carries auth's already-authenticated `atLookUp` so a caller can *opt in* to reusing that connection (`AtClientManager.fromAuthSession(session, reuse: true)`) and skip a second PKAM handshake; the default hand-off rebuilds a fresh connection.
- feat: `AtAuthImpl.authenticate(...)` and `.onboard(...)` populate the new `AuthResponse.session` on success whenever the request supplied an `atKeysIo` — pass it straight to `AtClientManager.fromAuthSession(...)`. The legacy `atAuthKeys`-only path has no key source to hand across, so it gets no session and keeps behaving exactly as before.
- feat: `AtEnrollmentRequest` now takes a `session` (the requesting app's atSign, rootDomain and the `atKeysIo` its new keys will be persisted into) in place of the individual `atSign`/`rootDomain`/`apkamPublicKey`/`encryptedAPKAMSymmetricKey` params. On approval, `waitForApproval(...)` flushes the completed keyset into `session.atKeysIo` (when it is a `WrittenAtKeysIo`) and hands back a ready-to-use `AtEnrollmentResponse.session`. Supplying neither `session` nor the deprecated `atSign` throws `ArgumentError`. The legacy path (no session, or a read-only `AtKeysIo`) leaves `atAuthKeys` populated for the caller to persist and sets `session` to null.
- deprecation: everything the `AtAuthSession` hand-off replaces is marked `@Deprecated(... 'remove in v4')` and still fully functional in 3.3.0 — `AuthResponse` and its `AtAuthResponse`/`AtOnboardingResponse` subclasses, the `atAuthKeys`/`atLookUp`/`atChops` response fields, `AtEnrollmentResponse.atSign`/`.rootDomain`/`.atAuthKeys`, and the `AtEnrollmentRequest` params listed above. No runtime behaviour changed; this release is additive so consumers can migrate to `session` before at_auth 4.
- feat: add `AtKeysMaterial` — the only key type `AtKeys`'s API deals in (`addKey`, `getKey`, `keysForKeyId`, `keysForEnrollment`, `retireKey`, the `keysList` constructor param, ...). It's fully self-describing: `keyId`/`enrollmentId` plus `keyPartType` (an open `String` — the mechanical crypto role; known tokens in `CryptographicKeyType`: symmetric encryption/authentication and the public/private halves of encryption, verification/signing, encapsulation/decapsulation and key agreement), `keyAlgorithmType` (an open `String` — the algorithm family; known tokens in `KeyAlgorithmType`: `aes256`/`rsa2048`/`ecc_secp256r1`/`ed25519`/`x25519`/`mlkem768`/`mldsa65`/`xwing`, matching the pkam/enrollment `signingAlgo` literals), `bytes`, `operations`, `createdAt`, and `status` (`active`/`retired`/`dead`; `withStatus(...)` copies a material at a new status). Both token fields are deliberately Strings, not enums: unknown tokens are preserved and round-tripped, so a keyfile written by a newer client stays readable — and losslessly flushable — by an older one; whether an algorithm is classical, post-quantum or hybrid is carried by the algorithm token (e.g. `xwing`), not a separate role axis. The wire's nested `keys[].keyParts[]` document shape — grouping the materials sharing a `keyId` (e.g. the public+private halves of a keypair) — is produced/consumed by `encodeAtKeysDocument`/`parseAtKeysDocument` (also exported), not a separate model type. Keys produced by one enrollment are grouped by an optional `enrollmentId` and queried via `AtKeys.keysForEnrollment(...)`; at most one material of a given `CryptographicKeyType` may share an `enrollmentId`.
- feat: `AtKeys.toJson()`/`.fromJson(...)` now produce/consume the versioned typed-keys document shape (`version`, `atsign`, `keys`, with legacy fields flat at the top level — upgrading a legacy file to the typed-keys document is additive, not a format swap), replacing the former codec/resolver/document layer. Backward compatible: `fromJson` accepts json without a `version` field as the legacy flat shape, and throws `AtKeysUnsupportedVersionException` on an unknown version. Typed materials are looked up via `AtKeys.getKey(keyId, type)` and `.keysForKeyId(keyId)`.
- feat: add `WrittenAtKeysIo.flush(Atsign, AtKeys)` — the runtime persist operation: mutate the in-memory `AtKeys` (`addKey`, `retireKey`, ...), then flush the complete state. On an existing file, flush safety-checks the rewrite (`AtKeysAssurance.validateMapUpdate` — nothing may be lost: every existing `(keyId, keyPartType)` must survive with identical fields, though `status` may move forward `active` → `retired` → `dead` and new materials may be added), then rewrites; flushing a legacy `.atKeys` file upgrades it in place to the typed-keys document format (legacy fields preserved byte-for-byte). On a missing file, flush creates it. `write(...)` stays the create-only initial persist. (The `append`/`save` methods that existed briefly during this release's development are gone — never published.) `FileAtKeysIo` writes are atomic (write-to-temp + rename, so a crash can never truncate the keyfile) and a flush over an existing file first preserves it as `<file>.bak`.
- feat: `AtKeysAssurance` is now the single home for all atKeys validation — both the low-level `expect*`/`optional*` value/type checks used by `AtKeysMaterial.fromJson`/`AtKeys.fromJson`, and the structural invariants (`validateKeyMaterials`: duplicate `keyId`, one material of each `CryptographicKeyType` per enrollment, the flush-safety check `validateMapUpdate`).
- feat: add passphrase envelope support via `AtKeysPassphraseEnvelopeCodec` (`encode`/`decode`/`isEnvelope`, argon2id key derivation), and add `InMemoryAtKeysIo` for in-memory/test flows (both exported).
- fix: `AtKeys.==`/`hashCode` now also cover `atsign`, `metadata` (compared structurally — nested maps/lists by value, not identity) and the typed key materials (order-insensitive).
- chore(deps): require `at_chops` ^3.4.1 for hashing algorithm barrel exports used by AtKeys passphrase handling.
- fix: `RegistrarService` now fails loudly on a bad API key instead of reporting
  an ordinary negative result. The constructor throws `AtException` when `apiKey`
  is empty or whitespace-only, and every registrar call that requires
  authentication throws `AtException` naming the endpoint and status code when
  the registrar answers 401/403. Previously a rejected key surfaced as
  `sendActivationOtp()` returning `false` (or an empty atsign list), which is
  indistinguishable from a legitimate "no" — callers that treated a falsy result
  as an expected outcome will now see an exception (#1909).

## 3.2.0
- feat: bound `AtAuthImpl.validateAtServer` with a single overall deadline so a
  dead network can no longer hang authentication/onboarding. `RetryOptions` gains
  an optional `overallTimeout`; when null the default depends on the request:
  authentication uses `AtNetworkTimeouts.effectiveDefault` (30s) so a dead network
  fails fast, while ONBOARDING uses `AtNetworkTimeouts.defaultOnboardingTimeout`
  (5 min) because a newly-registered atSign can take minutes to be provisioned.
  The loop is deadline-driven — it retries every `retryDelay` until the budget is
  spent, then throws `AtTimeoutException`; each inner network call (the atDirectory
  lookup and the connectivity probe) is bounded by the remaining budget and capped
  at 60s. **`RetryOptions.maxRetries` no longer bounds this loop** (the deadline
  does) (#1923). Requires `at_commons ^5.13.0`.
- chore(deps): `at_lookup: ^3.6.0` — `validateAtServer` passes the `timeout`
  parameter that `SecondaryAddressFinder.findSecondary` gained in at_lookup
  3.6.0, so this version does not compile against at_lookup ≤3.5.x.

## 3.1.1
- refactor: route enrollment RSA (encrypt/decrypt `apkamSymmetricKey` under the default encryption keypair) through at_chops (`RsaEncryptionAlgo`) — `crypton` no longer imported in `lib` and moved to `dev_dependencies` (only the enrollment test still uses it for RSA keypair fixtures). Same framing, byte-identical by construction.
- fix: `decodeAtKeys()` now reliably throws `AtDecryptionException` on an incorrect passphrase. The `jsonDecode` of the decrypted bytes now runs inside the decrypt try/catch, so wrong-passphrase garbage no longer escapes as an uncaught `FormatException` (an intermittent failure in `at_keys_io_test`).

## 3.1.0
- feat: `validateAtServer()` now emits progress events and probes atSign connectivity before returning
- fix: `decodeAtKeys()` now throws when an invalid passphrase is provided
- fix: `FileAtKeysIO` now encrypts the key file with a passphrase when one is available
- fix: throws `AtAuthenticationException` when the atSign is already onboarded
- feat: use AtBytes.equals in `AtKeys` (requires at_commons: ^5.9.0)

## 3.0.1
- feat: improve `AtEnrollmentImpl`
- feat: introduce `NamespacePermission`
- fix: ensure directory when writing keys in FileAtKeysIo

## 3.0.0 

- chore(deps): at_chops ^3.0.0
- refactor: remove all singletons, injecting dependecies via `AuthRequest`
- feat: `AtKeysIo` interface which defines interaction between stored/generated keys and at_auth
- feat: `FileAtKeysIo` class which defines implementation
- feat: authentication returns `AtLookup` and `AtChops` via `AuthResponse`
- feat: `AtAuth` exposes a `ProgressStream` to consume status of at_auth

## 2.4.0

- chore(deps): at_commons ^5.5.0

## 2.3.0
- feat: add `AtLookUp? atLookUp` to the `AtAuth` interface so that it can be 
  reused (e.g. by AtClient) once auth is complete

## 2.2.0

- feat: enable callers of `AtAuth.onboard` to control post-auth activation
  completion (set the encryption public key on the server, delete the "cram"
  secret)

## 2.1.0
- fix: potential bug handling atSigns which end in `data` e.g. `@foo_data`

## 2.0.10
- fix: Replace legacy IVs with random IVs for encrypting "defaultEncryptionPrivateKey" and "selfEncryptionKey" in APKAM flow
## 2.0.9
- fix:Enable caching of encryption public key
## 2.0.8
- feat: Add "passPhrase" in "AtAuthRequest" to support password protected atKeys file
- build[deps]: Upgraded the following packages:
  - at_commons to v5.0.2
  - at_auth to v2.2.0
  - lints to v5.0.0
  - test to v1.25.8
  - mocktail to v1.0.4
## 2.0.7
- build[deps]: Upgraded the following packages:
  - at_commons to v5.0.0
  - at_lookup to v3.0.49
  - at_utils to v3.0.19
  - at_chops to v2.0.1
## 2.0.6
- fix: Add "apkamKeysExpiryDuration" to "EnrollmentRequest" to support auto expiry of APKAM keys
## 2.0.5
- fix: set atChops in atLookup before pkam auth in AtAuthImpl
- build[deps]: Upgraded the following packages:
  - at_commons to 4.0.11
  - at_lookup to 3.0.47
- feat: Add signing SigningAlgoType and HashingAlgoType in AtAuthRequest, AtOnboardingRequest
## 2.0.4
- fix: Add "revoke" to the "AtEnrollmentBase" to support enroll:revoke operation
## 2.0.3
- fix: Add optional parameters to the "atAuth" method in "AtAuthInterface"
## 2.0.2
- fix: set default value for app name and device name if they are not passed in the onboarding request.
## 2.0.1
- fix: deprecate enableEnrollment flag in OnboardingRequest and removed the check in AtAuthImpl
## 2.0.0
- build[deps]: Upgraded the following packages:
  - at_commons to 4.0.5
  - at_lookup to 3.0.46
- Implement new methods for enrollment operations within AtEnrollmentImpl and remove older methods.
- Enhance readability by renaming the current classes associated with EnrollmentRequest.

## 1.0.5
- build[deps]: Upgraded the following packages:
  - at_chops to v2.0.0
  - at_lookup to v3.0.45
## 1.0.4
- build[deps]: Upgraded the following packages:
    - at_commons to v4.0.0
    - at_utils to v3.0.16
    - at_chops to v1.0.7
    - at_lookup to v3.0.44
## 1.0.3
- fix: upgrade at_lookup to 3.0.43 since 3.0.42 has breaking change for private key reference
## 1.0.2
- feat: enrollment common code from at_client_mobile and at_onboarding_cli
- chore: upgrade at_lookup to 3.0.42 and at_demo_data to 1.0.3
## 1.0.1
- feat: Introduce "submitEnrollment" and "manageEnrollment" methods for APKAM
## 1.0.0
- Implemented onboard and authenticate methods.
