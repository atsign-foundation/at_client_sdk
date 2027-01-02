## 4.9.0

- fix: `readBy` of an item too long to carry read receipts, and
  `wasMarkedReadByMe` of such an item another Atsign owns, throw on every
  call.
- fix: `watchWithSub` and `watchWithTree` carry on past a parent whose
  sub-collection cannot be opened because its namespace would be too long; that
  parent is listed with no children and a warning names it.
- fix: **Behaviour change** a `get` with `useRemoteAtServer` set to false that
  local storage answers no longer asks an atServer for the value's keys; it
  throws when a key is not held locally. Legacy-encrypted values are unaffected.
- feat: `CryptoContext.keepKeyLookupsLocal` tells a crypto provider when a
  read is one of those.
- fix: a client whose stored last-received notification record cannot be
  decoded starts notification replay as a new install does, and replaces the
  record.
- chore: a client last run on at_client 3.0.43 or earlier starts notification
  replay as a new install does: its old record is no longer copied.
- fix: a malformed `Secret` is reported by the name of the field at fault, and
  reading back a legacy-encrypted value you shared writes no `finer` log line.
- fix: sync carries a record's times both ways. A write that waited to sync
  reaches the atServer with the expiry and start it was given, and a synced
  copy keeps the atServer's times: it is no longer hidden again after a sync,
  and no longer outlives its expiry.
- fix: a remote call refused before it is sent, such as one whose key name
  holds a line feed, no longer reports the client online. Nor does a proxy's
  error reply to the opening `from:`: opening such a client ends offline.
- fix: of two `buildAtClient` calls for one Atsign and enrollment started
  together on different storages, one now throws a `StateError`; both used to
  return a client.
- feat: a notification an atServer's gate refuses is reported once and not sent
  again. `AtNotifyErrorReplyException.isRefusedForGood` is true for AT0033, and
  a `refused` final status calls `onError`.
- fix: a client follows its Atsign's current namespace key whether or not it
  syncs. It asks its atServer when it starts using the key, when a new one
  arrives, and every 15 minutes.

## 4.8.0

- fix: an old content key whose record arrived by sync no longer looks newly
  cut, which put off its rotation.
- fix: removing a recipient from a collection item, or scheduling an item for
  later, no longer makes an open sub-collection delete the sub-items under it.
  Sub-items also stay when the client cannot confirm that their parent is
  gone, for example because the atServer did not answer.
- fix: `cleanupOrphans()` and the `cleanupOrphansOnCreation` option now remove
  nothing, and both are deprecated. Sub-items left after their parent is gone
  stay until they expire.
- fix: `delete` now removes a collection item that is not yet available, with
  its recipients' copies, and `update` and `upsert` remove the copy of a
  recipient taken off such an item.
- fix: `getKeys` and `getAtKeys` list only the keys shared with `sharedWith`, on
  device and atServer; text that is not an Atsign lists nothing.
- fix: with another Atsign's `sharedBy`, a `sharedWith` not yours lists nothing.
- fix: a `subscribeFiltered` stream ends when the client stops or `stopAllSubscriptions` is called.
- fix: `subscribeFiltered` matches its namespace literally, never as a regular expression.
- build: requires at_commons 5.29.0, and the local store refuses its `UpdateVerbBuilder.expect` with an `ArgumentError`.
- fix: an envelope's store and wake-up are sent with `abortOnFailure` to an
  atServer that lists `batch.abortOnFailure`, so that atServer runs no wake-up
  after refusing the store.
- chore: `LocalSecondary`'s constructor takes named parameters for the things
  it uses, not an `AtClient`. Only code that constructs or extends it, through
  a `src/` import, has to change.
- fix: a write through `LocalSecondary`, or a record pulled by sync, with a new
  key longer than the maximum key length is refused with a `DataStoreException`
  on the in-memory and SQLite stores, as it already was on Hive. `AtClient.put`
  already refuses such a key with an `AtKeyException`.
- fix: on Hive, a put that fails writing to disk throws a `DataStoreException`
  where it threw a `FileSystemException`.
- deprecated: `AtClient.putMeta`; use `put`. A key you built yourself, written
  with `putMeta` over an encrypted record, leaves its value unreadable.
- fix: every attempt to send an `AtRpc` response asks for the crypto provider
  chosen before the first. A response that provider cannot seal is not sent,
  unless `notify`'s own legacy fallback applies.
- feat: `CryptoRuntime.advertisesKeyAt` says whether an Atsign has published a namespace key at exactly one namespace, and throws when it cannot tell.
- chore: `PublishedNskeyKeyRing` is deprecated for application code, which asks `CryptoRuntime.advertisesKeyAt`; apps cannot import the class from 5.0.0.
- fix: an ephemeral notification is no longer lost when the sending device's clock is slow. Its lifetime is sent as a duration that the atServer times.
- **Behaviour change**: the client no longer asks the atServer whether it supports ephemeral notifications and explicit expiry, so sending a notification needs an atServer from p3.17.0. An older one refuses every notification.
- fix: `put` and `putMeta` carry a key's `expiresAt` and `availableAt` to local storage and to the atServer on every route. A local or encrypted write dropped them, so a stated expiry never happened.
- fix: a `ttl` counts from the call of `put`, or from the start time when the key names one, and `updatedAt` is the time of the call. The device's clock sets these times, so a wrong clock states wrong times.
- **Behaviour change:** putting a key that `get` returned keeps the record's expiry and start time; it restarted both. To change them, call `Metadata.expireAt`, `availableFrom` or `neverExpire`: setting `ttl` or `ttb` on such a key changes nothing.
- **Behaviour change:** `put` and `putMeta` throw an `AtKeyException` for a key whose `expiresAt` has passed or is not after its own start, or whose times fall after the year 9999.
- fix: a collection item created with a start time and an expiry expires at its stated time; it outlived it by the delay.
- fix: a record this client writes to local storage with a start time ahead is scheduled to be announced on `dataEvents` at that time.
- fix: a scheduled announcement is no longer lost when another record is written or deleted just as it falls due, or when its timer fires a fraction early.
- build: every `put` sends `updatedAt`, which needs atServer 3.13.0 or later.
- fix: a content key record carrying a key that is not 32 bytes is refused with `AtDecryptionException`, where it used to throw `ArgumentError` or read as "not yet available"

## 4.7.2

- fix: code outside a test directory that passes the test-only
  `pqStartupGates` to `AtClientPreference` gets an analyzer warning.
- fix: a client whose posture configures no post-quantum providers, as
  `PqPosture.legacy` does, runs no post-quantum start-up step even when a test
  names `pqStartupGates`.

## 4.7.1

- fix: a client whose signing-root publish gets no reply keeps the key pair,
  and uses it from its next start once the root record lists it as active.
- fix: the root signing key is used only while the record can be read and
  lists it as active.

## 4.7.0

- feat: `Atsign.grantsHeldBy` reads the grants a keyfile's credential holds
  without building a client; it writes nothing.

## 4.6.1

- fix: closing an in-memory store, or stopping a client that closes one, no
  longer waits for listeners on the keystore's changes, so a paused one
  cannot hold it.

## 4.6.0

- feat: a program can retire its enrollment's KEM key of one algorithm with
  `AtClientSecretSharing.retireKeyEstablishmentAlgorithm`. The key stays
  listed as retired, so nothing new is sealed to it, and what was sealed to
  it still opens.
- fix: a client's start-up no longer retires a KEM key its
  `keyEstablishmentAlgorithms` omits; it only adds keys. The key stays in
  the enrollment's key package, and peers can go on sealing to it.
- fix: a running client picks up a KEM key that another program on the same
  file or keychain keyfile adds or retires, so it opens envelopes sealed to a
  new key without a restart, within a minute, at its periodic sweep. An
  app's own `loadApkamKeys` is now called before each periodic sweep.
- fix: a client whose enrollment may only read a namespace no longer tries
  to delete the envelopes it receives there, nor warns at every start that it
  could not; they stay until they expire.

## 4.5.1

- fix: requires `at_chops` 3.10.0 or later.
- fix: a read whose connection drops or times out is reported as the
  atServer being unreachable. Needs at_commons 5.27.0.
- fix: a collection listing whose read loses its connection or times out ends
  with that error; it no longer reports the item as unreadable and carries on.
- fix: `CItem.readBy`, `wasMarkedReadByMe` and `markReadByMe` throw when a read
  fails, a lost connection or timeout included, and read again on the next call.
- fix: invitations calls throw when a listing loses its connection or times
  out; they no longer act on a short list.

## 4.5.0

- chore: no longer depends on `crypton` or `encrypt`. Needs `at_chops` 3.9.0
  and `at_auth` 4.2.0.
- deprecated: `AtClientUtil.signChallenge`; sign with at_chops'
  `RsaSignatureAlgo` instead.
- removed: `AESCodec`, `AESEncrypter`, `AESDecrypter` and their sinks, and
  `EncryptionUtil.encryptBytes` and `decryptBytes`, none of them exported;
  `EncryptionUtil.getIV` returns at_chops' `InitialisationVector`.
- feat: a wait for an enrollment's approval can be given a limit,
  `approvalTimeout`; when it passes, `AtEnrollmentApprovalTimeoutException` is
  thrown and the request stays pending, to be waited on again.
- fix: `Atsign.enroll` refusing a keys store that already holds live keys
  names the enrollment, app, device and namespaces they were recorded under.
- fix: `PendingEnrollment.stop()` and `cancel()` end every wait running on
  that pending enrollment at once, even one in the middle of a poll, when
  the pending enrollment built its connection.

Post-quantum only.

- fix: when a client that runs no sync is notified that another enrollment
  has sent it a key and cannot read the atServer, it reads again within a
  minute instead of waiting for a restart.
- fix: `sweepOnce` throws `StoppedException`, rather than returning, when
  the client stops while it waits on an envelope another sweep is handling.

## 4.4.0

- fix: `AtClient.collection` throws `ArgumentError` when an open collection is
  reopened with another `defaultExpiration`.
- fix: `AtCollection.create` with an id can create an item again after it was
  deleted elsewhere or expired.
- fix: `AtCollection.create` with an id throws, without writing, when it
  cannot check whether the item exists, as happens offline.
- fix: a collection read that cannot reach an atServer throws the original
  exception, not `CItemReadException`.
- feat: `isTransportFailure` tells a connection failure from an unreadable
  record.
- fix: a `typeTag` or `writeTypeTag` over 128 characters or with a line break
  throws `ArgumentError`.
- fix: `AtRpc` logs routine requests at info and names the Atsign that sent
  them.

Post-quantum only.

- fix: a mint lock refusal says when to retry.
- fix: a key-sharing envelope sent by this version reaches a recipient that
  runs no sync, whatever the sender's client namespace.
- fix: a key another enrollment conveys is kept, not lost, when it cannot be
  filed at once.

## 4.3.1

Replaces 4.3.0, which was retracted.

- fix: `schemeOf` throws `KeyNotFoundException` for an own record that has
  expired or is not live yet.

Post-quantum only.

- fix: programs enrolled for different namespaces on one Atsign can write to
  each other. A write to your own Atsign no longer throws
  `NskeyPrivateNotHeldException`.
- fix: a value written to your own Atsign opens on its other enrollments.
- fix: a notification no longer arrives before the key needed to open it.
- fix: at_client 3.3.1 to 3.11 skip post-quantum values instead of dropping
  their connection.
- fix: a shared value opens when read with a key naming only the sharer.
- fix: revoking an enrollment no longer blocks new namespace keys for
  minutes.
- fix: a refused namespace key mint says why.
- feat: `rotate` and `rotateNamespaceKey` take an optional `decidedOn`.
- fix: `rotateContentKey(deleteSuperseded: true)` needs the atServer.
- feat: `sealToNamespace` works on a write to your own Atsign.
- feat: `pqBootstrap.startupReport` reports what post-quantum start-up did.
- fix: post-quantum start-up always finishes.
- feat: `SealingSchemeMismatchException` is exported from `at_client.dart`.

## 4.2.0

- feat: `AtNotifyErrorReplyException`, an `AtClientException`, is what
  `NotificationResult.atClientException` holds when the atServer answers a
  `notify:` with an `error:` reply that names a code. `errorCode` is the
  code, and `isRefusedForGood` is true for AT0009, a notify the atServer
  does not authorise, which sent again unchanged is refused again unless the
  enrollment's grants change. The message is unchanged, and for AT0015 it is
  also the `AtKeyNotFoundException` it was.
- fix: `AtRpc` no longer sends again a request, or an answer from a half
  built with `serveAskersBeneath`, that the atServer refuses for good, or
  whose sealed value is longer than `maxDataSize`. `sendRequest` throws the
  refusal after one try; 4.1.0 tried it up to `maxSendAttempts` times first.
- fix: `AtClientBindings.notify` no longer sends again a notify the atServer
  refuses for good, or one `notify` refuses because its posture refuses the
  legacy send, its crypto provider is not registered, the namespace it seals
  to has no key, its enrollment may not file the content key, or its sealed
  value is longer than `maxDataSize`; 4.1.0 tried it `maxTries` times.
- fix: `AtClientBindings.notify`, given a notify the atServer answers with
  AT0003 or AT0401 while the caller waits for the final status, tries it
  `maxTries` times and returns the last result, as it did when the status
  call succeeded; when the status call failed, 4.1.0 threw that failure
  after one try.
- fix: `notify` no longer asks for the final status of a notify the
  atServer answered with AT0009, AT0003 or AT0401, or one the client
  refused before sending it: its validation refused it, such as one whose
  `sharedBy` names another Atsign, it failed with an `AtKeyException`, its
  posture refused the legacy send, its crypto provider is not registered,
  no scheme can seal it, the namespace it seals to has no key, its
  enrollment may not file the content key, or its sealed value is longer
  than `maxDataSize`. Such a notify, waited for, now returns its refusal
  where a failing status call could throw. For all of these `onSuccess` is
  not called, and `onError` is called once, where the poll could call
  `onSuccess`, or `onError` a second time.
