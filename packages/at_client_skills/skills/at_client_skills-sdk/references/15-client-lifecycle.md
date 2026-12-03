# AtClient Lifecycle

`at_client` owns the atSign lifecycle: onboarding, login and enrollment are
verbs on `Atsign`, each handing back an `AtClient` the **app owns and stops**.
The Flutter dialogs ([05-flutter-auth.md](05-flutter-auth.md)) and `CLIBase`
([14-multi-agent.md](14-multi-agent.md)) are these verbs behind UI and
argument parsing; what follows is true of the client whichever way it was
opened.

---

## 1. The verbs

```dart
import 'package:at_client_cli/at_client_cli.dart'; // a Flutter app: at_client_flutter

final keys = FileAtKeysIo(filePath: (_) => '/keys/@alice_key.atKeys');
final preference = AtClientPreference(posture: PqPosture.pqActive)
  ..namespace = 'my_app'
  ..syncRegex = 'my_app';
final storage = HiveAtClientStorage(
    atSign: '@alice', storagePath: dir.path, closedByClient: true);
final lookUps = secureSocketLookUps();
final finder = CacheableSecondaryAddressFinder(
    preference.rootDomain, preference.rootPort);

// Log in on keys the app already holds.
final client = await Atsign('@alice').open(
    keys: keys, preference: preference, storage: storage,
    lookUps: lookUps, secondaryAddressFinder: finder);

// Onboard a newly registered atSign with its CRAM secret; the keys it mints
// land in `keys`, and the client opens on them.
final owner = await Atsign('@alice').activate(
    cramSecret: secret, keys: keys, preference: preference, storage: storage,
    lookUps: lookUps, secondaryAddressFinder: finder);

// Enroll this app with an atSign whose keys another device holds. The
// request is filed in `keys` as pending, so a restart resumes it. enroll
// throws AtEnrollmentException when `keys` already holds live keys or a
// pending request, whatever its app and device: resume that one, or cancel
// it, first. Keys it cannot read, or that record another atSign, throw
// AtKeysUnusableException as open's do, and a keyfile it cannot create is
// refused, before anything is sent. A request it sent but could not file in
// `keys` throws AtEnrollmentException naming the enrollment, for the
// atSign's manager to deny.
final pending = await Atsign('@alice').enroll(otp: otp, app: 'my_app',
    device: 'phone', namespaces: {'my_app': 'rw'}, keys: keys,
    preference: preference, lookUps: lookUps, secondaryAddressFinder: finder);
final enrolled = await pending.client(preference,
    storage: storage);                               // waits for the approval
// pending.cancel() abandons the enrollment: that wait throws once the
// pending keys are gone from `keys`, as a denial's are, so resumeEnrollment
// finds nothing. It throws when `keys` cannot remove them; call it again.
// Call it when the user confirms they give up on the request (a Cancel
// button). From a terminal, `at_activate cancel -a @alice -k <keyfile>` does
// it for the keyfile `at_activate enroll` filed the request in, and refuses
// one holding live keys.
// pending.stop() ends the wait and keeps the request: call it from a
// dispose() that only leaves the screen, and resumeEnrollment picks the
// request up later. The request stays on the atServer until its manager
// decides it, or it expires, which removes the pending keys as a denial
// does. Tell the atSign's manager to deny a cancelled request: an approval
// after cancel creates an enrollment nobody can use, which the manager
// would then revoke. Both return once any client the wait opened has
// stopped: when pending.approved says the approval landed first, open the
// atSign on `keys` at once.
final resumed = await Atsign('@alice').resumeEnrollment(keys: keys,
    preference: preference, lookUps: lookUps,
    secondaryAddressFinder: finder);                  // null: none pending
// It resumes the one pending enrollment `keys` holds, whatever app and
// device it was filed under.

// Which enrollment a keys store authenticates as, without building a client.
final principal = await Atsign('@alice').authenticatesAs(keys: keys,
    rootDomain: AtRootDomain(preference.rootDomain, preference.rootPort),
    lookUps: lookUps, secondaryAddressFinder: finder,
    particulars: preference.atClientParticulars);
```