- fix: an `AtRpc` asking half built with `answererNameSpace` forgets a
  request `notify` refuses on its first attempt, unless an earlier send of
  it still waits, so refused requests no longer pile up among the 1000 it
  remembers and push waiting requests out. While it holds 1000, the first
  refused request still pushes out the oldest.
- fix: a notify the final-status poll finds delivered no longer carries
  the exception of the send that failed, whatever it was, so
  `AtClientBindings.notify`, when the caller waits for the final status,
  no longer sends it again.
- fix: `AtClientBindings.notify` and `AtRpc` try once, and `notify` asks no
  final status of, a notify no scheme can seal: the crypto provider its
  caller named cannot handle the key, or the recipient advertises, or the
  sender's own copy of the content key names, no key under an algorithm
  this client seals to, or the recipient's key opens only constructions
  this client's provider does not produce. Both also try once a notify whose validation
  refuses what its key names, a recipient that is not a well-formed Atsign
  among them, and one that fails with an `AtKeyException`. Each result's
  message is unchanged, and the scheme refusal is still an
  `AtEncryptionException`. The result's type for a key name the key
  validator does not take, a `sharedBy` that is not a well-formed Atsign or
  not this client's, a recipient that is not a well-formed Atsign or is too
  long, and a sealed value longer than `maxDataSize` is now an unexported
  `AtClientException` subtype; a key name that fails with an
  `AtKeyException` keeps that type. 4.1.0 tried each up to `maxTries` or
  `maxSendAttempts` times; each now logs one warning that it was refused and
  not sent again.
- note: `notify` now sends through `RemoteSecondary.executeNotify`, marked
  `@internal`, so a mock or subclass of `RemoteSecondary` that stubs only
  `executeVerb` no longer sees a notify's `notify:` command.
- feat: `grantCovering(grants, key)` is exported: it answers which of an
  enrollment's grants covers a key, spelt in any case, and the access it
  gives.
- feat: `client.ownGrants()` gives the grants of the credential a client
  authenticates with: `isPrimary` for an Atsign's own keys, and the
  namespaces and access its enrollment holds. It throws an `AtException`
  when it cannot tell, or `StoppedException` when a stopped client must ask
  its atServer.
- feat: an enrolled client whose keys store records its grants no longer
  waits for, or fails on, an unreachable atServer before a local operation.
  A revoked or expired enrollment's local operations therefore go on, and
  the refusal comes from its first operation that reaches the atServer, or
  from sync.
- fix: `LocalSecondary.isEnrollmentAuthorizedForOperation` lower-cases a
  key passed to it as a string before matching it to a dotted grant, as
  `grantCovering` does. Every check the client makes itself already passed
  the key in lower case.
- fix: an enrolled approver that cannot tell what its own enrollment was
  granted conveys nothing to the enrollment it approves, and throws an
  `AtEnrollmentException`. It read a record missing from the atServer's
  enrollment list as no limit. It now reads its grants as `ownGrants()`
  does.
- feat: `AtRpcClient.call` takes `answerTimeout`: once the request has been
  sent, the call waits that long for the answer, then throws
  `AtTimeoutException` and drops the request, which a caller's own
  `.timeout` on the returned future does not do. Zero or less throws as soon
  as the request is sent. A call given `answerTimeout` whose notification
  listener is not up in time throws `AtTimeoutException` too.
- fix: an `AtRpcClient.call` whose every send failed no longer leaves its
  request counted among the 1000 an `AtRpc` built with `answererNameSpace`
  remembers, so such requests no longer push out one that is still waiting
  for its answer.
- feat: `NotificationResult.thrown` holds the `AtException` a failed notify
  threw, so a caller can tell a timeout or a connection failure from a
  refusal without reading the message; it is null when notify made the
  failure itself or what was thrown is not an `AtException`. A send that
  timed out leaves an `AtTimeoutException` there too, so it does not say the
  poll stopped: a result whose `atClientException` is an
  `AtTimeoutException` is one whose poll stopped with the notification still
  queued, and at_client leaves one there in no other case.
- fix: `notify`'s poll for a final delivery status stops 5 minutes after the
  send, whether or not the caller waits for it; it asked every 2 seconds
  until the notification expired. A notification still queued then is
  reported `undelivered` with an `AtClientException` saying its final status
  is not known, `onError` is called once, and nothing is thrown. It may still
  be delivered; `getStatus` says whether it was. A delivery made after the
  stop never reaches `onSuccess`, and the result stays `undelivered`, where
  4.1.0 went on asking and reported it delivered.
- fix: the poll's first ask is half a second after the send; the pauses
  before the next asks are 2, 3, 5, 8, 13, 20 and 30 seconds, then 30
  seconds each. A delivery is noticed up to 30 seconds after it is made,
  where 4.1.0 asked every 2 seconds.
- fix: `AtClientBindings.notify` does not send again a notification whose
  final status was not known when the poll stopped.
- fix: `onError` is called, once, for a notification the atServer reports
  expired or errored, or no longer holds. The result it is given carries no
  exception: its `atClientException` is null. A status notify does not know
  still ends the poll with no callback, and now logs a warning.
- fix: `onError` is no longer called twice for a notify whose send failed,
  when the notification then proves undelivered, its status cannot be
  fetched while nobody waits for it, or the service stops.
- fix: an `onSuccess` or `onError` that throws synchronously is no longer
  taken for a failure to learn the final status. An awaited `notify` throws
  what it threw, as before; when nobody awaits the notification, its error
  is logged, where 4.1.0 reported it in the result as a failure to learn
  the final status and called `onError` (a second time, when `onError` was
  the callback that threw). Since `onError` is now called for a
  notification reported expired or errored, or no longer held, and at the
  5-minute stop, an awaited `notify` whose `onError` throws there throws
  what it threw; 4.1.0 called no `onError` there.
- fix: `selfRetrofit` and `retrofitIdentity` are no longer exported, from
  `at_client_mixins.dart` or through the at_client_cli and at_client_flutter
  barrels, so an app that called either no longer compiles. They were never
  meant for an app to call: a client retrofits itself at start. Called with
  no `signingAlgo` under the default `PqPosture.legacy` they mint an
  `rsa2048` enrollment, and a keyfile is retrofitted once, so it is then
  refused a retrofit to `mldsa65`.
- build: requires at_lookup 4.2.0.

## 4.1.0

What changes for an app upgrading from 4.0.0. The 4.1.0-rc.1 and 4.1.0-rc.2
sections below list every change before this release.

Upgrade readers first: a recipient on 4.0.0 cannot open a value whose sender
filed the content key beneath the recipient's key level, as a `pqActive`
client seeding namespace keys now can.

Changes an upgrade may need code for:

- fix: under a `remoteOnly` `AtClientPreference.remoteLocalPref`, a get,
  put, putMeta or delete whose request options leave `useRemoteAtServer`
  unset goes to the atServer. To keep such a write local, set
  `useRemoteAtServer = false`.
- fix: when an `AtRpc` asker cannot send its request, `sendRequest` throws,
  where 4.0.0 returned normally, and `AtRpcClient.call` completes with the
  error, where 4.0.0 waited for an answer that could not come. An asker
  built without `answererNameSpace` re-sends a request whose notify reports a
  failure, so an answering half without `enableRequestMutex` can run its
  handler for that request twice.
- fix: `collection` folds a namespace, and `AtCollection` an item id or
  `subName`, to lower case, and refuses with `ArgumentError` an id that is
  empty or holds `.`, `:`, `@`, whitespace or a control character. A new
  item's id must be 1 to 64 characters of a-z, 0-9, `-` and `_`.
- fix: opening a namespace already open on the client with another type tag
  throws `ArgumentError`, rather than returning the first collection.
- feat: `AtClient.getMeta` reads metadata without the value, so it no longer
  decrypts, and returns null for a record that is held but not visible now.
- fix: `Atsign.open` throws `AtKeysUnusableException` before connecting for
  keys it cannot use, and `AtNoCredentialException` and
  `AtEnrollmentPendingException` are `AtKeysUnusableException`s too.
- fix: when an `AtLookUp` of your own returns an `error:` reply, at_client
  throws the exception the reply's code stands for, such as
  `AtKeyNotFoundException` from `get` for AT0015, where it threw
  `AtClientException`.
- fix: a PKAM reply that is not a refusal, such as AT0011, no longer reads as
  one: connecting reports offline, carrying the error.
- fix: `Atsign.activate` stopped while it authenticates or first connects
  throws `StoppedException`.
- note: an `AtClient` implementation adds `writeTypeTag` to `collection` and
  `getRequestOptions` to `getMeta`, and refuses a second type tag as
  `collection` does. `AtCollection.subCollection` takes `writeTypeTag` too.
- deprecated: `fetchOfflineNotifications`, for
  `AtClientPreference.notificationReplay`; `Atsign.resumeEnrollment`'s `app`
  and `device`, which are ignored; and `AtEnrollmentPendingException.several`.

New:

- feat: `package:at_client/passkey.dart` onboards and opens an Atsign with a
  passkey, keeping its sealed `@keys` document on the atServer. The names of
  its records change after this release only with a compatibility path.
- feat: `AtClientPreference.notificationReplay` chooses where the monitor
  replays notifications from: connect, resume, a window (1 hour by default)
  or full. A notification is delivered once per (from, id), even after a
  reconnect, among the latest 1024 its notification service remembers.
- feat: every `from:` names the app, from
  `AtClientPreference.atClientParticulars`, and at_client as the SDK. An app
  that sets no `appName` is named after its program file, with one warning.
- feat: `AtRpc` serves askers that each hold only a namespace one label
  beneath the service's, through `serveAskersBeneath` and
  `answererNameSpace`.
- feat: at `pqActive`, a client whose enrollment may not write at a
  recipient's key level files the content key at its own level, and a share
  no grant lets it file throws `ContentKeyFilingRefusedException`.
- feat: every envelope at_client signs names its signer's Atsign, and
  at_client's verifiers refuse one naming another Atsign. Experimental
  `verifySignedEnvelope` checks an application envelope with no `AtClient`.
- feat: `Atsign.activate` takes an optional `apkamKeyPair` to enroll in place
  of a minted one.
- fix: `Atsign.enroll` refuses an AtKeys store already waiting on an
  enrollment, naming it for `resumeEnrollment`. Of two enrolls into one
  keyfile at once, or into one keychain from one isolate, only one files its
  request.
- feat: a pending enrollment's wait ends with `AtEnrollmentDeniedException`
  when the atServer denies it and `AtEnrollmentExpiredException` when it has
  expired, removing the pending keys.
- feat: `client.connection` reads refused, with its cause, while the
  atServer refuses the notification connection, which keeps retrying up to 5
  minutes apart.
- feat: `AtKeysUnusableException`, `AtKeysPassphraseException`,
  `AtEnrollmentDeniedException`, `AtEnrollmentExpiredException`,
  `AtAuthErrorReplyException` and `AtClientParticulars` are exported.
- build: requires at_auth 4.1.0, at_chops 3.8.0, at_lookup 4.1.0 and
  at_commons 5.26.0.

Since 4.1.0-rc.2:

- fix: `Atsign.enroll` throws `AtKeysUnusableException` for keys it cannot
  read, as `Atsign.open` does, before sending anything, and a request it
  sent but could not file throws `AtEnrollmentException` naming it.
- fix: the `AtRpc` change above now covers an asker built without
  `answererNameSpace`, and `AtRpcClient.call` completes with its answer if
  that arrived before the send failed.
- fix: a `SyncProgressListener` that removes itself while handling an event
  no longer makes stopping sync fail part way, and one added after sync
  stops hears one stopped event and is not kept.

## 4.1.0-rc.2

Upgrade readers first: a recipient on 4.1.0-rc.1 or earlier cannot open a
value whose sender filed the content key beneath the recipient's key level.

- fix: at `pqReady` and `pqActive`, a value opens when its sender filed the
  content key at the sender's own level, beneath the recipient's key; a
  value naming a level its own name does not end with is refused with
  `AtDecryptionException`.
- feat: at `pqActive`, a client seeding namespace keys whose enrollment
  may not write at its recipient's key level, such as one holding
  `pump.dev.x.atsc:rw` sharing with a service keyed at `dev.x.atsc`, can
  share: it files the content key at its own level. A share no
  grant lets it file throws `ContentKeyFilingRefusedException`. Without
  `seedNamespaceKeys` it files at the recipient's level as before, where
  the share is refused.
- feat: `AtRpc` can serve askers that each hold only a namespace one label
  beneath the service's, such as device enrollments holding `pump.dev.x.atsc`
  asking a service at `dev.x.atsc`: build the answering half with
  `serveAskersBeneath: true`, read the asker's namespace from
  `AtRpcReq.arrivedUnder`, and build each asker with `answererNameSpace`.
  The service and its devices can be enrollments of one Atsign.
  A legacy request is answered with legacy encryption, and any other with
  the crypto provider it arrived under, pinned to the asker's key at its
  namespace when the asker is another Atsign; notify refuses an answer
  it cannot encrypt as asked, such as one pinned to an asker with no key
  there (sent with legacy encryption instead where the client allows the
  legacy fallback), or a legacy one where the service's posture refuses
  legacy. An asker at `PqPosture.legacy` sends with legacy encryption.
  Do not also run, on the service's Atsign, an `AtRpc` built without them
  at `pump.dev.x.atsc`: it would answer the same requests.
- feat: when an `AtRpc` asker built with `answererNameSpace` cannot send its
  request, `AtRpcClient.call` completes with the error: at once when notify
  refuses it for a reason `AtRpc.serveAskersBeneath`'s dartdoc lists, such
  as no key at that namespace, and otherwise once the attempts run out.
  Where the client allows the legacy fallback (not at `pqActive`), a
  request to a service with no key at that namespace goes with legacy
  encryption instead. At `pqReady` and above, a call to another Atsign
  that names the legacy crypto provider is refused; to the asker's own
  Atsign, only at `pqActive`.
  Such an asker refuses a request id outside 0 to 2^53 - 1 with
  `ArgumentError` before anything is sent.
- chore: requires at_auth 4.1.0-rc.2.

## 4.1.0-rc.1

- fix: keys and enrollment messages, `AtNoCredentialException`'s and
  `AtEnrollmentPendingException`'s among them, name where the keys are as
  "the AtKeys store (<path>)", "the AtKeys store (this device's keychain)"
  or "the AtKeys store".
- fix: `AtEnrollmentPendingException` names each pending enrollment id in
  double quotes, with its control characters escaped.
- fix: `Atsign.enroll`'s refusal of an AtKeys store already waiting on an
  enrollment names its id, app and device in double quotes, with their
  control characters escaped.
- fix: `Atsign.enroll` refuses an AtKeys store already waiting on an
  enrollment for the Atsign, whatever that enrollment's app and device,
  before anything is sent, and names it: resume it with `resumeEnrollment`.
  at_client_flutter 2.1.0-rc.1's `ApkamActivationDialog` resumes such a request.
- fix: of two `Atsign.enroll` calls into one keyfile at once, or into one
  keychain from one isolate, only one files its request. The other throws
  `AtEnrollmentException` naming the enrollment it sent, which the Atsign's
  manager can deny.
- fix: when another `PendingEnrollment` for the same request has cancelled
  it, an approval that lands in a wait files nothing and throws
  `AtEnrollmentCancelledException`, saying the Atsign's manager can revoke
  it. When another has already filed the approval, the wait ends approved.
- fix: `Atsign.resumeEnrollment` returns the AtKeys store's one pending
  enrollment whatever app and device it was filed under, so its `app` and
  `device` parameters are deprecated and ignored.
  `AtEnrollmentPendingException.several` is deprecated, since nothing throws
  it.
- feat: `AtKeysPassphraseException` is exported: it is an unreadable
  keyfile's `error` when its passphrase is missing or does not open it.
- fix: a pending enrollment's wait that the atServer denies throws `AtEnrollmentDeniedException`, now exported, and removes the pending keys; when the AtKeys store cannot remove them after a denial or expiry, the exception's message says they stay; a wait that ends on any other refusal keeps the request for `resumeEnrollment`, even when the atServer's error text contains "denied".
- docs: the names of the passkey records on the atServer (the `atkeys.<enrollmentId>.a.__e` document, the `_<lookupHex>.<ns>` pointer, the `atkeys-lock.<enrollmentId>.a.__e` lock and the `completion-due.<enrollmentId>.a.__e` record) are promised from the first stable release, as at_auth's passkey HKDF labels and record layout are: after it they change only with a compatibility path.
- fix: passkey errors show an unexpected atServer reply or a refused Atsign in quotes, with its control and format characters escaped, so each stays on one line. An unexpected reply to a read of the sealed `@keys` document is named by its length, not shown. A sealed record or document that holds a newline or a carriage return is refused without showing it.
- fix: a client opened through `PasskeyCustody` keeps working after its first connection. `AtServerAtKeysIo` holds the passkey-derived APKAM key pair for the session, files it as the enrollment's authentication material in every read (after the first, from the document it last read, with no atServer round trip), and never stores the private half in the `@keys` document, nor the public half as typed authentication material. A write that carries other private authentication material is refused with `AtServerAtKeysWriteException`. `close()` zeroes the private key and a read after it throws. A write still running at `close()` finishes whole; a write queued behind it is refused with `AtServerAtKeysWriteException` and makes no atServer call. Passkey custody also refuses a restored document whose flat APKAM public key is not the passkey-derived one, binds each sealed record to its Atsign and type, and accepts only an Atsign with one leading `@` (`alice` and `left@right` are refused as invalid).
- fix: the passkey vault's auth seed is zeroed as soon as the APKAM key pair is derived from it, before PKAM, and stopping the passkey session zeroes what it can. The APKAM private key (an immutable `String` in the authenticator) and the `@keys` private keys stay in memory for the session and cannot be wiped in Dart.
- fix: `AtServerAtKeysIo.update` builds on a fresh read of the stored document, not the copy read at login, so a second tab's update after another tab's write lands.
- fix: `AtServerAtKeysIo` runs `write`, `flush` and `update` on one instance one at a time, so overlapping updates from one client each keep the other's change.
- feat: every `AtServerAtKeysIo` write holds the enrollment's lock on the atServer, which lasts 10 seconds by default, so two tabs or devices writing one enrollment's `@keys` take turns; a write reuses its store's lease while at least half the ttl is left, and otherwise waits for that lock to run out before it takes the lock again. The lock is not a fence: a put sent while the lease is held can land after it expires, once another writer has taken the lock and put, and then drops that writer's material while both writes report success; needing half the ttl left is the only guard. A write whose lease has less than half the ttl left when it is ready to put takes the lock again, and an `update` then runs its mutate again on a fresh read. A write that cannot take the lock within 15 seconds by default, or whose third lease is also too short, throws `AtServerAtKeysLockedException`, puts nothing and leaves the store usable. The lock needs an atServer from p3.13.0, and an expired lock stops blocking at once from p3.16.5. `EnrollmentDocumentStore` gains `tryLock`, and `ServerMutexLease` gains `remaining`.
- fix: `AtServerAtKeysIo` takes `atSign`, `seal` and `open` in place of the passkey vault, and throws `ArgumentError` for a call naming another Atsign. An enrollment whose keys it strips keeps its namespaces, app and device names.
- docs: `PasskeyLostException` and `PasskeyCustody.open` say that a failed prompt (a `PasskeyCeremonyException` cause) may be a plain cancel, because WebAuthn reports a cancel and a missing passkey alike, and that nothing is deleted, revoked or cleared after a failed or cancelled prompt. An app offers "Try again" and "Reset" and never resets on its own. `PasskeyCustody.onboard` says that a failed or cancelled prompt that registers the passkey writes nothing, so the same call can be made again.
- feat: when `PasskeyCustody.onboard` registers a new passkey and then fails before it starts completing the activation, including because the assertion that follows is cancelled, fails or yields no usable PRF output, the passkey is reported to the platform as unknown (where the port supports it) and the error propagates unchanged, without waiting for the platform to take the report. A failure while completing the activation, or after it, reports nothing.
- feat: `PasskeyCustody.onboard` writes the sealed `@keys` document and pointer before it deletes the CRAM secret, so an interrupted onboarding can be run again with the same CRAM secret; once the secret is deleted the Atsign is onboarded, and `open` logs in with the passkey. Nothing is kept on the device until then, and onboarding asks for persistent storage before it activates.
- feat: `PasskeyCustody.onboard` stores a new record on the atServer, `completion-due.<enrollmentId>.a.__e@<atSign>`, from before it writes the `@keys` document until the completion's last step, and records in it when the CRAM secret is deleted. Onboarding fails if a write of that record fails.
- feat: when an exception stops `PasskeyCustody.onboard` once the passkey's pointer is written, it throws `PasskeyOnboardingIncompleteException`, naming the Atsign, with the failure as its `cause`; `open` with the passkey then finishes the onboarding, unless its enrollment has been revoked since or `open` refuses another published encryption public key. A failure before that is thrown as it is, and the onboarding is run again with the same CRAM secret.
- fix: `PasskeyCustody.open` finishes an onboarding that stopped after writing its pointer, while that onboarding's completion is due: it deletes the CRAM secret, then revokes every other approved enrollment, then publishes the document's key. It publishes over another key only when the onboarding recorded that its own delete of the CRAM secret answered, and otherwise refuses another key with `PublicKeyMismatchException` before it sends any delete, revoke or publish. Once the completion is done it revokes nothing: it publishes the document's key when none is published, and refuses another. Each revoke is logged as a warning naming the Atsign and the revoked enrollment. It fails the open if any of these fails. A login that succeeds with the device's saved hints sends none of them. `EnrollmentSession.publicKeysMatch` is replaced by `publishedEncryptionKey`, which says whether the atServer publishes no encryption public key, the document's, or another; a document holding none counts as matching.
- feat: `EnrollmentSession` gains `recordCompletionDue`, `completionDue` and `clearCompletionDue`, which an implementation must add, and `package:at_client/passkey.dart` exports `CompletionDue`.
- feat: `AtServerAtKeysIo.keepsAllOf` reports whether the stored document already holds everything the given keys hold.
- fix: `AtServerAtKeysIo` throws `ArgumentError` when built with a `lockTtl` under a millisecond or over 15 minutes, or a `lockWait` that is not positive, instead of failing at its first write.
- feat: an onboarding deletes the CRAM secret, then revokes every other approved enrollment of the Atsign, then publishes its encryption public key, so no enrollment approved before the CRAM secret was deleted survives, and a passkey from an interrupted attempt is refused as lost. A revoke that fails fails the onboarding without reporting the new passkey to the platform, and `open` then finishes it unless its enrollment has been revoked since. A revoke the atServer refuses (`AT0028`, `AT0029`, `AT0031` or `AT0032`, as for an enrollment that has expired, no longer exists, is no longer approved or is one it will not revoke) fails the onboarding only when another approved enrollment is still listed afterwards; any other failed revoke, such as a lost connection, a timeout or a paused or busy atServer, fails it at once.
- fix: `PasskeyCustody.open` takes the saved hints only when it has both ids; one alone is treated as none. When the narrowed ceremony fails or the atServer refuses PKAM for the saved enrollment, it retries once as a device with no hints, under the setup lock, and a success replaces the saved ids. A cancelled ceremony cannot be told from a deleted passkey and is retried too. Both ids are saved in one write.
- fix: a passkey login reads the atServer's refusal of its PKAM in any form the atServer writes it, so AT0025, AT0027 and AT0028 whether or not the reply names the enrollment, AT0029, and a reply with no code report a lost passkey, at once on a device with no saved hints, and on a device with hints when a retry without them is refused too. Neither a failure before the `pkam:` is sent, such as an error answer to its `from:`, nor a proxy's error answer to the `from:` of a reconnect after the `pkam:` is a lost passkey, and each keeps the device's saved hints.
- fix: the `from:` of a passkey login's PKAM, and of the PKAM that follows an onboarding's activation, names at_client as the SDK, with its version.
- fix: a write of the passkey hints that fails with an `Exception` does not fail `PasskeyCustody.onboard` or `open`: it is logged as a warning naming the Atsign, and the next login saves the hints. A remembered credential id or enrollment id whose read fails with an `Exception`, or an enrollment id outside the enrollment id alphabet, counts as no hints and is never sent; an `Error` from either read still fails `open`.
- feat: `package:at_client/passkey.dart` is a new library for onboarding and
  opening an atSign with a passkey. `PasskeyCustody.onboard` and `open` each
  return a `PasskeySession`: the `AtClient` running as the Atsign's enrollment,
  which persists its `@keys` through an `AtServerAtKeysIo`, and the passkey's
  vault. Stopping the session, or its client, closes the key store and then
  the vault once the client has stopped, or after 10 seconds plus the longest
  one write may wait for the enrollment's lock (`AtServerAtKeysIo.lockWaitBound`,
  75 seconds by default) if that stop or a queued `@keys` write is still
  running, so one write waiting out another writer's lock still lands, though a
  write queued behind it may be refused;
  `AtClient.stop()` closes no key
  store. `PasskeyCustody` takes one `PasskeyHintStore` for the device's saved
  hints and a `setupLockPrefix` for its per-atSign setup lock, and `PkamRefusedException`
  says an approver can `enroll:unrevoke` a revoked enrollment.
  `AtServerAtKeysIo` keeps the sealed
  @keys document on the atServer: it creates the document, reads each write
  back, and refuses as follows: `write` refuses when a document exists; `flush`
  creates a missing document and refuses a change that drops stored material;
  after that refusal, a foreign private authentication key or a read-back that
  differs, it accepts no further writes. The library also
  exports the enrollment gateway, session and document and pointer stores that
  onboarding and open run on.
- fix: an atServer whose answer to `from:` holds no challenge to sign
  leaves the connection offline with cause `unreachable`, not refused,
  and a first open hands back its client. The client still signs
  nothing.
- fix: a code other than a refusal in reply to a PKAM, such as AT0011, no
  longer reads as a refusal: connecting reports offline carrying the error,
  a verb that meets it leaves the connection state as it was, a first open
  hands back its client, and `Atsign.authenticatesAs` throws the error.
- fix: `Atsign.activate` over an `atLookUp` of your own that you stop while
  it authenticates by PKAM throws `StoppedException`, not
  `AtAuthenticationException`; stopped while its client first connects, it
  stops that client and throws `StoppedException` rather than returning it.
  A post-quantum activation stopped while it mints its signing root does the
  same, and `mintSigningRootAfterActivation` rethrows a `StoppedException`
  instead of logging it, as it still logs every other error.
- feat: a PKAM the atServer refuses with AT0028 reports the connection
  refused with cause `invalidEnrollment`, as AT0029 does, and
  `PendingEnrollment` removes an expired request's pending keys on either
  code. AT0028 in reply to any verb but a PKAM and its `from:` still
  leaves the connection online. `AtEnrollmentExpiredException` is
  exported.
- fix: a verb sent through `AtClient.getRemoteSecondary()` that is refused
  when it authenticates throws the `AtAuthErrorReplyException` at_auth
  raised, whose `errorCode` is the atServer's code, and the connection state
  takes a refusal's cause from that code, never from the text of an
  exception's message. An authenticator of your own reports a code by
  throwing that exception. `AtAuthErrorReplyException` is exported.
- fix: when an `AtLookUp` of your own returns an `error:` reply rather than
  throwing, at_client's response parser throws the exception the reply's
  code stands for, where it threw `AtClientException`. For AT0015, `get`
  and `getMeta` throw `AtKeyNotFoundException`, still an
  `AtClientException`, and `NotificationService.getStatus` throws
  `KeyNotFoundException`, which is not one. For a code with no exception of
  its own, such as AT0014 for a reply naming no code, the parser throws a
  plain `AtException`, and `get` and `getMeta` still throw
  `AtClientException`.