`activate` also takes an optional `apkamKeyPair`, which the first activation
enrolls in place of a minted one. `authenticatesAs` and `PendingEnrollment`
take an optional `particulars:` (`preference.atClientParticulars`) to name the
app on their `from:`; with none it is named after the program file, and a
client with no `appName` logs one warning when it starts. `pending.progress`
reports what its wait is doing, as `ProgressEvent`s.

In at_client 4.0 every verb is handed what it builds a client from, and the
compiler insists: `storage:` on `open`, `activate` and `pending.client`, and
`lookUps:` ([section 3](#3-connections)) with `secondaryAddressFinder:` on
`open`, `activate`, `enroll`, `resumeEnrollment` and `authenticatesAs`. A CLI program takes its
keys and store from `CliKeys.fileFor(atSign)` and
`CliKeys.storageFor(atSign, program: ...)`. `open` also takes
`serviceFactory:` (a process that must not sync hands in
`ServiceFactoryWithNoOpSyncService` from `at_client_cli`), `atLookUp:` (a
connection the caller already holds) and `connectBudget:` (how long the one
connect attempt waits before the client comes back offline, 5 s by default).

**What can refuse:**

| Thrown                           | When                                                                                                                                                         | Do                                                                                                              |
| -------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------- |
| `AtKeysUnusableException`        | The keys are absent, cannot be read, hold no keypair it can use, or record another atSign; thrown before connecting, on any device                           | Show its message; `cause` says which                                                                            |
| `AtOpenRefusedException`         | The first open of these keys on this device, and the atServer refused them (or the atDirectory has none)                                                     | Show the cause; nothing local to serve                                                                          |
| `AtEnrollmentPendingException`   | The keys hold only an enrollment awaiting approval (an `AtKeysUnusableException`)                                                                            | `resumeEnrollment`                                                                                              |
| `AtNoCredentialException`        | The keys hold no credential and no request: a denial, a cancel or an expiry left them so                                                                     | Enroll again                                                                                                    |
| `AtStorageInUseException`        | Another process holds the Hive store at this location open                                                                                                   | Give each process a location of its own                                                                         |
| `StateError` "already live"      | A client for this atSign as the same enrollment, or on the same storage, is live in this process                                                             | `stop()` it first; another enrollment opens beside it                                                           |
| `AtEnrollmentExpiredException` (at_client 4.1.0) | `pending.client(...)`: the request expired, or the atServer no longer holds it; its pending keys are removed, or the message says they stay when the AtKeys store cannot be written | Tell the user; once its pending keys are gone, a new `enroll` is a new request                                  |
| `AtEnrollmentDeniedException` (at_client 4.1.0) | `pending.client(...)`: the request was denied; its pending keys are removed, or the message says they stay when the AtKeys store cannot be written | Tell the user; once its pending keys are gone, a new `enroll` is a new request                                  |
| `AtEnrollmentException`          | `pending.client(...)`: the atServer kept answering the wait with neither a decision nor "not yet", a server error included; its pending keys stay            | Show the message; a person decides whether to wait again (`resumeEnrollment` returns the request) or `cancel()` |
| Any other error, `AtEnrollmentException` included | `pending.client(...)`: the request was approved but its keys could not be fetched or decrypted: an `AtException` such as `AtLookUpException` for an error reply or none, errors such as `FormatException` or `ArgumentError` for a reply that does not parse or decrypt, and a plain `AtEnrollmentException` only when no conveyed key decrypts them; its pending keys stay | Show the message; the request may already be approved, so wait again (`resumeEnrollment` returns the request) before a person considers `cancel()` |
| `AtEnrollmentCancelledException` | `pending.client(...)` or `awaitApproval`: the app called `pending.cancel()`, or another wait for the same request cancelled it before its approval was filed | Nothing after a cancel of its own; otherwise show the message, since an approval may have landed                |
| `StoppedException`               | `pending.client(...)` or `awaitApproval`: the app called `pending.stop()`                                                                                    | `resumeEnrollment` later; the request is kept                                                                   |
| `AtCredentialRefusedException`   | `authenticatesAs(...)`: the atServer refused the keys; `CLIBase` throws it for every refusal                                                                 | Show the cause                                                                                                  |

A `FileAtKeysIo` keyfile whose passphrase is missing or does not open it sets
`AtKeysUnusableException`'s `error` to `AtKeysPassphraseException`, an
`AtDecryptionException` exported by at_client 4.1.0; any other refusal of the
keyfile's envelope is a plain `AtDecryptionException` saying what is wrong.
`AtNoCredentialException` and `AtEnrollmentPendingException` name the AtKeys
store they came from in `source` when `Atsign.open` throws them.

`AtEnrollmentExpiredException`, `AtEnrollmentDeniedException` and
`AtEnrollmentCancelledException` are also `AtEnrollmentException`s, so their
`catch` goes first. An answer that waiting cannot resolve is a plain
`AtEnrollmentException`. An approval whose keys cannot be collected throws
whatever collecting them threw, mostly not an `AtEnrollmentException`, so a
final `catch` of any other error goes after these and waits again rather than
cancelling. `resumeEnrollment` returns the request after either of these,
and null after a denial or expiry whose pending keys were removed.
at_client 4.0 throws a plain `AtEnrollmentException` for a denial and an
expiry too.

`resumeEnrollment` reads the keys as `open` does: keys it cannot read, or that
record another Atsign, throw `AtKeysUnusableException` before it connects, and
an AtKeys store holding nothing for the Atsign gives null.

---

## 2. Storage

A client holds one `AtClientStorage`, and one store is held by one live client.
Both platform packages re-export `HiveAtClientStorage`, the durable store
native apps use; `CliKeys.storageFor(atSign, program:)` is one at the path
`CLIBase` uses. Both also re-export the other backends,
`SqliteAtClientStorage` and `InMemoryAtClientStorage`.

```dart
HiveAtClientStorage(atSign: '@alice', storagePath: dir.path, closedByClient: true)
```

- `closedByClient: true` — the client closes the store when it stops. This is
  what an app wants: it picks the location and has nothing to tear down.
- Omit it and the store is **borrowed**: `stop()` detaches from it and the
  caller closes it. Use this only when something else shares the store.
- `storage:` is required, so a verb without one does not compile. at_client
  ignores the deprecated `preference.hiveStoragePath`: to keep the store a 3.x
  app used, pass that folder as `storagePath`. The Flutter dialogs, given no
  storage, still open Hive under `hiveStoragePath` while the app sets it, and
  otherwise in the app support directory. at_client 4.0 removed
  `commitLogPath`; the client is commit-log-free.
- **Every process, and every client, needs its own store.** Two clients on one
  Hive location is refused, and a second process on a Hive store another
  holds is refused with `AtStorageInUseException` naming the location.
- The store also keeps the last atServer address the atDirectory answered, so
  a start that cannot reach the atDirectory still finds the atServer.

---

## 3. Connections

The third platform-supplied thing, beside the keys store and the storage
bundle: an `AtLookUpFactory` that builds **every** connection the client
opens - its own, its sync service's, its monitor's and the one a retrofit
re-derives on - so an application chooses the transport once. The fourth is
the `SecondaryAddressFinder` each of those connections asks where the atServer
is.

```dart
// TLS on TCP; the config is where TLS settings now live.
lookUps: secureSocketLookUps(config: SecureSocketConfig()..pathToCerts = '/certs')

// Behind a proxy that routes on the atSign: make it the root domain, as
// preference..rootDomain = 'proxy:proxy.example.com' and ..rootPort = 443, and
// give the finder the same two. at_lookup then sends `from:<atSign>` first on
// every connection itself; an onConnect must not send it too.
lookUps: secureSocketLookUps()

// A factory of your own: any AtLookUp implementation, another transport.
AtLookupMuxable mine({required atSign, required rootDomain, required authenticator,
    secondaryAddressFinder}) => ...;
```

- Each call names what the connection is for: the atSign, the root domain,
  the authenticator (null for a connection that never authenticates) and an
  optional address finder. The factory captures how bytes travel; what a
  connection announces about the client travels in its authenticator's
  `from:`.
- The Flutter dialogs (`PkamDialog.show(..., lookUps: ...)` and the others)
  and `CLIBase.fromCommandLineArgs(args, lookUps: ...)` pass it through. With
  none, the dialogs use `secureSocketLookUps()`, and `CLIBase` uses
  `secureSocketLookUps()` (at_client_cli's `lookUpsFor` is deprecated); at_lookup 4.1.0
  sends `from:<atSign>` itself for a proxy root (`proxy:host:port`), and
  `proxyLookUps()` is deprecated.
- at_client 4.0 removed `AtClientPreference.decryptPackets`, `pathToCerts` and
  `tlsKeysSavePath`: the transport is the factory's to configure, through the
  `SecureSocketConfig` given to `secureSocketLookUps(config:)`.
- `secondaryAddressFinder:` is usually
  `CacheableSecondaryAddressFinder(preference.rootDomain, preference.rootPort)`,
  which asks the atDirectory over TLS. The client remembers its answer in its
  storage, so a later start with the atDirectory unreachable still finds the
  atServer. `FixedSecondaryAddressFinder(host, port)` names an atServer
  outright.
- A test's factory reaches all of a client's connections, where a lookup
  injected through `atLookUp:` reaches only the client's own.

---

## 4. Connection state

`open` makes one bounded connect attempt and hands the client back **whatever
happened**. `client.connection` is the record:

```dart
final AtConnectionState s = client.connection.current;
s.outcome;   // AtConnectionOutcome.online | offline | refused
s.cause;     // AtConnectionCause?, null when online
s.error;     // what the attempt raised, when it did
s.isOnline; s.isOffline; s.isRefused;

client.connection.changes.listen((s) => ...);   // every change, in order, no replay
await client.connection.attempt();              // one attempt now
await client.connection.awaitOnline(budget: const Duration(seconds: 30),
    retryInterval: const Duration(seconds: 3)); // until online, refused, or budget spent
```

| Outcome   | Cause                                                             | Meaning                                                                                |
| --------- | ----------------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| `online`  | —                                                                 | Connected and the atServer accepted the keys                                           |
| `offline` | `unattempted`                                                     | Nothing has tried yet                                                                  |
| `offline` | `unreachable`                                                     | No network, the atDirectory or atServer not reached, or a connect attempt the atServer answered with neither a challenge to sign nor a decision on the keys, such as a server error (AT0011), which `error` holds; local store served |
| `offline` | `noAtServer`                                                      | The atDirectory answered: this atSign has no atServer (not activated, or reset)        |
| `offline` | `stopped`                                                         | `stop()` ran; the last change emitted                                                  |
| `refused` | `revoked`, `unauthenticated`, `invalidEnrollment`, `enrollmentNotApproved`, `enrollmentDenied`, `otherRefusal` | The atServer rejected the keys; revocation landing mid-life arrives here too |

When the atServer answers a connection's `from:`, `pkam:` or `cram:` with an
`error:` reply, at_auth's authenticators raise `AtAuthErrorReplyException`
(exported by at_client 4.1.0), whose `errorCode` is the reply's code, or null
when it names none. A refusal code gives its `refused` cause and a reply
naming no code gives `unauthenticated`; any other code is not a refusal. A
verb sent through `getRemoteSecondary()` that meets such a reply throws it.

Every verb the client runs on its own connection keeps the state current, so
an app rarely needs `attempt()`; it subscribes to `changes` and renders.
**Flutter:** subscribe once (in `initState`), cancel in `dispose`, and follow
the client the app switches to via `AtClientManager.listenToAtSignChange`.

---

## 5. The sync service

`client.syncService` moves data between the local store and the atServer. It
runs on its own from the moment the client is built:

- a round on every **stats notification** the atServer sends (its commit id
  moved), and on a 30-second timer as a fallback;
- `sync()` requests a round now; requests coalesce, so a burst of calls is one
  round, and calls made while a round runs share one more round once it ends;
- `isInSync()` asks the atServer fresh and answers whether nothing is left to
  push and the local store has everything the client's sync filter admits;
- `isSyncInProgress`, and `addProgressListener(SyncProgressListener)` for
  `SyncProgress` events (`inProgress`, `success`, `failure`, with
  `localCommitId`, `serverCommitId`, `keyInfoList`).

Set `AtClientPreference.syncRegex` to your namespace ([11-sync.md](11-sync.md)).
Reads are local; writes apply locally at once and push in the background, and
a write made offline pushes when the atServer is reached.

`AtClientManager.getInstance().syncService` is gone in 4.0: the service is
the client's.

---

## 6. The notification service

`client.notificationService` is the live channel from the atServer.

```dart
final sub = client.notificationService
    .subscribe(regex: r'\.my_app@', shouldDecrypt: true)
    .listen((n) => handle(n));
```

- **The monitor starts on the first `subscribe()`** (or 30 s after the client
  is built if nothing subscribed), when `AtClientPreference.monitorAutoStart`
  is true (the default). With it false, call `startListening()`.
- **`subscribe()` returns before the monitor is connected.** A notification
  sent in that window reports `delivered` and is never received. Before a
  send whose receipt you rely on, wait for `listening` to be true, or for
  `currentListenerStateStream` to emit `NotificationListenerState.listening`.
- The monitor reconnects on its own after a network loss until
  `stopListening()`; `currentListenerState` says where it is.
- `send(to:, idAndNamespace:, body:, expiration:)` for fire-and-forget;
  `notify(...)` for the full `NotificationParams`. A `notify` that does not
  wait for the final status (`waitForFinalDeliveryStatus: false`) reports a
  failure through `onError`; either way, a stop ends the status poll and the
  result says so.
- `AtClientPreference.notificationReplay` decides where the monitor replays
  from when it connects: `connect` (nothing earlier), `resume` (the default,
  the last notification the store holds), `window()` (the default one hour) or
  `full` (everything the atServer retains). It is read once, when the service
  first resolves its start; `fetchOfflineNotifications` is a deprecated alias.
- A notification is delivered once per `(from, id)` pair, even after a
  reconnect; a conflicting duplicate id is logged and reported on
  `droppedEvents`.
- When the atServer refuses the notification connection,
  `client.connection` reads `refused` with that cause while the monitor keeps
  retrying, waiting up to 5 minutes between attempts. Any other answer that
  does not let it in leaves the state as it was.
- `stopAllSubscriptions()` cancels every subscription and, by default, the
  monitor. `stop()` on the client does this for you.

---

## 7. Owning the client: current, switching, stopping

```dart
AtClientManager.getInstance().use(client);   // for code that reads .atClient
```

- `use` makes a client current and notifies `AtSignChangeListener`s. It does
  **not** stop the previous current client: an app that keeps two open and
  switches has not finished with either.
- at_client 4.0 removed `setCurrentAtSign` and `fromAuthSession`, which built
  the client for the caller. Build it with a verb, then `use` it.
- `reset()` is a test hook, not a logout.

**Stopping:**

```dart
await client.stop();
```

- Stops the sync service, the notification service (and its monitor) and the
  connection, whose state ends as `offline(stopped)`; ends the timers and
  waits the client started; closes every connection it opened or was handed;
  releases the storage, closing it when it was built with
  `closedByClient: true`. It returns once all of that has happened.
- **Work the stop cuts short fails with `StoppedException`** (from
  `at_commons`), and so does any later call on the client. It is not an
  `AtException`, so a catch that chooses a fallback for an ordinary failure
  does not take a stop for one; catch it by type to treat a stop as expected.
  The client's own background work reports a stop once, at `warning`, with no
  stack trace.
- **Does not drain.** A sync round in flight is abandoned at its next step;
  what it had not pushed stays queued on the store for the next client that
  opens on it. If the writes must reach the atServer before the process ends,
  wait until `isInSync()` answers true first.
- **A push the atServer accepted just before the stop is pushed again.** The
  stop can land after the atServer commits a batch and before the client takes
  it off the queue, so the next client on that store pushes it again. A
  re-pushed update can overwrite a newer write another device made to the same
  key in between; a re-pushed delete is harmless.
- A stopped client is not restarted. `isStopped` is true, its services are
  gone, and the atSign can be opened again at once.
- Every `open` of the same atSign and enrollment, or on the same store, while
  the client is live is refused: **stop first, then open**.

**Shutdown checklist for a process:**

1. Wait for `client.syncService.isInSync()` if pending writes matter.
2. `await client.stop()` for every client the process opened.
3. Close any storage you built without `closedByClient: true`.

---

## Canonical examples

<!-- pyml disable-num-lines 3 md013-->
- [packages/at_client/README.md](../../../../at_client/README.md) — "atSign lifecycle (short version)" and "In code: four verbs"
- [packages/at_client_flutter/example/lib/walkthrough.dart](../../../../at_client_flutter/example/lib/walkthrough.dart) — the four flows, `_adopt`
- [packages/at_client/example/bin/](../../../../at_client/example/bin/) — CLI programs opened through `CLIBase`