- feat: every `from:` at_client sends to authenticate names the app, from
  `AtClientPreference.atClientParticulars`, and at_client as the SDK. An app
  that sets no `appName`, or a blank one, is named after its program file
  and the client logs one warning when it starts; an unset `appVersion` is
  sent as `unknown`. at_client sends its own version as `version` on every
  one of them.
- feat: `Atsign.authenticatesAs` and `PendingEnrollment` take optional
  `particulars` to name the app, and `AtClientParticulars` is exported.
- fix: under a `remoteOnly` `AtClientPreference.remoteLocalPref`, a get, put,
  putMeta or delete whose request options leave `useRemoteAtServer` unset
  goes to the atServer; an explicit true or false is still enforced. A
  `remoteOnly` app that passed options to keep a write local should set
  `useRemoteAtServer = false` explicitly. A delete or putMeta of a `local:`
  key stays on the device.
- fix: `putMeta` sends `noCommit` to the atServer, and throws an
  `IllegalArgumentException` without writing anything when `noCommit` is set
  but the call is not routed to the atServer, as `put` and `delete` do.
- feat: `AtClientPreference.notificationReplay` chooses where the monitor replays from — connect, resume, window (default 1h) or full; `fetchOfflineNotifications` is deprecated.
- feat: `collection`/`subCollection` take an optional `writeTypeTag` for new
  items without a factory; `AtClient` implementers must add it. `AtCollection`
  gains no public member.
- fix: `collection` throws `ArgumentError` when a namespace already open on
  the client, under any `eventSource`, would stamp a new `T` with another tag
  than the open asks for (its `typeTag`, else the factory tag registered for
  `T`, else its `writeTypeTag`, else `n/a`), instead of silently returning the
  collection built with the first one. A refused open caches nothing. The
  check holds on one client only, not across clients, sessions or devices,
  and sub-collections, which are not cached, are not checked. `AtClient`
  implementers must refuse the same way.
- fix: `collection` folds the namespace to lower case, as atProtocol keys
  are, so `Todos.wavi` and `todos.wavi` hand back the same collection, whose
  `namespace` is `todos.wavi`.
- fix: `AtCollection` folds an item id to lower case wherever it takes one,
  and refuses, with an `ArgumentError` before any read or write, an id that is
  empty or contains `.`, `:`, `@`, whitespace or a control character;
  `create`, `upsert` and `draft` also refuse an id that starts with `_`. A new
  item's id must be 1 to 64 characters of a-z, 0-9, `-` and `_`, starting with
  a letter or digit. An item already stored under an id the check accepts
  keeps its id. `subCollection` folds a `subName` to lower case, and refuses
  one that is empty, contains `.`, `:`, `@`, whitespace or a control
  character, or holds a character a key's name cannot. An event whose item id,
  ancestor id or `subName` the check refuses is not emitted, and a warning
  names the id and its owner; `getItems` and `getItemsAsStream` leave out an
  item stored under such an id, with the same warning. `AtCollection` matches
  a namespace or `subName` literally when it lists keys.
  `upsert` looks up the metadata of an id that breaks the new-id rule, in local
  storage and then on the atServer, without decrypting; an item either holds
  counts as stored, and when the atServer lookup fails for any reason but the
  item's absence or the client being stopped, the refusal stands and says so. A
  client whose `remoteLocalPref` is `remoteOnly` asks the atServer alone, so an
  item only local storage holds does not count.
- feat: `AtClient.getMeta` reads a key's metadata without its value, so it no
  longer decrypts and answers for a record this client cannot open; it takes
  `getRequestOptions`, as `get` does, to choose between local storage and the
  atServer. `AtClient` implementers must add the parameter. It returns null for
  a record that is held but not visible now, no longer rewrites the metadata of
  the key it is given, and reports `isCached` from the key asked for, not from
  whether the atServer served it from its cache.
- feat: every envelope at_client signs names its signer's Atsign, as `iss`
  in its protected header. at_client's own verifiers, including
  `verifyEnvelopeSignature`, refuse an envelope naming an Atsign other than
  the one it is verified for, and accept one naming none, as at_client 4.0.0
  signed them, until a later release re-signs what an enrollment publishes.
  at_client 4.0.0 verifies the new envelopes unchanged.
- feat: experimental `verifySignedEnvelope` checks an application envelope
  against an `_apsk` value the caller supplies as a `PublishedApsk`, with no
  `AtClient`, network or clock, and returns `EnvelopeVerified`, naming the
  key, algorithm and key status that verified, or `EnvelopeRefused` with the
  reason. It refuses an envelope naming another Atsign, and one naming no
  enrollment or another. One naming no Atsign, as at_client 4.0.0 signed
  them, verifies with `issuerConfirmed` false, and `minimumAlgorithm` refuses
  one signed only under a weaker algorithm. `SignedEnvelope.parse` refuses
  envelope text over a length in UTF-8 bytes the caller names before
  decoding it. Every name these take reaches a program through
  `at_client.dart`, and so through at_client_cli and at_client_flutter.
- feat: experimental `selectEnvelopeKey` makes every check
  `verifySignedEnvelope` makes except the signature, without the payload,
  and returns the key and status it would use; `fetchPublishedApsk` returns
  an enrollment's `_apsk` as a `PublishedApsk`; and
  `package:at_client/testing.dart` offers `TestEnvelopeSigner`, which signs
  offline and gives the `PublishedApsk` that verifies it.
- fix: an `_apsk` value that cannot be read is refused with
  `AtSigningVerificationException` on every verification path, rather than
  escaping as a `FormatException`, so a key package whose enrollment's
  `_apsk` cannot be read is reported rejected.
- fix: every verification path refuses an `_apsk` RSA key whose public
  exponent is not a positive odd number above 2^16 and below 2^256, and
  `SignedEnvelope.fromJson` refuses a protected header whose `alg`, `typ`,
  `kid`, `iss` or `enid` is not a string, or whose `v` is not an integer.
- fix: an `_apsk`, signing-root or key package entry whose `status` is not a
  string is skipped, as one whose other fields are of the wrong kind is.
- fix: a refusal that quotes an envelope's enrollment id or namespace, a
  record's key id or Atsign, or the `_apsk` value `verifyEnvelopeSignature`
  fetched shows it escaped and cut to 80 characters.
- chore: requires at_auth 4.1.0-rc.1, at_chops 3.8.0-rc.1, at_lookup
  4.1.0-rc.1 and at_commons 5.26.0.
- fix: each listener on a notification subscription is released when it
  cancels.
- fix: a change one subscriber makes to a notification, its metadata
  included, is no longer seen by another subscriber.
- fix: notifications waiting for their key are no longer dropped sooner
  because several listeners want them, and one given up because its
  listener cancelled is reported on `droppedEvents`.
- fix: `Enrollments.requests` reports only notifications from the client's
  own atSign.
- fix: the legacy encryption and decryption paths name the underlying
  error's type in their `AtEncryptionException` and `AtDecryptionException`
  rather than quoting its text.
- feat: notifications are delivered once per (from, id) compound key, even
  after a reconnect (latest 1024 ids capped per millisecond watermark).
  Conflicting duplicate IDs trigger warnings and are reported on
  `droppedEvents`.
- fix: `Atsign.activate` and `pqNativeOnboard` throw before sending anything
  when the AtKeys store holds keys they cannot read, or its keyfile cannot be
  written; the exception names the store.
- feat: `AtKeysUnusableException` and `AtKeysUnusableCause` are exported.
- fix: `Atsign.open` throws `AtKeysUnusableException` before connecting, on
  every device, for keys it cannot use: absent, unreadable, holding no
  keypair it can sign with, or for another Atsign. `AtNoCredentialException`
  and `AtEnrollmentPendingException` are `AtKeysUnusableException`s too.
- fix: `Atsign.resumeEnrollment` throws `AtKeysUnusableException`, as
  `Atsign.open` does, for keys it cannot read or that record another Atsign.
- feat: `AtNoCredentialException` and `AtEnrollmentPendingException` say
  which AtKeys store they came from in `source` when `Atsign.open` throws
  them.
- fix: `Atsign.enroll` refusing an AtKeys store that holds live keys starts
  by saying to give the new enrollment an AtKeys store of its own, so a
  dialog that clips the message still shows it.
- feat: `Atsign.activate` takes an optional `apkamKeyPair`, enrolled by the
  first activation in place of a minted one; a pair that does not sign under
  the activation's algorithm is refused with `AtSigningException` before
  anything is enrolled. Requires at_auth 4.1.0-rc.1.
- feat: `client.connection` reads refused, with its cause, while the atServer
  refuses the notification connection, and the connection keeps retrying,
  waiting up to 5 minutes between attempts. Any other answer that doesn't let
  the client in, such as AT0011, waits the same way and leaves
  `client.connection` as it was.

## 4.0.0

- feat: the first release with post-quantum cryptography, chosen by
  `AtClientPreference.posture` (`PqPosture.pqReady` or `pqActive`):
  ML-DSA-65 signing, X-Wing and ML-KEM-1024 key establishment,
  per-namespace keys, a signing root, secret conveyance between an atSign's
  enrollments, and key rotation. The default posture is still
  `PqPosture.legacy`, which runs none of it unless a keyfile's own
  post-quantum key material raises the client to its floor.
- feat: a client never runs below its posture floor: a keyfile holding a
  namespace key's private sets `pqReady`, and an ML-DSA-65 data signing key
  sets `pqActive`; a client configured lower logs a warning and is raised to
  the floor, on its own copy of the preference, which `getPreferences()` and
  `setPreferences()` reach. A raised client seeds no namespace keys and mints
  no signing root that its configured posture would not.
- feat: `NotificationService.droppedEvents` reports each notification a
  client gives up on, such as one it cannot decrypt, with the reason it
  logs at warning. A client whose posture reads no post-quantum data says
  so when it drops one sealed post-quantum, that it is lost, and to
  configure `pqReady` or above for later ones.
- feat: `sealToNamespace` with no `cryptoProviderId` seals with the
  namespace-key provider, so a `pqReady` program no longer names it; a
  client whose config lacks it, as at `PqPosture.legacy`, is refused with
  an error naming its posture or config.
- feat: when `create`'s own copy is written and a recipient's is not, its
  `CollectionOpException<T>` carries the item written as `item`, so the
  share is retried with `updateSharedWith(e.item!, ...)` rather than a
  second `create`.
- fix: a collection item keeps its own copy of the recipient set it is given,
  so a share that fails leaves the app's set as it was, and
  `updateSharedWith(item, item.sharedWith)` no longer empties the item's set.
- feat: `Atsign.open` refuses keys a denial, a cancel or an expiry left
  with no credential at once, with `AtNoCredentialException` saying to
  enroll again, rather than failing a minute later as unreachable.
- feat: a second process opening a Hive store another process holds is
  refused with `AtStorageInUseException` naming the store's location,
  rather than with Hive's raw lock failure.
- fix: a collection record this device cannot read yet fails `getItems()`
  with a `CItemReadException` naming the record and the error its read
  failed with, rather than a string; `getItemsAsStream()` with an `onError`
  handler lists the rest.
- note: an envelope's signature is verified with the strongest algorithm the
  envelope and its signer's `_apsk` both carry, against the key the signature
  names, and a key the `_apsk` lists as `retired` still verifies, so what an
  enrollment signed before a rotation stays valid. A later release re-signs
  what an enrollment publishes under its active key, and then withdraws the
  retired one.
- fix: a client whose data signing set names only algorithms weaker than a
  client data signing key its enrollment holds keeps signing with that key
  and mints no weaker one, so its keyfile and `_apsk` stay as they were.
- feat: a namespace key's private is conveyed, before the key is published,
  to every enrollment listed for its namespace that has a key package. An
  enrollment the conveyance misses first looks for an envelope addressed to
  it, then asks the others.
- fix: a device that re-enrolled itself after a namespace key was rotated
  reads what its atSign wrote before the rotation, once an enrollment still
  holding the older key is online to answer its ask.
- feat: `PendingEnrollment.cancel()` ends the wait `client` or
  `awaitApproval` is in, which throws `AtEnrollmentCancelledException` once
  the enrollment's pending keys are removed; `cancel()` throws when the key
  store cannot remove them, and a later call tries again. The request stays on the atServer until the
  atSign's manager decides it. A cancelled request cannot be resumed, even
  from the copy a file store keeps beside its keyfile; enroll again.
- feat: `PendingEnrollment.stop()` ends the wait and keeps the request, which
  `Atsign.resumeEnrollment` picks up again, with no app or device when the
  store holds one pending enrollment. A request that expires has its pending
  keys removed, as a denied one does, and `PendingEnrollment.approved` says
  whether an approval reached the key store before a stop or cancel. Once
  `stop()` or `cancel()` returns, the atSign can be opened again at once on
  an approval that landed just before.
- fix: a write that needs a fresh content key no longer waits for the
  client's cleanup of unused ones, which held it up while the atServer was
  slow or unreachable.
- feat: `PqPosture.copyWith` builds a posture from a named stage, changing
  only the axes given: `PqPosture.pqActive.copyWith(disallowLegacyEncryption:
  false)` writes post-quantum and still allows legacy encryption.
- feat: `AtKeysFormatException` comes through at_client, so an app tells a
  keyfile that is not a JSON object by its `reason` and `position` without
  importing at_auth.
- docs: [Upgrading to at_client 4.0](https://github.com/atsign-foundation/at_client_sdk/blob/trunk/docs/upgrade-to-4.md) takes an app from at_client 3 to 4.
- breaking: `LocalSecondary.atChopsKeys` is removed; a client signs with the
  keys it is given.
- breaking: `AtClient.notify`, `notifyChange`, `notifyAll` and
  `startMonitor` are removed; send through `notificationService`, one
  `notify` per recipient. `startCompactionJob` and `stopCompactionJob`, which
  did nothing, are removed too.
- breaking: `NotificationParams.forText` and `NotificationParams.messageType`
  are removed: every notification is a key notification, the kind atServers
  accept.
- breaking: `NotificationService.send` requires `idAndNamespace`; its
  `namespace:` spelling is removed.
- breaking: `AtClientManager.syncService` and `notificationService` are
  removed; use the client's own, `client.syncService` and
  `client.notificationService`.
- breaking: `SyncService.sync` takes no `onDone`, and `setOnDone` is removed;
  a `SyncProgressListener` hears how each sync went.
- breaking: `SyncService.sync` takes no `onError`, and `SyncRequest` has no
  `onError`; a `SyncProgressListener` hears each sync that fails.
- fix: a `sync()` called while a sync is running runs once that one ends, so
  a write made meanwhile no longer waits for the next periodic sync.
- breaking: `AtServiceFactory.atClient` is removed, and the factory's
  `notificationService` and `syncService` take only the client.
  `AtClientImpl.create` and `SyncServiceImpl.create` take no
  `atClientManager`.
- breaking: `AtClientPreference.syncStrategy` and `SyncStrategy`, which
  nothing read, are removed.
- breaking: `AtClientManager.secondaryAddressFinder` and
  `setSecondaryAddressFinder` are removed; a client asks only the
  `secondaryAddressFinder` it is built with.
- breaking: `Atsign.enroll` refuses an `rsa2048` request under the pq key
  exchange before sending it, and a `PqPosture` refuses `rsa2048`
  authentication with the pq key exchange, or seeding namespace keys without
  it. Each refusal names both settings.
- fix: a collection's items are the records its atSign writes and the shares
  addressed to it; a public record in its namespace is never one.
- fix: a collection item whose own copy cannot be written is not shared
  either, so no recipient holds an item its owner cannot list; the
  `CollectionOpException` lists each recipient's copy as `OpNotAttempted`.
- fix: at `pqActive`, a collection in a dotted namespace such as
  `todos.demos` writes and shares its records.
- feat: at `pqActive`, a write to the client's own atSign made right after it
  opens waits up to 30 seconds for the client to publish its namespace key,
  instead of failing.
- feat: a write made while the client's start-up is yet to ask, or is
  asking, the atSign's other enrollments for its namespace key's private
  waits up to 30 seconds in all for the answer, instead of failing at once.
- feat: at `pqActive`, a share is sealed to the most specific namespace key
  the recipient advertises for the key's whole name, and no longer waits for
  the writer's start-up.
- feat: `PutRequestOptions.sealToNamespace`, and `sealToNamespace` on
  `NotificationParams.forUpdate`, `NotificationService.send` and
  `AtClientBindings.notify`, seal a share to the recipient's key in one
  namespace only; `CryptoRuntime.canSealTo` says whether the recipient
  advertises one there, and answers false, with a warning, when it cannot
  tell.
- fix: a write or read no longer fails while the namespace private conveyed
  to the client is already waiting on the atServer. When none has been
  conveyed yet, the error says so.
- fix: a client that holds a namespace key goes on writing in that namespace
  after a restart with no atServer, once it has verified the key online. A
  write that cannot go ahead offline names the namespace key it lacks.
- fix: a read that lacks a namespace key's private goes to the atServer only
  for a key this atSign has published, with one request for it at a time,
  and not at all under `PqStartupGates.inert()` or with `askOnReadMiss` off.
- fix: `ensureReachable` no longer answers `failed` for a namespace whose key
  it has just published, when a revocation lands during the mint.
- feat: namespace-key rotation follows the atServer's `lastKeyHolderRevokedAt`
  where it answers one, so a revocation of an enrollment that never held a key
  package no longer triggers a rotation.
- fix: `EnrollmentDirectory.lastRevokedAt` throws `AtValueException` for an
  `enroll:infons` answer that names no revocation moment, rather than reading
  it as no revocation.
- feat: an enrollment with a key package holds a namespace key from the
  moment it is published. Only such a client mints one; on the atSign's own
  credential, `ensureReachable` answers `AtReachability.noKeyPackage`.
- fix: an enrollment created under the legacy key exchange can open what its
  other enrollments convey to it, without waiting for a restart.
- fix: when no namespace key is published, a client retires any it holds and
  mints and publishes a fresh one.
- fix: two processes of one enrollment no longer both mint a namespace key. A
  process restarted after stopping mid-mint waits until the mint lock expires.
- fix: the record `tryAcquireServerMutex` writes holds the enrollment id
  followed by a nonce drawn once per isolate.
- fix: a read refuses a record whose metadata names a namespace or key id
  that no atKey can carry.
- fix: a namespace key's private that arrives before its generation is
  published is kept only if it is that generation's.
- fix: a client replaces its own atSign's nskey advertisement only when that
  advertisement does not verify or its signer has no `_apsk`. One it cannot
  fetch, or one that verifies but offers no key it can use, is left in place,
  and the error is thrown.
- fix: `getApkamPublicKey`, and so verifying a signature, refuses a signer
  that is not an enrollment id with `AtSigningVerificationException`, and an
  envelope sent through a namespace no atKey can carry is not delivered. A
  secret request whose `requestId` is not an id is answered as an unsolicited
  delivery.
- breaking: `AtClient.telemetry` is removed, with
  `AtClientTelemetryService`, `AtClientTelemetryConsumer` and
  `SyncTelemetryEvent`.
- breaking: `AtClientUtil.findSecondary` is removed. Use
  `RemoteSecondary.findSecondaryUrl`.
- breaking: `Atsign.authenticatesAs` no longer takes `atLookUp`; it takes
  a required `lookUps` and `secondaryAddressFinder`, which choose how it
  connects.
- breaking: `AtClient.atChops` and `RemoteSecondary.atChops` are removed, with
  the `atChops` parameter of `AtClientImpl.create`. Hand a client its keys as
  an `AtKeysIo`.
- fix: after a denial, a keyfile's flat APKAM symmetric key is cleared only
  when its flat enrollment id names the denied enrollment; a keyfile whose
  flat id names another enrollment keeps both.
- breaking: `ApkamSigning.publicSigningKey` and `privateSigningKey` are
  removed; sign with `signingKeys`.
- breaking: `Query.fetch` is removed; use `get()`.
- breaking: `LocalSecondary.getPrivateKey` and `getPublicKey` are removed;
  use `getPkamPrivateKey` and `getPkamPublicKey`.
- breaking: `EncryptionUtil.decryptKey` is removed; decrypt with at_chops'
  `RsaEncryptionAlgo`.
- breaking: `AtClient.stream` and `sendStreamAck` are removed, as are
  `EncryptionService.encryptStream`, `decryptStream` and
  `getSharedKeyForDecryption`: atServers refuse the `stream:` command from
  3.12.0. Encrypt for another atSign with `put` or `notify`.
- breaking: `AtClient.persistenceBundle` is removed; read the keystore from
  the `AtClientStorage` the client was given.
- breaking: the legacy collection API (`AtCollectionModel`,
  `AtJsonCollectionModel` and their factories) is removed; use
  `AtClient.collection`.
- breaking: the `isDedicated` parameter of `put`, `get`, `delete`, `notify`,
  `getMeta` and `notifyList` is removed; it was ignored.
- breaking: the `sync` parameter of `executeVerb` and
  `RemoteSecondary.executeAndParse` is removed; it was ignored.
- breaking: `RemoteSecondary.isAvailable` is removed; at_lookup's
  `checkAtSignServer` says whether an atSign's atServer is reachable.
- breaking: `RemoteSecondary.authenticateCram` is removed; `Atsign.activate`
  takes the CRAM secret.
- breaking: `AtClientPreference.atProtocolEmitted` is removed; it was ignored.
- breaking: the file-transfer API is removed: `uploadFile`, `downloadFile`,
  `reuploadFiles`, `shareFiles`, `FileTransferObject`, `FileStatus`,
  `EncryptionService.encryptFileInChunks` and `decryptFileInChunks`, and
  `AtClientPreference.downloadPath`. File transfer belongs in the app.
- breaking: `ConnectivityListener` is removed; use a connectivity package of
  the app's choice.
- breaking: `RemoteSecondary.addStreamData` is removed.
- breaking: `AtClientPreference`'s `commitLogPath`, `keyStoreSecret` and
  `outboundConnectionTimeout` are removed; nothing read them.
- breaking: `AtClientPreference`'s `decryptPackets`, `tlsKeysSavePath` and
  `pathToCerts` are removed; set them on the `SecureSocketConfig` of the
  `lookUps` you pass, `secureSocketLookUps(config: ...)`.
- breaking: `AtClientPreference.enforceNamespace` is removed: every key but a
  `local:` one needs a namespace.
- breaking: `EncryptionUtil` is no longer exported; use at_chops'
  `AESEncryptionAlgo` and `RsaEncryptionAlgo`.
- breaking: `AtClientManager.setCurrentAtSign` and `fromAuthSession` are
  removed: open a client with `Atsign(atSign).open(...)` and make it current
  with `AtClientManager.getInstance().use(client)`, which does not stop the
  previous one.
- breaking: `AtClientImpl.holdsClientFor` is removed.
- breaking: every call that builds a client (`Atsign.open` and `activate`,
  `PendingEnrollment.client`, `buildAtClient`, `selfRetrofit`,
  `pqNativeOnboard`, `AtClientImpl.create`) takes a required `storage`.
  at_client no longer opens a store under `hiveStoragePath`: to keep using
  that store, pass `HiveAtClientStorage(atSign: ..., storagePath: <that
  path>, closedByClient: true)`.
- breaking: `AtClientImpl.create`'s `localSecondaryKeyStore` is removed; pass
  a `storage`.
- breaking: `LocalSecondary` takes a required `syncQueue`, the one the
  client's storage holds.
- breaking: `AtClientImpl.create` and `buildAtClient` take a required
  `atKeysIo`, and a client no longer signs with a PKAM key its local store
  holds: pass the atSign's keyfile, such as `FileAtKeysIo()`.
- fix: `AtClientImpl.create` throws a `StateError` for a client of the same
  atSign and enrollment whose `stop()` is still running, rather than
  restarting it.
- fix: a stopped client's `collection()` and service getters throw
  `StoppedException`, like its other calls.
- breaking: `AtClientImpl.create` keeps one client per atSign and enrollment
  rather than one per atSign. A caller naming no enrollment, whose keys name
  none, gets the client for the primary enrollment; `exactEnrollment:
  false` hands it the one enrolled client already cached instead.
- fix: `AtClientImpl.setPreferences` throws the `ArgumentError` for a
  preference naming different rollout axes at the call, rather than as an
  unhandled asynchronous error.
- breaking: `AtReachability.noKeySource` is removed, since every client has a
  key source.
- breaking: `FileAtKeysIo`, `secureSocketLookUps` and
  `CacheableSecondaryAddressFinder` come from the new `at_client_io.dart`;
  `at_client.dart` no longer exports them, and builds for the web.
- breaking: every call that builds a client, `enroll` and `resumeEnrollment`
  take a required `lookUps` and `secondaryAddressFinder`, as do `authenticatesAs` and `retrofitIdentity`,
  and `RemoteSecondary` a required `lookUps`. `secureSocketLookUps()` and
  `CacheableSecondaryAddressFinder(preference.rootDomain, preference.rootPort)`
  connect as at_client 3 did.
- feat: `InMemoryAtClientStorage` is pure Dart and needs no native library. A
  SQLite database held in memory is still
  `SqliteAtClientStorage(..., dbPath: SqliteAtClientStorage.inMemoryPath)`.
- chore: `AtClientPreference.hiveStoragePath` is read by nothing in
  at_client, and goes in 5.0.0.
- build: at_client no longer depends on archive, http,
  internet_connection_checker or async.
- fix: only a missing keyfile counts as holding no keys.
  `ApkamSigning.signingKeys` throws `AtKeyNotFoundException` when there is no
  key to sign with, and a keyfile that cannot be read throws its read's error,
  so no signing key or key package is published from it. An `_apsk` that names
  no active signing key is not published.
- breaking: `AtClientPreference.isLocalStoreRequired`, `privateKey`,
  `useAtChops`, `signingAlgoType` and `hashingAlgoType` are removed. A client
  is given its storage, and signs with the keys in its `AtKeysIo`, which name
  the algorithm.
- breaking: `at_client.dart` no longer exports `LocalSecondary` or
  `RemoteSecondary`, which an app should not need; `getLocalSecondary()`
  and `getRemoteSecondary()` remain, not for application use.
- breaking: `AtClientPreference.syncIntervalMins` is removed; it set nothing,
  and sync's fallback timer runs every 30 seconds.
- breaking: `RemoteSecondary`'s `signingAlgoType` parameter and
  `PutRequestOptions.storeSharedKeyEncryptedMetadata`, which had no effect,
  are removed.
- feat: an approval by an enrollment that holds the atSign's signing root, or
  a key anchored to it, anchors the enrollment it approves at once, and adding
  or retiring a key no longer undoes that. It needs an atServer with
  `enroll:link`; without one nothing is anchored, and everything else works as
  before.
- feat: `client.enrollments.anchoring` says whether an enrollment's keys are
  anchored to the atSign's signing root, and names a key that is not.
- feat: at a post-quantum posture, a fully privileged client whose atSign
  publishes no signing root mints one when it starts.
- feat: `Enrollment` carries the enrollment's authentication public key, as
  `apkamPublicKey`.
- feat: a denied enrollment is refused with the new cause
  `AtConnectionCause.enrollmentDenied`, and `enrollmentNotApproved` means one
  not yet approved. `AtCredentialRefusedException` says which.
- breaking: `PqStartupGates.publishChainLink` is removed,
  `PqStartupGates.publishRootLink` is renamed `anchorOwnKeys`, and
  `PqSigningChain`'s methods are replaced.
- fix: `selfRetrofit` closes the `atLookUp` it is given once the
  retrofit is submitted, so the client it returns logs in as the new
  enrollment. A command needing authentication on that lookup in between
  fails rather than logging in as the old one.
- fix: `selfRetrofit` given no `atLookUp` submits through the
  `secondaryAddressFinder` it is given, as the client it opens does.
- fix: `AtRpc` and `AtRpcClient` log request and response payloads at finest
  only; at INFO and in their warnings a request is named by its id, and a
  response by its type and request id.
- fix: on the first start after `keyEstablishmentAlgorithms` stops naming an
  algorithm, the client treats that algorithm's key as retired at once, not
  from its next start. `AtClientSecretSharing.heldStatuses` gives the status
  of each key it holds.
- fix: an app enrolled with a dotted namespace, such as the todos
  example's `todos.demos`, reads, writes and syncs its own records on the
  device rather than being refused for insufficient privilege. As on the
  atServer, a grant naming a namespace wins over `*`, a public key is
  readable whatever the grant, no `__manage` key is reachable, and every
  enrollment reads `__atserver` and reads and writes its own
  per-enrollment records.
- fix: an enrollment granted read-only access to a namespace stores the
  records sync brings it, rather than refusing them. Its own writes there
  are still refused.
- fix: sync acts only on the atServer's stats notification for the client's
  own atSign.
- fix: sync stops retrying a queued write the atServer refuses for good
  (unauthorized, an immutable record, an invalid key, an illegal argument,
  invalid syntax, or a code at_commons does not list), so the writes behind
  it still reach the atServer. It logs the write at severe, and the device
  keeps its own copy. Because a code at_commons does not list counts as a
  refusal for good, a write refused with a code that a newer atServer adds
  is dropped too, rather than held.
- note: a write the atServer refuses with any other code stays queued,
  logged at warning, and is sent again with each batch. Held writes that
  fill a batch at the head of the queue hold up every write behind them,
  and a queued write this device cannot read back stops each round before
  anything is pushed.
- build: requires `at_commons` ^5.23.0, the first to carry `enroll:link`.
- build: requires `at_auth` ^4.0.0.
- build: requires `at_lookup` ^4.0.0.
- build: requires `at_persistence_secondary_server` ^5.4.0.
- chore: constructing `InMemoryAtKeysIo`, which at_client re-exports, outside
  a test draws an analyzer warning: the store a client runs on must be durable,
  since a client may file the atSign's signing root into it.

## 3.15.0-rc8

- feat: `Enrollment` reports the key expiry a request asked for, as
  `apkamKeysExpiryDuration` (zero or less for none, null when the atServer
  does not say), and when its record expires, as `expiresAt`.
- feat: `client.enrollments.approve` returns the approved enrollment as the
  atServer now holds it, including when it expires.

## 3.15.0-rc7

- feat: `tryAcquireServerMutex` takes a short-lived lock that every client of
  the atSign shares, held on the atServer for at most 15 minutes; before
  c3.16.2 and p3.16.5 an expired lock blocks until the atServer's expiry sweep,
  up to about ten and a half minutes. It needs an atServer from p3.13.0, and
  from c3.16.3 and p3.16.5 the lock records no commit.
- fix: `AtRpc`'s request mutex records no commit on an atServer from c3.16.3
  or p3.16.5, so it no longer leaves an entry behind for every client of the
  atSign to sync. It now needs an atServer from p3.13.0: on an older one, a
  responder with `enableRequestMutex` handles no requests.
- fix: `PublishedNskeyKeyRing` and `PqSigningRoot` refuse a `lockTtl` over 15
  minutes when built.
- feat: each storage backend has its own import: `HiveAtClientStorage` comes
  from `package:at_client/hive.dart` and `InMemoryAtClientStorage` from
  `package:at_client/memory.dart`, no longer from `at_client.dart` and
  `sqlite.dart`.
- fix: a client with `isLocalStoreRequired` false and no storage is refused,
  as the flag's deprecation says; pass one such as `InMemoryAtClientStorage`.
  Storage an app passes is now always used.
- fix: a client built on the deprecated `localSecondaryKeyStore` with no
  `hiveStoragePath` is refused; set the path, or pass a storage. With the path
  set it is built whatever `isLocalStoreRequired` says.
- fix: a client passed neither storage nor `hiveStoragePath` is refused with
  the same `ArgumentError` as the other cases.
- fix: `AtClientManager.setCurrentAtSign` refuses a client it could not build
  for want of storage before it stops the current one, which stays current.
- fix: a storage, or a sync queue under one `hiveStoragePath`, is held by one
  client at a time: a second client asking for it meanwhile is refused with a
  `StateError` instead of sharing it, which could hang an open or close the
  other client's queue.
- fix: `Atsign.activate` and `PendingEnrollment.client` refuse a client that
  would have no local storage before the CRAM secret is spent or the approval
  is waited for.
- fix: a stopped client built on the deprecated `localSecondaryKeyStore`
  closes the sync queue it opened.
- fix: a Hive store whose sync queue fails to open closes the keystore it had
  opened, so a retry opens cleanly.
- deprecated, to be removed in 4.0: `AtClientImpl.create`'s
  `localSecondaryKeyStore` and `AtClient.persistenceBundle`; pass storage
  instead.
- deprecated, to be removed in 4.0: `AtClientPreference.keyStoreSecret`, which
  nothing reads.
- fix: local storage the client cannot open, such as a file it may not read,
  fails with an exception the app can catch, and no longer also ends a
  command-line program with an unhandled error.
- fix: a secret shared between an atSign's own clients is filed under the
  namespace it was sent through, and credited to the client that sent it.
- fix: each post-quantum value is encrypted under a key of its own, so a
  content key can encrypt any number of values.
- fix: a client writes post-quantum data in its own namespace once it holds
  that namespace's private key; until the key arrives the write throws
  `NskeyPrivateNotHeldException`.
- fix: once an atSign's namespace key rotates, including after a revocation,
  each content key its clients share with other atSigns is replaced by a fresh
  one sealed to the new key, on the client's first write after it holds that
  key.
- fix: revoking an enrollment rotates the namespace key of every namespace its
  grants cover, including one nested under a granted namespace, such as
  `chat.app` under `app`.
- feat: by default a content key is replaced once it is a year old (it was a
  week), and a namespace key once it was minted a year ago (it was never).
  `rotateCkAfterOneWeek` and `neverRotateNskey` remain for an app that wants
  the old behaviour.
- feat: on macOS and Linux, where OpenSSL 3 is installed, post-quantum
  encryption uses it, and key exchange (which needs OpenSSL 3.5 or later) gets
  several times faster. Elsewhere it stays pure Dart.
- fix: two subscriptions with the same regex but different `shouldDecrypt`
  each receive notifications as they asked; the second no longer shares the
  first one's stream and setting.
- fix: `AtRpc` answers a request whose value it cannot parse with a NACK under
  the request's id, and keeps serving; an error from a request or response
  handler is logged and the listener carries on.
- fix: `get` decrypts data that at_client 3.0.10 to 3.2.1 wrote, which from
  3.13.0 came back still encrypted.
- fix: a `get`, `put` or notification whose shared key does not unwrap
  under this atSign's key throws an `AtException`, as other decryption
  failures do, not an `ArgumentError`.
- build: requires `at_chops` ^3.7.0.

## 3.15.0-rc6

- fix: an enrollment sent an ML-KEM-1024 namespace key can read that
  namespace, including one it received under an earlier 3.15.0 prerelease,
  and a namespace key that doesn't match what its atSign publishes for that
  key is refused.
- fix: a link vouching for an enrollment's signing key is published as soon
  as it arrives, and one that can't be published yet is tried again at the
  next start.
- fix: two operations that need the client's keys at the same moment, such as
  two notifications to the client's own atSign, no longer fail with "Self
  encryption key is not set for current atSign".

## 3.15.0-rc5

- feat: `AtSignServerCheck`, `AtSignServerState`, `checkAtSignServer` and
  `AtSignLogger` come through `package:at_client/at_client.dart`, so an app no
  longer needs at_lookup or at_utils for them.

## 3.15.0-rc4

- fix: after an upgrade from 3.14.0, sync no longer stops for good, a restart
  no longer skips the notifications sent while the client was not running, and
  a `local:` record put back through the `AtKey` that read it can still be
  read. A device a 3.15.0 prerelease left in that state recovers, except for an
  app's own `local:` value shaped like ciphertext (base64 of a multiple of 16
  bytes), which the app has to write again.
- fix: after an upgrade from 3.14.0, writes not yet synced reach the atServer
  once the app opens a store in the directory their queue was left in: as it
  switches back to the other atSign when atSigns have separate directories,
  or at once when the app had called `Hive.init` itself.
- fix: after an upgrade from 3.14.0, `Atsign.open` refused by the atServer on
  a device that has synced returns a client in the refused state rather than
  throwing.
- fix: a client built with an `AtChops` and no key source, as
  at_onboarding_cli 1.x builds one, uses the keys that `AtChops` holds again.
- fix: an enrolled client starting offline with no grants in its keyfile
  authorises from the grants at_onboarding_cli 1.x stored, as 3.14.0 did,
  rather than refusing the write.
- fix: writing a record again while its previous value is being pushed no
  longer logs a warning.
- note: a write that had not synced when an app moves from at_client 3.11 or
  earlier is not pushed, and has to be written again.
- fix: `readBy` and `wasMarkedReadByMe` count a read receipt this client sent
  before a restart, so `markReadByMe` no longer sends it a second time.
- fix: a content key that has been replaced is kept for 8 days
  (`CryptoConfig.supersededCkGrace`) before it is cleaned up, so a recipient
  can still open a notification sent under it just before the rotation.
- feat: a notification can be ephemeral (`NotificationParams.forUpdate(...,
  ephemeral: true)`, `send(..., ephemeral: true)`): an atServer that supports
  it delivers it without storing it, for at most 2 minutes. It cannot carry a
  `ttr` or be cached at the recipient.
- feat: where the atServer supports it, a notification carries its exact
  expiry rather than a relative `ttln`, so it no longer drifts at each hop.
- build: requires `at_commons` ^5.19.0.
- build: requires `at_auth` ^4.0.0-rc4: `PendingEnrollment.awaitApproval` on
  an expired or unknown enrollment fails at once, with the atServer's reason.
- feat: `ensureReachable`'s result says whether this client can open what
  peers seal to the namespace (`AtReachabilityResult.holdsPrivate`).
- fix: an approver whose client has only just started still hands a new
  enrollment every namespace key it may read, under a `*` grant too.
- fix: a post-quantum enrollment granted only `*` can be approved; it was
  refused for having no namespace to be sent its keys in.
- fix: approving no longer throws when the approver may only read a namespace
  it holds a key for; the new enrollment gets that key from another holder.
- feat: `atClient.schemeOf(key)` tells how a value another atSign shared was
  protected: legacy or post-quantum, and under which KEM.
  `AtNotification.receivedUnder`, passed as the `cryptoProviderId` of
  `NotificationService.send` or `AtClientBindings.notify` (new there), lets an
  app answer in the scheme it was asked in. A class that overrides
  `AtClientBindings.notify` must add the parameter.
- feat: an `AtRpc` request can name its `cryptoProviderId`, and an `AtRpc`
  server answers each request in the scheme it arrived in.
- fix: an `AtRpc` reply to a requester that cannot open a post-quantum answer
  goes out under the server's default scheme, and a reply that could not be
  sent is retried rather than dropped.
- fix: the namespace key a client publishes at start is for the namespace it
  was built with, not one the app switches it to straight afterwards.
- fix: concurrent `AtRpc` requests, from one client or several, no longer
  share a request id, which could drop one or hand a caller another's response.
- fix: an `AtKey` reused for several puts or notifications carries nothing
  over from one to the next.
- fix: a value an app encrypts itself and puts with `shouldEncrypt: false`
  is stored as given and treated as plain: the put drops `isEncrypted`,
  `ivNonce` and the other encryption fields an app sets on the key's metadata.
- fix: a provider id set in a key's `appMetadata` no longer chooses the
  provider for a notification the SDK encrypts; pass `cryptoProviderId`.
- fix: a `noCommit` put that falls back to legacy encryption still asks the
  atServer not to record a commit.

## 3.15.0-rc3

- build: requires `at_auth` ^4.0.0-rc3, which releases a keyfile lock left
  behind by a process that stopped mid-write within 5 seconds.
- build: requires `at_lookup` ^3.7.0-rc3, whose notification connection logs
  `Heartbeat OK: lastReceipt <time>` on each answered heartbeat again.
- fix: `isInSync()` answers true once a client with a sync regex, or on an
  enrollment limited to some namespaces, has pulled everything its filter
  admits, rather than staying false until the next write the filter admits.

## 3.15.0-rc2

- feat (experimental): invitations, including to someone with no atSign yet:
  `AtClientInvitations` in `at_client_mixins.dart`, also as the `Invitations`
  mixin. An invitation is a link plus a separate code and can carry encrypted
  content; the invitee previews and accepts it, and the inviter decides it
  once.
- fix: a post-quantum write that `remoteLocalPref` sends to the atServer now
  sends its content key there too, so the atSign's other clients can read it.
- fix: listing an `AtCollection` that holds an item this atSign shared
  post-quantum no longer fails.
- fix: every enrollment of an atSign reads what its other enrollments shared,
  and a restart no longer writes a new key record for each peer it writes to.
- fix: key records nothing needs any more are deleted, rather than kept for the
  life of the atSign.
- fix: a recipient reads a post-quantum share while the sender's atServer is
  unreachable.
- fix: a namespace key a peer withdraws stops being used at once, and one it
  rotates within 15 minutes, including this atSign's own, rotated on another
  device.
- feat (experimental): a signature from a revoked or deleted enrollment is
  refused with `WithdrawnSigningKeyException`, which says which.
- BREAKING (experimental): `EnvelopeSigning.publicKeyCacheSettings` no longer
  takes `resetOnLookup`; a fetched key is kept for a fixed time.
- fix: application scans and notification subscriptions no longer see the
  SDK's content-key records; a scan with `showHiddenKeys` lists them.
- fix: a read of a record whose name ends in the app's namespace no longer
  reads a different record.
- fix: `ensureReachable` on a client with no `AtKeysIo` no longer publishes a
  key only that process could open. It answers `AtReachability.noKeySource`,
  which an exhaustive `switch` must now handle.

## 3.15.0-rc1

- feat (experimental): post-quantum cryptography, chosen by
  `AtClientPreference.posture` (`PqPosture.legacy`, the default, `pqReady` or
  `pqActive`): ML-DSA-65 signing, ML-KEM and X-Wing key establishment,
  per-namespace keys, a signing root, secret conveyance at enrollment approval,
  and key rotation. The default posture runs none of it. The 3.14.0
  secret-sharing substrate changed shape.
- feat: `Atsign('@alice')` lifecycle verbs: `activate`, `enroll` /
  `resumeEnrollment`, `open` (serves local storage while offline) and
  `authenticatesAs`. `client.enrollments` lists, approves, denies and revokes,
  and issues OTPs and SPPs. `buildAtClient(...)` builds a client, and
  `AtClientManager.getInstance().use(client)` makes it current.
- feat: pluggable local storage: `AtClientStorage`, defaulting to
  `HiveAtClientStorage`, with `SqliteAtClientStorage` and
  `InMemoryAtClientStorage` in `package:at_client/sqlite.dart`.
- feat: `client.connection` reports `online`, `offline` or `refused`;
  `attempt()` and `awaitOnline()` retry. `monitorSilenceTimeout` (default 60s)
  rebuilds a notification connection that has gone quiet.
- fix: `AtClient.stop()` ends everything the client started and releases its
  storage, so the process can exit. A stopped client cannot be restarted.
- fix: `NotificationService.send()` encrypts under the namespace the caller
  named and throws `ArgumentError` for a name with no dot; `namespace` is
  deprecated in favour of `idAndNamespace`.
- fix: sync and notifications. A write racing a sync push is no longer lost, a
  monitor reconnect neither loses nor repeats notifications, the sync push
  keeps `appMetadata` and `immutable`, expired records are reclaimed, and
  `AtCollection` no longer duplicates, misses or deletes live items.
- fix: authenticated connections send `clientConfig` again,
  `AtClientImpl.create` refuses a `storage` its cached client doesn't hold, and
  closing a storage no longer races a concurrent attach.
- deprecated, to be removed in 4.0: `AtClientManager.setCurrentAtSign` and
  `fromAuthSession`; `AtClient.atChops`; `AtClientPreference.decryptPackets`,
  `tlsKeysSavePath`, `pathToCerts`, `hiveStoragePath` and `commitLogPath`.
- build: requires `at_auth` ^4.0.0-rc2, `at_lookup` ^3.7.0-rc2, `at_commons`
  ^5.18.0, `at_chops` ^3.6.0 and `at_persistence_secondary_server` ^5.3.0.

## 3.14.0
- feat (experimental): per-APKAM same-atSign secret-sharing substrate —
  `AtClientSecretSharing` / `PairwiseSecretSharing` (mixins `KeyPackageRegistration`,
  `EnvelopeSigning`), `SecretStore`, `KeyPackage`, `SecretEnvelope`, and the
  `EnrollmentDirectory` seam. Secrets travel in X-Wing-sealed (`pqSeal`),
  APKAM-signed `__ssenv` envelopes addressed by `kpid`; key packages are
  enrollment-internal (conveyed via `enroll:request`, discovered via the gated
  `enroll:listns` verb) and never published. The whole surface is
  `@experimental` — the wire shape is subject to change pending the atServer
  verb work — and requires `at_chops ^3.3.0` (`pqSeal`/`pqOpen`).

## 3.13.0
- feat: add `AtClientPreference.networkTimeout` — when set on the preference used
  to create an `AtClient`, it becomes the process-wide network-timeout default
  (`AtNetworkTimeouts.defaultTimeout`, capped at 60s), bounding every atServer
  connect / atDirectory lookup / operation so a dead network can't hang the SDK.
  Supersedes the misnamed `outboundConnectionTimeout` (a socket idle time).
  Requires `at_commons ^5.13.0` (#1923).
- chore(deps): `at_lookup: ^3.6.0`, `at_auth: ^3.2.0` — the bounded socket
  connects and the deadline-driven `validateAtServer` live in those versions;
  with older ones resolved, `networkTimeout` would set a policy nothing reads.
- refactor: migrate the local keystore to `at_persistence_secondary_server`
  5.0.0 — the client is now commit-log-free. The client no longer maintains a
  local commit log or runs commit-log compaction; sync tracks its progress
  with a persisted pull cursor, and key-expiry processing is driven by the
  keystore's `nextExpiresAt` / `peekNewlyAvailable` surface. Requires
  `at_persistence_secondary_server ^5.0.0`.
- deprecated: `AtClient.startCompactionJob` and `AtClient.stopCompactionJob`
  are retained for source compatibility but are now no-ops (a commit-log-free
  client has no commit log to compact); they will be removed in a future
  major release.
- deprecated: `FileTransferService` and `FileTransferObject` are now marked
  `@Deprecated`. The SDK file-sharing API (`uploadFile` / `downloadFile` /
  `shareFiles` / `reuploadFiles`) has moved to the app layer and will be
  removed, along with the `archive` dependency, in the next major version
  (#1113).
- chore(deps): remove the unused `cron` dependency — it was only used by the
  commit-log compaction that the `at_persistence_secondary_server` 5.0.0
  migration removed, and nothing in the client imports it (#1378). `uuid` is
  already on `^4.0.0`.

## 3.12.0

Several significant enhancements to the API to make it much easier to use.
- feat: New feature - Collections - a clean API for storing, sharing, 
  unsharing and deleting objects in named collections, with sub-collections, 
  event streams, built-in support for read receipts, live queries with 
  incremental delta maintenance, and more. For detail, see the READMEs, 
  dartdocs and examples
- feat: added a new method, `send`, to NotificationService which is much 
  easier to use than the old (still fine to use) `notify` method.
- feat: added `factory AtRpc.server` to make it much simpler to create AtRpc 
  servers. 
- feat: added preference-time crypto provider configuration via
  `AtClientPreference.crypto`, `CryptoConfig`, and
  `CryptoProvider`.
- feat: added `CryptoStorage` to provider context for provider-owned local /
  remote state, plus `CryptoPolicy.onProviderNotFound` for lazy
  provider registration with a single retry.
- fix(AtCollection): notification-path sub-item dispatch now recovers
  ancestor owners directly from the decrypted notification payload
  (which IS the envelope) instead of round-tripping through the local
  keystore. Eliminates a class of null-owner `CSubItemUpdated` events
  that surfaced under `EventSource.notifs` (and `EventSource.both`)
  when the keystore mirror landed under a key shape the readback
  couldn't resolve, or raced ahead of sync writing the bare key.

Major documentation uplift
- docs: Rewrote the main README
- docs: Added many examples in the [example](example/README.md) directory

And some tech debt cleanup
- feat: explicit AtClient lifecycle control — cleanly stop and resume atClients without
  re-initialising storage or keys
- feat: outgoing AtClient's sync and notification services will now be garbage collected
- chore: deprecated `atClientManager` param in the factories of AtClient, NotificationService, and SyncService
- fix: added null guards to AtClient service getters
- perf(SyncServiceImpl): when a `sync:from:` request returns no entries because
  the entire `(lastReceivedServerCommitId, serverCommitId]` range was filtered
  out server-side (apkam namespace scope, syncRegex, or skipDeletesUntil),
  advance the persisted server-commit cursor to the sync-start `serverCommitId`
  snapshot instead of breaking out without advancing. Subsequent sync rounds
  no-op until the server actually advances past it, rather than re-probing
  the same filtered range every round.
- perf(SyncServiceImpl): round 1 of fsync - push to server based on a simple 
  queue mechanism. Also fixed a bunch of related bugs. Note that a follow-up 
  PR will fully remove the use of the "Commit Log" part of the 
  at_persistence package on the client side; commit log was never the 
  appropriate vehicle mechanism to support client-side sync push

## 3.11.0     

- chore(deps): at_auth ^3.0.0
- chore(deps): at_chops ^3.0.0

## 3.10.0

- build(deps): Updated archive dependency to ^4.0.7
- feat: Add RemoteLocalPref enum and AtClientPreference.remoteLocalPref field
  to enable apps to easily default to using the remote atServer
- fix: ensure AtRpcResp and AtRpcReq `.toString()` methods are JSON serialized
  strings
- feat: use responseJson variable so that log is consistent
- fix: fixed rare race condition caused by the handling of legacy shared 
  symmetric keys
- feat: improved resilience of the notifications monitor to weird network 
  conditions

## 3.9.2

- fix: AtRpc - prevent NACK/ACK race when handling request mutex acquisition

## 3.9.1

- chore: removed `@experimental` annotation from AtRpc and AtCollection
- chore: added `// ignore: experimental_member_use` for usages of the 
  still-experimental AtTelemetry

## 3.9.0

- feat: introduce single-responder mode in AtRpc enabling redundancy support in
  request-response services relying on AtRpc. This feature is coupled with
  `enableRequestMutex` flag that controls it.

## 3.8.0

- feat: add optional `useRemoteAtServer` flag to AtClient `getKeys` and
  `getAtKeys` so that apps can ask to fetch directly from atServer rather
  than the local datastore.
- fix: set `isClient` to true and `isServer` to false in AtRpcClient,
  enabling same atSign communication of AtRpc clients and servers.
- fix!: fixed a bug where at_rpc was adding the AtClientPreference's namespace
  to the notifications used by at_rpc
  (https://github.com/atsign-foundation/at_client_sdk/pull/1670).

## 3.7.0

- chore(deps): uuid ^4.0.0
- chore(deps): at_commons ^5.5.0
- chore(deps): at_persistence_secondary_server ^4.2.0
- chore(deps): http ^1.2.1
- chore(deps): remove unused dependencies
- chore(deps): move collection to dev_dependencies

## 3.6.0
- feat: deprecate the (misleadingly named)
  `AtClientPreference.atProtocolEmitted` and change its default value
  from 1.5.0 to 2.0.0

## 3.5.3
- feat: fetch various atKeys keys from atChops if we have it (which we always 
  do, now) instead of going to the keyStore
- refactor: some deprecations for readability / maintainability

## 3.5.2
- fix: ensure that namespaces in `notify` requests aren't messed up by 
  multipart namespaces in AtClientPreference (e.g. namespace of `foo.bar`)

## 3.5.1
- fix: ensure that namespace is preserved if it happens to be repeated in a 
  notification's key (e.g. `@bob:foo.my_app.my_app@alice` )

## 3.5.0
- feat: add `atLookUp` parameter to AtClientManager.setCurrentAtSign,
  AtClientImpl.create, etc. so we can inject an existing AtLookUp instance if 
  we have one rather than having to create a new one and authenticate again

## 3.4.4
- fix[performance]: when fetching `public:publickey` of another atSign from
  atServer, cache it in local storage instead of depending on sync to take
  care of that (since programs can disable sync)

## 3.4.3
- build[deps]: update dependencies including at_persistence major version 
  changes
- fix: tightened up code for handling `AtKeyNotFoundException`s in 
  `AtCollectionQueryOperationsImpl`
- fix: Enable the same atSign to be used on both sides (client and server) 
  of an AtRpc interaction
- fix: LocalSecondary.isEnrollmentAuthorizedForOperation now checks if the 
  key in question is a `local` key, in which case the answer is always yes.

## 3.4.2
- build[deps]: update dependencies (at_commons, at_lookup, at_auth)

## 3.4.1
- fix: potential bug handling atSigns which end in `data` e.g. `@foo_data`

## 3.4.0
- feat: Allows clients to skip delete commits until a specific commitID during initial sync
## 3.3.1
- fix: isInSync bug fix for apkam connection
- fix: remove deprecated isPaginated param from SyncVerbBuilder in SyncServiceImpl
- build[deps]: Upgraded dependencies for the following packages:
  - at_commons to v5.1.2
- feat: Introduce "publicKeyHash" which uses SHA hashing to verify change in the encryption public key
## 3.3.0
- feat: add the AtClientBindings mixin which was initially added to the 
  noports_core package but has broader applicability.

## 3.2.2
- build[deps]: Upgraded dependencies for the following packages:
  - at_commons to v5.0.0
  - at_utils to v3.0.19
  - at_lookup to v3.0.49
  - at_auth to v2.0.7
  - at_persistence_secondary_server to v3.0.64
  - at_chops to v2.0.1
## 3.2.1
- feat: add optional param `encryptValue` to notify method
- build[deps]: Upgraded dependencies for the following packages:
  - at_commons to v4.1.1
  - at_utils to v3.0.18
  - at_lookup to v3.0.48
  - at_auth to v2.0.5
  - at_persistence_secondary_server to v3.0.63
## 3.2.0
- feat: add `allowAll` flag (defaults to false) to AtRpc
## 3.1.0
- feat: add `useRemoteAtServer` flag to `GetRequestOptions` to allow clients 
  to fetch directly from the atServer rather than the client-side synced 
  cache. This flag was added to `PutRequestOptions` and 
  `DeleteRequestOptions` in version 3.0.60
- fix: Ensure that `NotificationResponseTransformer` does not attempt to 
  decrypt when `atNotification.isEncrypted == false`
## 3.0.78
- chore: publish clean version 3.0.78
## 3.0.77+1
- fix: remove incorrect version 3.0.78 from changelog
## 3.0.77
- fix: Fix the keys expiry job not being triggered
- chore: deprecate NotificationParams.forText()
- feat: Store enrollment details in local key
- fix: Add "sharedKeyEnc" to the metadata
## 3.0.76
- feat: Introduce mechanism to identify and delete expired keys
- feat: Introduce enrollment service to support enrollment operations:
  - Submit enrollment request(s)
  - Approve, Deny and Revoke enrollment request(s)
## 3.0.75
- feat: Introduce feature to fetch enrollment requests from the server
## 3.0.74
- build[deps]: Upgraded dependencies for the following packages:
  - at_chops to v2.0.0
  - at_lookup to v3.0.45
## 3.0.73
- build[deps]: Upgraded dependencies for the following packages:
    - at_commons to v4.0.0
    - at_utils to v3.0.16
    - at_lookup to v3.0.44
    - at_chops to v1.0.7
    - at_persistence_secondary_server to v3.0.60
- feat: Replace encryption methods from EncryptionUtils with AtChops method 
## 3.0.72
- chore: Minor change to allow us to support dart 
  versions both before and after 3.2.0 specifically for this
  [Dart breaking change](https://github.com/dart-lang/sdk/issues/52801) 
  which was
  [introduced](https://github.com/dart-lang/sdk/blob/main/CHANGELOG.md)
  in dart 3.2.0
## 3.0.71
- feat: Replace decryption methods from EncryptionUtil with AtChops methods
## 3.0.70
- build[deps]: Upgraded dependencies for the following packages:
  - asn1lib: `>=1.4.1 <=1.5.0`, crypton: `>=2.1.0 <=2.2.1`, encrypt: `>=5.0.1 <=5.0.3`, crypto: `^3.0.3`
## 3.0.69
- feat: Add AtRpcClient for a much cleaner developer experience for sending AtRpc requests
## 3.0.68
- feat: have AtRpc use ephemeral notifications
## 3.0.67
- feat: Make enrollment available to SyncService/NotificationService for authentication
## 3.0.66
- feat: make namespace NOT mandatory for local keys
- feat: deprecate useAtChops experimental flag and remove fallback code using private key from preferences/EncryptionUtil methods
- updated at_commons to `'3.0.57'`, at_chops to `'1.0.5`, at_persistence_secondary_server to `'3.0.59'` 
## 3.0.65
- feat: apkam changes for at_onboarding_cli
- build: updated at_commons to `'3.0.55'`, at_chops to `'1.0.4`, at_lookup to `'3.0.40'` 
## 3.0.64
- Made ConnectivityListener configurable, and removed some unnecessary network 
  availability checks
- fix: wrap Monitor's call to `socket.listen()` in a runZonedGuarded block
## 3.0.63
- fix: Fixed bug in AtRpc.sendRequest which was causing repeat sends of requests
## 3.0.62
- fix: skip reserved keys during sync conflict checking
- build: updated dependency on http package to `'>=0.13.5 <2.0.0'`
## 3.0.61
- fix: ensure key exchange functions properly when the sync service is not
  being used
- feat: Add AtRpc - A simple rpc request-response API which uses Atsign Protocol
  notifications under the hood.
## 3.0.60
- feat: Add `useRemoteAtServer` to PutRequestOptions. When set, the update
  request will be sent directly to the remote atServer
- feat: Introduce DeleteRequestOptions
  - Add new optional named parameter `deleteRequestOptions` to AtClient.delete
  - Add `useRemoteAtServer` to DeleteRequestOptions. When set, the delete
    request will be sent directly to the remote atServer
- fix: Incorrect commitId gets updated against commit entry when a sync-batch skips an entry
- fix: Sync/Monitor bug while running onboarding_cli with at_chops using pkam from secure element
## 3.0.59
- fix: Sync running into infinite loop when an invalid key is present in the entries to sync into client
- fix: Redundant logs generated for an internal key (lastReceivedNotification)
  while sending notifications
- chore: Reduced log_level of AtKey lower case enforcement message from INFO to FINER
- feat: Introduce clientId, appName, appVersion and platform to distinguish requests from several clients in server logs.
## 3.0.58
- chore: upgrade dependencies. at_commons to 3.0.43, at_utils to 3.0.12, at_lookup to 3.0.36 and at_chops to 1.0.3
## 3.0.57
- feat: Initial support of additional encryption metadata enabling encryption future-proofing
- fix: Expose priority, strategy, notifier, latestN and notificationExpiry in NotificationParams
- fix: Fixed issue where NotificationResponseTransformer would duplicate sharedWith and sharedBy
  when logging `AtKey`s
## 3.0.56
- fix: AtClient.put() throws null-check error when key's namespace is null
## 3.0.55
- fix: Amend Monitor's socket message handler so that it separates multiple 'simultaneous' responses correctly.
- fix: Sync to local fails to delete a cached key
- feat: Introduce CommitOp(CommitOperation) to the KeyInfo to describe key update or delete upon sync
- feat: consume changes in at_commons v3.0.35 that enforce lowercase on AtKey
- build: upgrade dependency at_persistence_secondary_server to v3.0.46
## 3.0.54
- fix: ensure forText notifications are decrypted successfully when using at_commons 3.0.35 or greater
## 3.0.53
- feat: Introduce commit log compaction to keep size of commit log thin
- fix: Fixed a bug where switch atSign event is notified multiple times
- fix: Add AtChops as optional argument to AtServiceFactory.atClient
## 3.0.52
- feat: Introduce AtServiceFactory to make AtClientManager more reusable and more testable
- feat: Make AtChops instance (if any) available everywhere that it can/should be used
## 3.0.51
- feat: Add atSign to AtSignLoggers' names when relevant, so that log messages are clearer
- feat: Made notificationService and syncService available via AtClient to enable cleaner simpler code elsewhere
- fix: Fixed clearing of sync progress listener while switching atsign.
- fix: Remove the inactive listeners from AtClientManager._changeListeners list.
- fix: Reverted back path,async packages to older version
## 3.0.50
- feat: Introduce commit log compaction to keep size of commit log thin
- feat: changes for at_chops uptake
- chore: upgrade at_persistence_spec, at_persistence_secondary_server, at_commons version
## 3.0.49
- fix: Enable AtKey.namespace overrides the namespace in AtClientPreference in AtClient delete method
- fix: Fixed a bug where initial notifications fails to decrypt - invalid pad block issue
## 3.0.48
- feat: Added `lib/src/client/request_options.dart` to provide access to the `RequestOptions` and `GetRequestOptions` classes.
## 3.0.47
- fix: Enable deletion of local keys
## 3.0.46
- fix: Ensure that we handle any and all exceptions related to sending heartbeat request
- feat: Made NotificationServiceImpl's retry delay into a public instance variable, so it can be set by application code
- feat: Changed NotificationServiceImpl's retry delay (from when monitorRetry() is called to when Monitor.start() is called) from 15 seconds to 5 seconds
- fix: Fixed a bug where client could 'miss' notifications while starting up
- fix: Ensure that exceptions related to sending heartbeat request are always caught correctly
- feat: Added experimental telemetry feature
## 3.0.45
- fix: Fix sync running into infinite loop when invalid keys does not sync into local storage
- fix: Upgrade persistence secondary to version 3.0.43 to fix empty batch request being sent to cloud secondary
## 3.0.44
- feat: Introduce fetch method to NotificationService to fetch the notification using id.
- fix: Replace latestNotificationId with local key to store/fetch last received notification
## 3.0.43
- chore: upgrade persistence secondary to version 3.0.42 and persistence spec to 2.0.9
## 3.0.42
- fix: Improved performance of getKeys (and getAtKeys) when sharedBy is specified, by using the existing 
RemoteSecondary connection rather than creating a new one
- fix: Do not try to decrypt empty or null serverEncryptedValue when generating SyncConflict info
- fix: put try-catch around most of the `SyncServiceImpl._checkConflict` method so sync is not impeded if
_checkConflict encounters an exception
- fix: fix null pointer exception in monitorResponse due to delayed server response
- fix: Skip reserved keys from decryption in the notification callback
- fix: Update at_commons to 3.0.29 which fixes AtKey sharedWith attribute has incorrect value for public keys
## 3.0.41
- chore: upgrade persistence secondary to version 3.0.38 which reverts sync of signing keys and statsNotificationKey
## 3.0.40
- chore: upgrade at_commons to 3.0.26
- fix: check isEncrypted flag in sync conflict
- docs: Fixed broken links
## 3.0.39
- chore: upgrade 3rd party dependencies except hive
- chore: upgrade persistence secondary to version 3.0.36
## 3.0.38
- fix: Add client sending config changes to server
- fix: NotificationService.subscribe to return existing listener on same regex
## 3.0.37
- fix: Revert sending client config changes to server
## 3.0.36
- fix: Add metadata validation to put request on client SDK  
- fix: Added unit tests for sync failure
- fix: Export SyncProgressListener to track the SyncProgress. 
- fix: setCurrentAtsign() throws an exception when an invalid atsign is passed.
- feat: Encode new line characters in public-key value
- feat: Send clientConfig to the cloud secondary 
## 3.0.35
* fix: Reverted dependency on 'meta' package to ^1.7.0 as flutter_test package requires 1.7.0 
## 3.0.34
* fix: Ensure _syncFromServer rethrows caught exceptions once it's handled the exception chaining
* feat: Add enforceNamespace (default value true) to AtClientPreference
## 3.0.33
- feat: Upgrade lints version to 2.0.0 
## 3.0.32
- fix: while syncing keys from server to local if there is an issue syncing a key, continue syncing rest of the keys
- fix: do not sync statsNotificationID from client to server
- feat: KeyStreams
- fix: do not create new instance of CacheableSecondaryAddressFinder in at lookup 
- [optional] Users can set SecureSocket's securityContext and store current session TLS keys through AtClientPreferences
## 3.0.31
- Enhance notify text to send text message encrypted
- Upgrade at_persistence_secondary_server to v3.0.30
- Upgrade at_commons version to v3.0.20 for encrypt notify text message
- Upgrade at_lookup version to v3.0.28 for adding mutex to authenticate methods
- feat: Add to NotificationService.notify() signature:
    * added new optional callback parameter, onSentToSecondary
    * added new optional 'checkForFinalDeliveryStatus' parameter
    * added new optional 'checkForFinalDeliveryStatus' parameter
    * and updated code documentation for NotificationService.notify() method
## 3.0.30
- Added bypassCache option in get method
- Added sync conflict info to sync progress callback
- Added security policy
- Fix for skipping reserved keys while checking for sync conflict
- Upgrade at_lookup to v3.0.27 for outbound message listener timeout enhancement  
## 3.0.29
- Added additional attributes in SyncProgress for improved sync observability
## 3.0.28
- Upgrading dependency at_persistence_secondary_server to version 3.0.29 to sync public hidden keys
- Upgrade at_commons to 3.0.18 to enable scan to display hidden keys when showHiddenKeys set to true
## 3.0.27
- Upgraded dependency at_persistence_secondary_server to version 3.0.28
## 3.0.26
- Uptake AtException hierarchy
- Introduce exception chaining
- Fix for Server stuck on old value even though syncing is happening. at_server Issue #721
- Export notification_service.dart file
## 3.0.25
- Fix for regex issue in notification service. Issue #523
- Fix for namespace issue in notify method.Issue #527
- Fix for handling empty sync responses from server. App issue #624
## 3.0.24
- Update the @platform logo
- Default the AtKey.sharedBy to currentAtSign
## 3.0.23
- Fix for at_client issue #508 - getLastNotificationTime bug while trying to decrypt old data
## 3.0.22
- Fix for getKeys in local secondary not returning keys
## 3.0.21
- Cache secondary url returned by root server
## 3.0.20
- Remove print statements
## 3.0.19
- Update at_commons,at_persistence and at_lookup version to remove print statements
## 3.0.18
- Generate Notification id in SDK
## 3.0.17
- Fix self encryption key not found
- Fix for _getLastNotificationTime method returning null
- Added heartbeats to Notifications Monitor to detect and recover from
  dead socket. Heartbeat interval is customizable via AtClientPreference
- Fix for os write permission issue: give app option to pass the path where
  the encrypted file will be saved on disk
## 3.0.16
- Decrypt notification value in SDK
- Support for shared key and public key checksum in notify
- Deprecated methods related to filebin
## 3.0.15
- Fix public key checksum in metadata does not sync to local.
## 3.0.14
- Support for shared key and public key checksum in metadata
- Chunk based encryption/decryption for files up to 1GB
- Change in pubspec to fetch the exact version of atsign packages
## 3.0.13
- Sync deleted cached keys to cloud secondary
- at_lookup version upgrade for increase in outbound connection timeout
## 3.0.12
- Fix automatic sync not working
## 3.0.11
- at_lookup version upgrade for outbound listener bug fix
- added functional test to verify outbound listener bug fix
## 3.0.10
- Uptake at_persistence_secondary_server changes
- Uptake at_lookup changes for AtTimeoutException
- Handle error responses from server
- Refactor put method to use request and response transformers
- Provide callback for sync progress
## 3.0.9
- Uptake at_persistence_secondary_server changes
- Refactor decryption service
- Introduce request response transformers
- Refactor get method to use request response transformers
## 3.0.8
- Updated readme and documentation improvements
## 3.0.7
- Uptake at_persistence_secondary_server changes
- Resolve dart analyzer issues
- Run dart formatter
## 3.0.6
- Uptake AtKey validations
## 3.0.5
- Uptake at_persistence_secondary_server changes
## 3.0.4
- Uptake Hive Lazy Box changes
## 3.0.3
- Sync pagination limit in preference
## 3.0.2
- Expose isSyncInProgress in SyncService
## 3.0.1
- Reduce wait time on monitor connection
- at_lookup version upgrade
## 3.0.0
- Resilient SDK changes and bug fixes
## 2.0.4
- Improve notification service
- Improve monitor
- sync on a dedicated connection
## 2.0.3
- at_commons version upgrade
## 2.0.2
- filebin upload changes
## 2.0.1
- at_commons version upgrade
## 2.0.0
- Null safety upgrade
## 1.0.1+10
- Provision to request for a new outbound connection.
- Minor bug in stream handlers
## 1.0.1+9
- Third party package dependency upgrade
- gitflow changes
- Auto restart monitor connection
- Stream encryption
- Bug fixes
## 1.0.1+8
- Delete cached keys
- Encrypt Stream data
## 1.0.1+7
- Self keys migration issue fix
## 1.0.1+6
- Notification sub system introduced
## 1.0.1+5
- Added automatic refresh of monitor connection
## 1.0.1+4
- Provided multiple atsign support in at client SDK. Introduced batch verb to improve sync performance
## 1.0.1+3
- onboarding changes for server activation and deactivation Backup keys implementation sync improvements
## 1.0.1+2
- sync improvements and at_utils, at_commons, at_lookup version changes
## 1.0.1+1
- Minor changes in at_persistence_spec and at_persistence_secondary_server
## 1.0.1
- pubspec dependencies version changes
## 1.0.0
- Initial version, created by Stagehand
