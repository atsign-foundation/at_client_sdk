<a href="https://atsign.com#gh-light-mode-only"><img width=250px src="https://atsign.com/wp-content/uploads/2022/05/atsign-logo-horizontal-color2022.svg#gh-light-mode-only" alt="The Atsign Foundation"></a><a href="https://atsign.com#gh-dark-mode-only"><img width=250px src="https://atsign.com/wp-content/uploads/2023/08/atsign-logo-horizontal-reverse2022-Color.svg#gh-dark-mode-only" alt="The Atsign Foundation"></a>

[![pub package](https://img.shields.io/pub/v/at_client)](https://pub.dev/packages/at_client) [![pub points](https://img.shields.io/badge/dynamic/json?url=https://pub.dev/api/packages/at_client/score&label=pub%20score&query=grantedPoints)](https://pub.dev/packages/at_client/score) [![build status](https://github.com/atsign-foundation/at_client_sdk/actions/workflows/at_client_sdk.yaml/badge.svg?branch=trunk)](https://github.com/atsign-foundation/at_client_sdk/actions/workflows/at_client_sdk.yaml) [![gitHub license](https://img.shields.io/badge/license-BSD3-blue.svg)](./LICENSE)

# at_client

The **non-platform-specific** client SDK for building apps on the
[Atsign Protocol](https://atsign.com). An atSign owns a personal server (the
**atServer**); `at_client` talks to that server on its owner's behalf,
transparently handling key management, end-to-end encryption, sync, and
notifications.

`at_client` runs on **both Dart (CLI / server)** and **Flutter
(mobile / desktop / IoT)**. It is intentionally platform-neutral:
the actual onboarding dialogs, secure key storage, and CLI scaffolding
live in the platform packages that depend on `at_client`, and an app
imports its platform package rather than this one
([the SDK shape](https://github.com/atsign-foundation/at_client_sdk/blob/trunk/docs/sdk-shape.md)).
**Flutter web is not supported** — atSign onboarding and key storage rely
on platform plugins that don't have web implementations today.

Upgrading from 3.x: see
[Upgrading to at_client 4.0](https://github.com/atsign-foundation/at_client_sdk/blob/trunk/docs/upgrade-to-4.md).

## Which package do I actually want?

| If you're building…                                     | Start with                                                                                                         |
|---------------------------------------------------------|--------------------------------------------------------------------------------------------------------------------|
| A **Dart CLI, daemon, server or IoT program**           | [`at_client_cli`](../at_client_cli) — `CLIBase`, `CliKeys` and the `at_activate` / `at_register` tools. Import only its barrel; do not add at_client to your pubspec |
| A **Flutter app** (mobile/desktop/IoT)                  | [`at_client_flutter`](../at_client_flutter) — onboarding / APKAM / keychain widgets (web not supported). Import only its barrel; do not add at_client to your pubspec |
| A **platform package**, or a program that passes every dependency itself | this package                                                                      |
| **Understanding** the atSign lifecycle                  | [`at_auth`](../at_auth) — platform-neutral onboarding / authentication core with a detailed lifecycle writeup      |

## Core surface

The `AtClient` interface ([`lib/src/client/at_client_spec.dart`](lib/src/client/at_client_spec.dart))
is the main entry point once authentication is complete.

- `collection<T>(namespace, defaultExpiration, {fromJson, typeTag, writeTypeTag, eventSource})` —
  returns a `Future<AtCollection<T>>`. `fromJson` and `typeTag` travel
  together; pass either both or neither. `writeTypeTag` can be passed
  without a factory to stamp the items an untyped collection writes; it must
  be non-blank, and must equal `typeTag` when both are given (else
  `ArgumentError`). Reopening an open namespace on the same client so that a
  new `T` would be stamped with another tag (`typeTag`, else the factory tag
  registered for `T`, else `writeTypeTag`, else `n/a`) throws
  `ArgumentError`. The namespace is folded to lower case. AtCollections hide the
  low-level keystore plumbing and let you work directly with your own
  domain objects and types (see [Collections](#collections) below).
- `notificationService` — fire-and-forget and pub/sub messaging
  ([`lib/src/service/notification_service.dart`](lib/src/service/notification_service.dart))
- `syncService` — background sync between the local store and the
  atServer
- `put(AtKey, value)` / `get(AtKey)` / `delete(AtKey)` — low level CRUD against
  the keystore. You should almost never need to do this if you are using 
  AtCollections.
- `getMeta(AtKey, {getRequestOptions})` — a record's metadata without its
  value. Nothing is decrypted, so a record this client cannot open still
  answers; a record held but not visible now (not yet available, or expired
  and not yet removed) answers null.
- Where a call goes: a get, getMeta, put, putMeta, delete or key scan whose
  request options leave `useRemoteAtServer` unset follows
  `AtClientPreference.remoteLocalPref`, local storage (`localOnly`, the
  default) or the atServer (`remoteOnly`). Set, `useRemoteAtServer` is
  enforced, except that a `local:` key stays on the device and an uncached
  key another Atsign owns is looked up on the atServer. Unset reads as
  false, so copying it into another options object sets the copy. A get set
  to false that local storage answers fetches no content key or namespace key
  from an atServer; the shared key of a value under legacy encryption is
  looked up as for any other read.
- `AtRpc` and `AtRpcClient` — requests and answers over notifications
  ([`lib/src/rpc/at_rpc.dart`](lib/src/rpc/at_rpc.dart)). A service can
  answer askers that each hold only a namespace one label beneath its own,
  such as devices holding `pump.dev.x.atsc` asking a service at
  `dev.x.atsc`: build the answering half with `serveAskersBeneath: true`,
  read each asker's namespace from `AtRpcReq.arrivedUnder`, and build each
  asker with `answererNameSpace`. The service and its devices can be
  enrollments of one Atsign. The sender chooses that label, so authorise on
  the sender's Atsign together with the namespace, never on the namespace
  alone.
- `tryAcquireServerMutex(key, ttl:)` — a short-lived lock that every client of
  the atSign shares, held on the atServer for at most 15 minutes; `AtRpc`'s
  `enableRequestMutex` uses it
  ([`lib/src/client/server_mutex.dart`](lib/src/client/server_mutex.dart)).

**atServer version for the server mutex.** It needs an atServer from p3.13.0
(at_commons 5.10.0), the first to parse `:nc`; an older one refuses every
lock, so `tryAcquireServerMutex` throws. A lock stays out of the commit log
from c3.16.3 and p3.16.5; between p3.13.0 and those, the atServer records the
commit anyway. An expired lock stops blocking at once from c3.16.2 and
p3.16.5; before that it blocks until the atServer's expiry sweep, up to about
ten and a half minutes. `AtRpc` needs more: its requests and responses are
notifications, which need an atServer from p3.17.0; an older one refuses
every one. The client doesn't check the version.



## Examples

The API in `at_client` has evolved substantially over several years.
The authoritative examples of current usage are the worked programs
under these two directories — start there rather than with older
tutorials or blog posts:

- **Dart / CLI examples:** [`example/README.md`](example/README.md)
  walks through every program in [`example/bin/`](example/bin/) —
  primitives, domain objects, polymorphic / binary collections, a
  full interactive TUI todos app, raw notifications, RPCs, offering
  ML-KEM-1024 beside or instead of X-Wing, verifying a signed envelope, and the
  [dockerstats CLI publisher / subscriber](example/README.md#dockerstats--notification-based-live-telemetry).

- **Flutter examples:**
  - [`../at_client_flutter/example/`](../at_client_flutter/example) —
    onboarding + auth UI walkthroughs (CRAM, .atKeys-file, keychain,
    APKAM).
  - [`../at_client_flutter/example/todos/README.md`](../at_client_flutter/example/todos/README.md)
    — full shared-todos Flutter app. The **idiomatic** Flutter
    consumer of `AtCollection<T>` — every common collection pattern
    (typed `AtCollection`, sub-collections, queries, watches, read
    receipts, sharing, schedule-via-`availableAt`) wired up the way
    a real app would. Wire-compatible with the CLI sibling so the
    two apps can share data live.
  - [`../at_client_flutter/example/dockerstats/README.md`](../at_client_flutter/example/dockerstats/README.md)
    — live telemetry dashboard. The deliberate counterpart to
    `todos`, `dockerstats` is the canonical worked example of a pattern the
    SDK supports but doesn't impose: **deliver via short-lived notifications,
    store in a relational database**. It demonstrates the trade-off
    explicitly because mis-applying `AtCollection<T>` to
    this shape of workload — a high-frequency stream of observations
    whose query / aggregation / windowing is the dominant design
    concern — would be wrong.

## atSign lifecycle (short version)

Before an app can read or write, an atSign must be **registered**,
**onboarded**, and the app must **authenticate**. The detailed writeup
of all three phases — including why APKAM matters for "evil app"
protection — is in [`at_auth`'s README](../at_auth/README.md). The
summary is:

1. **Register** an atSign (free at
   [my.noports.com/no-ports-plans](https://my.noports.com/no-ports-plans)
   or paid/custom at [my.atsign.com](https://my.atsign.com)). Once you have
   a registered atSign, the application code needs to get the CRAM key for
   step 2 below. Typically this is done by the app, once it knows the atSign
   to be onboarded, requesting that an OTP for the atSign be sent to the
   registered owner's email address. (There are other processes possible for
   all of this, but this is typical.)
2. **Onboard** the atSign exactly once: CRAM-authenticate, generate the
   master keypairs, and write them to disk (`.atKeys` file for CLI) or
   the device **keychain** (Flutter). These **master AtKeys** are the
   root of trust — **end users must back them up**, losing them means
   losing the atSign.
3. **Authenticate** subsequent apps via **APKAM enrollment**: the app
   mints its own keypair and requests only the namespaces it needs (e.g.
   `{'todos': 'rw'}`), and the master-keys holder approves, sealing the
   atSign's encryption keys for it; the atServer keeps the sealed copies and
   the enrollment's public key, and can open none of the secrets. Scoped
   keys can be **revoked** at any time; a compromised scoped key can
   only damage data in its granted namespaces.

### In code: four verbs

`at_client` owns the whole of that lifecycle. An app holds an `AtKeysIo`
(a `.atKeys` file or the platform keychain; `activate`, `enroll` and
`resumeEnrollment` write to it, so they take a `WrittenAtKeysIo`) and asks
the atSign for a client; every verb hands back an `AtClient` the app owns
and stops.

```dart
import 'package:at_client/at_client_io.dart';
import 'package:at_client/hive.dart';

// Every client keeps local storage, here Hive in a directory the app picks.
AtClientStorage storage() => HiveAtClientStorage(
    atSign: '@alice', storagePath: '/data/alice', closedByClient: true);

// How the client reaches its atServer, and the atDirectory that says where.
final lookUps = secureSocketLookUps();
final atDirectory = CacheableSecondaryAddressFinder('root.atsign.org', 64);

// Log in: a client on keys the app already holds. It comes back online,
// offline or refused, and says which; offline it serves its local store.
final client = await Atsign('@alice').open(
    keys: FileAtKeysIo(filePath: (_) => '/keys/@alice_key.atKeys'),
    storage: storage(),
    preference: AtClientPreference(posture: PqPosture.pqActive)..namespace = 'todos',
    lookUps: lookUps,
    secondaryAddressFinder: atDirectory);
client.connection.current;                  // online | offline | refused
client.connection.current.cause;            // why it is not online
client.connection.changes.listen((state) => print(state));
await client.connection.awaitOnline();      // wait, with a budget

// Onboard: activate a newly registered atSign with its CRAM secret. The
// keys it mints land in `keys`, and the client opens on them.
final owner = await Atsign('@alice').activate(
    cramSecret: secret, keys: keys, storage: storage(), preference: preference,
    lookUps: lookUps, secondaryAddressFinder: atDirectory);

// Enroll: ask the atSign's owner to approve this app. The request is filed
// in `keys` as pending, so a restart resumes it rather than repeating it.
final pending = await Atsign('@alice').enroll(otp: otp, app: 'todos',
    device: 'phone', namespaces: {'todos': 'rw'}, keys: keys,
    preference: preference, lookUps: lookUps,
    secondaryAddressFinder: atDirectory);
final enrolled = await pending.client(preference,
    storage: storage());                                 // waits for approval
final resumed = await Atsign('@alice').resumeEnrollment(keys: keys,
    preference: preference, lookUps: lookUps,
    secondaryAddressFinder: atDirectory);

// Approve, from an enrolled client: the atSign's roster and passcodes.
final requests = await owner.enrollments.pending();
print(requests.first.apkamKeysExpiryDuration);  // the key expiry it asks for
final approved =
    await owner.enrollments.approve(requests.first.enrollmentId!);
print(approved.expiresAt);                      // when it now expires
owner.enrollments.requests.listen((request) => print(request.appName));
final passcode = await owner.enrollments.otp();

// An app that keeps one current client for its screens makes it so.
AtClientManager.getInstance().use(client);
```

Four things are the platform's to supply, and every verb takes them the
same way; at_client_cli and at_client_flutter supply each for their apps.
**`keys:`** is where the atSign's keys live (`FileAtKeysIo` or the
Flutter keychain), and it must outlive the process, since a client files key
material there that exists nowhere else; **`storage:`** is the client's
local store, each
backend from its own import (`HiveAtClientStorage` from
`package:at_client/hive.dart`, `SqliteAtClientStorage` from
`package:at_client/sqlite.dart`, `InMemoryAtClientStorage` from
`package:at_client/memory.dart`); **`secondaryAddressFinder:`** is the
atDirectory that says where the atServer is (`CacheableSecondaryAddressFinder`
natively); and **`lookUps:`** is how the client reaches its atServer. The last is an `AtLookUpFactory`, a function
that builds every connection the client opens - its own, its sync's, its
monitor's - so a transport or a proxy convention is chosen once:

```dart
import 'package:at_client/at_client_io.dart';
import 'package:at_client/hive.dart';

final client = await Atsign('@alice').open(
    keys: FileAtKeysIo(filePath: (_) => '/keys/@alice_key.atKeys'),
    storage: HiveAtClientStorage(atSign: '@alice', storagePath: dir, closedByClient: true),
    preference: AtClientPreference(posture: PqPosture.pqActive)..namespace = 'todos',
    secondaryAddressFinder: CacheableSecondaryAddressFinder('root.atsign.org', 64),
    lookUps: secureSocketLookUps(
        config: SecureSocketConfig()..pathToCerts = '/certs'));
```

`lookUps` builds every connection the client opens. `secureSocketLookUps`
connects with TLS on TCP, taking a `SecureSocketConfig` and an `onConnect`
run on each new connection before anything else. Behind a proxy that routes
on the atSign, set the preference's `rootDomain` to `proxy:<host>` and its
`rootPort` to the proxy's port, and give the address finder the same two:
at_lookup then sends `from:<atSign>` first on every connection itself, so
`onConnect` must not send it too. A factory of your own can hand
back any `AtLookUp`.

Every client keeps local storage, even if only in memory: `storage` is
required, and `InMemoryAtClientStorage` keeps nothing on disk.
End-to-end-encrypted values are stored in local storage as their ciphertext,
never in the clear. A backend of your own
needs types at_client doesn't export, so raise a
[feature request](https://github.com/atsign-foundation/at_client_sdk/issues)
for it.

When a verb cannot go on, it says why:

- **Keys it cannot use.** `open` reads `keys` first, and keys it cannot use
  throw `AtKeysUnusableException` before anything is written or any
  connection is opened. Its `cause` says why: `absent`, `unreadable`,
  `noAuthenticationKeypair`, `anotherAtsign`, `pendingEnrollment` (thrown as
  `AtEnrollmentPendingException`, which `resumeEnrollment` picks up) or
  `noCredential` (thrown as `AtNoCredentialException`, as a denial, a cancel
  or an expiry leaves the keys).
- **An enrollment that ends.** `pending.client` waits for the manager's
  decision with no time limit unless given `approvalTimeout`; a wait that
  sees no approval within it throws `AtEnrollmentApprovalTimeoutException`,
  whose `lastPoll` says what the last poll found, and leaves the request
  pending, to be waited on again. A denial or the
  request's expiry removes the request from `keys` and throws
  `AtEnrollmentDeniedException` or `AtEnrollmentExpiredException`. If
  another wait removed the pending keys first, the approval files nothing
  and this one throws `AtEnrollmentCancelledException`. `resumeEnrollment`
  returns the one request a keys store holds, whatever app and device it was
  filed under, or null.
- **A connection it cannot make.** `connection.current.cause` says why a
  client is not online: `unattempted` before any verb has gone out; offline
  because the atServer is `unreachable` or the atDirectory has `noAtServer`
  for the Atsign; refused as `revoked`, `unauthenticated`,
  `invalidEnrollment`, `enrollmentNotApproved` or `enrollmentDenied`; or
  `stopped` once the client is stopped. `awaitOnline` returns at once on a
  refusal or on `noAtServer`, since waiting changes neither, and `attempt`
  tries once more. The first open of an Atsign on a device, with nothing
  held locally for its keys, throws `AtOpenRefusedException` on a refusal or
  `noAtServer` instead of handing back a client, since it would have
  nothing to serve.
- **A request from elsewhere.** `enrollments.requests` reports only a
  request notification its own Atsign sent; any other is dropped with a
  warning.

`Atsign.authenticatesAs(keys: ..., rootDomain: ..., lookUps: ...,
secondaryAddressFinder: ..., particulars: ...)` answers which enrollment a
keys store authenticates as without building a client, and
`Atsign.grantsHeldBy(...)`, taking the same arguments, answers the grants its
credential holds as `client.ownGrants()` does, writing nothing.
Flutter apps get the same verbs behind dialogs in
[`at_client_flutter`](../at_client_flutter); CLI apps get them behind
[`at_client_cli`](../at_client_cli)'s `CLIBase` and `at_activate` commands.

Every connection that authenticates names the app to its atServer; one that
does not, such as a public lookup or a proxy's preamble, sends no
clientConfig. Set `AtClientPreference.atClientParticulars.appName` and
`appVersion`; a client whose preference sets no `appName` is named after its
program file, or "unknown" where there is none, and logs a warning when it
starts.

`AtClientManager.setCurrentAtSign` and `fromAuthSession`, which built the
current client for the caller, are removed in 4.0: build the client with a
verb above and make it current with `use`.

## Collections

For the common "CRUD on typed, shareable records" use case,
`AtCollection<T>` ([`lib/src/collections/collections.dart`](lib/src/collections/collections.dart))
hides almost all of the AtKey / Metadata / notification-regex ceremony
behind a small set of verbs.

Sketch:

```dart
final todos = await atClient.collection<Todo>(
  'todos.my_app',            // fully-qualified namespace
  const Duration(days: 7),
  fromJson: Todo.fromJson,
  typeTag: 'Todo',           // wire-format identifier — required
);

final item = await todos.create(
  obj: Todo('write readme'),
  sharedWith: {'@bob'.toAtsign()},
);

item.obj.done = true;
await todos.update(item);

// Add @carol without rewriting the self copy:
await todos.updateSharedWith(item, {'@bob'.toAtsign(), '@carol'.toAtsign()});

await for (final e in todos.updates) {
  print('updated: ${e.id} by ${e.owner}');
}
```

A share reads the recipient's key from their atServer whenever this client
has no current copy of it, so it can need the network when the self copy
does not. With the atServer out of reach, `create(sharedWith: ...)` writes
the self copy and then throws a `CollectionOpException` naming each
recipient's copy it could not write. With an atServer that stops answering
mid-connection, that takes up to about a minute at the default
`networkTimeout`, and a call abandoned before then can still complete. The
item is listed, and nothing sends the share later. Catch
`CollectionOpException<T>`: its `item` is the item written, naming only the
recipients whose copies were written, so `updateSharedWith(e.item!, ...)`
retries the rest. Never retry with `create`, which would write a second
item. When the self copy itself cannot be
written, nothing else is: the exception names the self copy, and its
`results` list each recipient's copy as `OpNotAttempted`.

`update` / `delete` / `create` fire `CItemUpdated` / `CItemDeleted`
on the writing collection's event streams as soon as the local write
lands — no waiting for the network round-trip — so a UI using
`Query.watch()` redraws immediately. The same event re-fires on the
round-trip ~50–200 ms later (and ~10–30 ms excluding network transit
once fsync ships); `Query.watch`'s delta path is idempotent so the
second occurrence is invisible.

`AtCollection<T>` executes reads on-device by default, against a
local copy that the `at_client` SDK keeps current via real-time
sync with the atServer. Value-level filtering is always on-device
— records are end-to-end encrypted between atSigns, so the server
never sees plaintext to filter on.

A record this device cannot read yet, such as one sealed to a namespace key
it does not hold, fails `getItems()` with a `CItemReadException` naming the
record and why. `getItemsAsStream()` yields the same exception as an error
and goes on, so a listener with an `onError` handler lists the rest.

A composable `Query<T>` builder covers the common filter / sort /
paginate / aggregate patterns:

```dart
final overdue = todos.query()
    .where((t) => !t.obj.done)
    .where((t) => t.obj.due.isBefore(DateTime.now()))
    .orderBy((t) => t.obj.due)
    .thenBy((t) => t.obj.title)   // tiebreak within same due date
    .limit(20);

final list = await overdue.get();     // one-shot List
final live = overdue.watch();         // Stream<List<CItem<Todo>>>

final openCount = await todos.query().where((t) => !t.obj.done).count();
final byOwner   = await todos.query().groupBy<Atsign>((t) => t.owner);
```

Queries are immutable values — build once, store, pass, `get()` or
`watch()`. `watch()` does incremental delta maintenance for
non-paginated queries (single-item read on each event, not a full
re-scan). For ad-hoc pipelines outside the builder's vocabulary,
`getItemsAsStream().where(...)` remains supported as an escape
hatch.

For typed, introspectable predicates that a future indexed
executor can push down to a secondary index, declare `PathField`s
on your domain type and use `wherePath`:

```dart
abstract class $Todo {
  static final done = PathField<bool>(
    path: ['obj', 'done'],
    extract: (item) => (item.obj as Todo).done,
  );
  static final due = PathField<DateTime>(
    path: ['obj', 'due'],
    extract: (item) => (item.obj as Todo).due,
  );
}

final overdue = await todos.query()
    .wherePath($Todo.done.eq(false))
    .wherePath($Todo.due.lt(DateTime.now()))
    .get();
```

Multi-level parent → children → grandchildren joins use
`watchWithTree`:

```dart
final stream = posts.query().watchWithTree([
  SubSpec<Comment>(
    subName: 'comments',
    subDefaultExpiration: const Duration(days: 30),
    subFromJson: Comment.fromJson,
    subTypeTag: 'Comment',
    children: [
      SubSpec<Reply>(
        subName: 'replies',
        subDefaultExpiration: const Duration(days: 30),
        subFromJson: Reply.fromJson,
        subTypeTag: 'Reply',
      ),
    ],
  ),
]);
// → Stream<List<TreeNode<Post>>> — branches['comments'] holds
//   per-comment TreeNodes whose own branches['replies'] hold
//   per-reply TreeNodes.
```

Timer-driven events for items written with `availableAt`
(scheduled visibility) and `expiresAt` (TTL):

```dart
// Fires when each scheduled item becomes visible.
todos.availableEvents.listen((e) {
  print('Item ${e.id} just became available');
});

// Fires `leadTime` before each item expires — useful for
// reminder UIs that need to nudge the user before the atServer
// expires the record.
todos.expiringSoonEvents(leadTime: const Duration(minutes: 30))
    .listen((e) {
  print('Item ${e.id} expires at ${e.expiresAt}');
});
```

Read receipts ship built-in — one call on each side, no
app-level bookkeeping:

```dart
// Reader side: idempotent, no-op on self-owned items.
await incomingItem.markReadByMe();

// Owner side: who has read this? Maintained live via events.
final readers = await myItem.readBy;   // Future<Set<Atsign>>
todos.readReceipts.listen((e) => print('${e.from} read ${e.id}'));
```

Sub-collections are `AtCollection<U>` instances scoped to a parent
`CItem` — comments on a blog post, line-items on an invoice — with
opt-in cascade-delete:

```dart
final comments = posts.subCollection<Comment>(
  parent: post,
  subName: 'comments',
  defaultExpiration: const Duration(days: 30),
  fromJson: Comment.fromJson,
  typeTag: 'Comment',
);
await comments.create(obj: Comment('nice one'), sharedWith: {/* … */});

await posts.delete(post, cascade: true);   // removes comments too
```

Worked examples (Dart / CLI):

- [`example/bin/collections_primitives.dart`](example/bin/collections_primitives.dart)
- [`example/bin/collections_domain_objects.dart`](example/bin/collections_domain_objects.dart)
- [`example/bin/collections_generic.dart`](example/bin/collections_generic.dart)
  (polymorphic types)
- [`example/bin/collections_binary.dart`](example/bin/collections_binary.dart)
  (`Uint8List`)
- [`example/bin/collections_subcollections.dart`](example/bin/collections_subcollections.dart)
  (parent + sub with cascade)
- [`example/bin/collections_todos.dart`](example/bin/collections_todos.dart)
  (full interactive TUI)

For Flutter, the canonical reference app is
[`../at_client_flutter/example/todos`](../at_client_flutter/example/todos)
— same feature set as `collections_todos.dart` above, rendered
through the mobile / desktop widget stack the way a shipping app
would use it.

**Item ids.** An id you supply is folded to lower case. A new item's id,
whether from `create` or from `upsert` of an id not yet held, must then be 1
to 64 characters of a-z, 0-9, `-` and `_`, starting with a letter or digit.
No id may be empty or hold `.`, `:`, `@`, whitespace or a control
character, and none may start with `_` when it is written. A refused id
throws `ArgumentError` before anything is written, and an id you leave out
of `create` is a random 8-character one.

**Key-length note.** An atServer key is at most 248 characters, and the
cached copy a recipient's atServer keeps at most 255. An Atsign is at most
56 characters including its `@`. The longest shape an item's key takes is
that cached copy, `cached:<other>:<itemId>.<composedNs>@<self>`, whose
wrapper is 120 characters when both Atsigns are that long, leaving 135 for
`<itemId>.<composedNs>`. `subCollection(...)` caps `composedNs` at 128
characters with an `ArgumentError` at construction, so an 8-character
generated id fits while each Atsign is at most 55 characters with its `@`.
An Atsign of emoji takes up to 111 UTF-16 code units, so no fixed cap
covers every pair; a key that does not fit is refused when it is written.
Plenty of room in practice: with 1-char collection / sub-collection names
and a 15-char application namespace, the ceiling is **11 levels (root + 10
nested sub-collections)**.

## Notifications: where replay starts

When a client's notification service connects, it asks its atServer for the
notifications sent since a start point. `AtClientPreference.notificationReplay`
chooses that point. The service reads it once, so set it before the client's
notification service first connects.

```dart
final preference = AtClientPreference()
  ..namespace = 'telemetry'
  ..notificationReplay = const NotificationReplay.connect();
```

| Policy                                   | Replays from                                                                                           | Suits                                                     |
| ---------------------------------------- | ------------------------------------------------------------------------------------------------------ | --------------------------------------------------------- |
| `NotificationReplay.resume()` (default)  | the last notification this client's storage holds, or the service's creation when it holds none       | messages sent while the client was stopped                |
| `NotificationReplay.connect()`           | the service's creation, so nothing sent before it                                                      | live data, where a sample missed across a restart is better dropped |
| `NotificationReplay.window([within])`    | the later of the last notification the storage holds and `within` before now (an hour by default)     | a backlog of at most `within`, even on a first run        |
| `NotificationReplay.full()`              | everything the atServer still holds, on every start                                                    | rebuilding state from the whole retained backlog          |

No policy replays a notification the atServer no longer holds: each expires,
by default 15 minutes after `NotificationService.send` sent it, or 24 hours
after `notify` did, unless the sender chose otherwise (`send`'s `expiration`,
`NotificationParams`' `notificationExpiry`). `resume` and `window` carry
their start across a restart only when the client's storage does: on
in-memory storage, `resume` behaves as `connect`, and `window` replays the
same window on every start. Notifications are not a history, so keep history
in records. `fetchOfflineNotifications` is deprecated in favour of this
setting; setting it to false selects `connect`.

A notification goes only to the subscriptions there when it arrives, and the
start moves past it either way. So a client that must see what is replayed
subscribes before the listener starts: set `monitorAutoStart` to false,
subscribe, then call `notificationService.startListening()`.

Within one run, the service delivers a notification once per sender and id,
remembering the last 1024. A replay of one already delivered is dropped
quietly. One that reuses an id with another key or timestamp is logged at
`warning` and reported on `notificationService.droppedEvents`, with
everything else the service gives up on, such as a notification it cannot
decrypt. A dropped notification is otherwise indistinguishable from one
never sent, so an app that must know listens there.

The notifications and RPC examples, and the collections examples other
than the todos app, take `--replay`, and the notifications example shows
the difference
([`example/README.md`](example/README.md#notifications)). The dockerstats
subscriber and the Flutter dockerstats dashboard run `connect`, since they
show live samples.

## Verifying a signed envelope offline

`verifySignedEnvelope`, which is experimental, checks an application
envelope from `wrapAndSign` against the `_apsk` its signer's enrollment
published, held as a `PublishedApsk`, with no `AtClient`, network or clock.
It returns `EnvelopeVerified`, naming the key, algorithm and key status, or
`EnvelopeRefused`, naming an `EnvelopeRefusal` and a reason. Read envelope
text with `SignedEnvelope.parse(text, maxLength: ...)`, and fetch the
`_apsk` with `fetchPublishedApsk` or hold one read earlier.

```dart
final signer = AtClientEnvelopeSigner(atClient);

// Signing, as this client's enrollment:
await signer.publishPublicSigningKey();
final text = await signer.wrapAndSignAndJsonEncode({'reading': 21.5});

// Verifying, as an envelope expectedSigner signed:
final envelope = SignedEnvelope.parse(text, maxLength: 64 * 1024);
final enrollmentId = envelope.signerEnrollmentId;
if (enrollmentId == null) return; // nothing to check it against
final apsk = await signer.fetchPublishedApsk(expectedSigner, enrollmentId);
switch (await verifySignedEnvelope(envelope, signer: apsk)) {
  case EnvelopeVerified(issuerConfirmed: true, :final kid):
    print('signed with $kid: ${envelope.payload}');
  case EnvelopeVerified():
    print('refused: it names no Atsign');
  case EnvelopeRefused(:final refusal, :final reason):
    print('refused, ${refusal.name}: $reason');
}
```

Fetch the `_apsk` under the Atsign you expect, never under the one the
envelope names: anyone's envelope verifies against their own `_apsk`. An
envelope that names no Atsign, as at_client 4.0.0 signed them, verifies
with `issuerConfirmed` false. That shows only that a key the fetched `_apsk`
lists signed it, and anyone can list another Atsign's key in their own
`_apsk`, so the sample refuses it. Read `payload` only once the envelope
verifies. An envelope carries no time and no audience, so the same text
verifies again later and for anyone: put what the app needs, such as a
timestamp, a nonce or the intended reader, in the payload and check it.
`parse` and `fetchPublishedApsk` throw an `AtException` for text they
refuse, an enrollment id that names no `_apsk`, and a key the atServer has
withdrawn.

A client that has just opened can sign with a key its start-up has filed
but not yet published. Calling `publishPublicSigningKey` first, as the
sample does, publishes what the client's keys hold, and does nothing when
that is already there.
[`example/bin/verify_envelope.dart`](example/bin/verify_envelope.dart) signs
an envelope, fetches its signer's `_apsk` from the atServer, verifies it,
and shows the same envelope with its payload changed refused as
`badSignature`.

`selectEnvelopeKey` makes the same checks without the signature. In tests,
`TestEnvelopeSigner`, from the platform package's `testing.dart`, signs
offline and gives the `PublishedApsk` that verifies it.

## Crypto providers

By default, encrypted writes use the built-in legacy Atsign encryption
provider. Apps that need their own encryption configure
`AtClientPreference.crypto` with a `CryptoConfig` listing one or more
`CryptoProvider` instances. The SDK records the provider's id in the record's
`appMetadata.providerId` and uses it to route future decrypts back to the same
provider. `appMetadata` is the wire field for this: the SDK owns `providerId`
(routing) and `isEncrypted`; any entries a provider adds to
`appMetadata.additional` are provider-owned, opaque to the SDK, and visible to
the atServer as plaintext metadata. No such entry may be named `providerId`,
the key the routing id is written under.

A `CryptoProvider` implements three members. Everything the one below needs
arrives per call via `CryptoContext` (the client) and the `AtKey`; a provider
that keeps per-client state needs an instance per client, since one instance
serves every client whose config holds it:

```dart
class DemoCryptoProvider extends CryptoProvider {
  static const providerId = 'demo-v1';

  @override
  String get id => providerId;

  @override
  Future<String> encrypt(
      CryptoContext context, AtKey atKey, String plaintext) async {
    // The SDK stamps providerId + isEncrypted for you. Carry anything decrypt
    // needs (an IV, a key id, a format version) in appMetadata.additional.
    atKey.metadata.appMetadata =
        AppMetadata(providerId: id, additional: {'format': 'demo'});
    return 'demo:$plaintext';
  }

  @override
  Future<String> decrypt(
      CryptoContext context, AtKey atKey, String ciphertext) async {
    // Read back what encrypt stored, if you need it.
    final _ = atKey.metadata.appMetadata?.additional?['format'];
    return ciphertext.replaceFirst('demo:', '');
  }
}

final preference = AtClientPreference()
  ..crypto = CryptoConfig(
    defaultProviderId: DemoCryptoProvider.providerId,
    providers: [DemoCryptoProvider()],
  );
```

`plaintext`/`ciphertext` are opaque strings — for binary records (`putBinary`)
a `Base2e15`-encoded string, so treat them as bytes, not text. Throw an
`AtException` subclass (`AtEncryptionException` / `AtDecryptionException`) on
failure. Supply a fresh provider instance per client only if your provider
holds per-client state.

Per-write provider overrides use `PutRequestOptions.cryptoProviderId`;
notification overrides use `NotificationService.send(..., cryptoProviderId:)`
or `NotificationParams.cryptoProviderId`. For a runnable end-to-end example,
see [`example/bin/custom_crypto_provider.dart`](example/bin/custom_crypto_provider.dart).

For compact examples of provider registration and per-write overrides, see
[`example/bin/custom_crypto_provider.dart`](example/bin/custom_crypto_provider.dart),
[`test/at_client_impl_test.dart`](test/at_client_impl_test.dart) and
[`test/put_request_test.dart`](test/put_request_test.dart). For notification
provider selection, see
[`test/notification_service_test.dart`](test/notification_service_test.dart).
For lazy-provider recovery behavior, see
[`test/crypto_runtime_test.dart`](test/crypto_runtime_test.dart).

## Post-quantum cryptography

`at_client` can run every path an adversary could record today — data
shared between atSigns, an atSign's own data, and the secrets an enrollment
approval hands a new device — under post-quantum key establishment, and
authenticate with a post-quantum signature. It is opt-in per client, through
the preference's **posture**, which is fixed at construction:

```dart
final preference = AtClientPreference(posture: PqPosture.pqActive)
  ..namespace = 'todos';
```

A new app names `pqActive`. An app built on 3.x moves in two steps,
as [the rollout ladder](#the-rollout-ladder-and-why-it-is-a-ladder)
describes.

### The goals

- **Close the harvest-now, decrypt-later hole.** Anything recorded off the
  wire or off an atServer today — shared records, an atSign's own records,
  and the secrets handed to a newly approved device — is established under
  post-quantum key exchange, so a quantum computer later cannot open it.
  Authentication moves to a post-quantum signature for the same reason.
- **Lose nothing.** Every capability the SDK has — encrypt for another
  atSign, encrypt for another client of your own atSign, enroll a device,
  revoke one — works the same way under post-quantum keys.
- **Every app upgrades on its own schedule.** No flag day. Each record
  carries the id of the scheme that wrote it, a client keeps every older
  scheme it ever read, and a writer only ever uses a scheme every reader of
  that record supports. Upgrading adds read capability and takes nothing
  away.
- **Crypto-agility.** Algorithms are named, not assumed: the X-Wing hybrid
  today, pure ML-KEM-1024 beside it, and whatever comes next drops in as
  another provider without a migration of stored data.

### The rollout ladder, and why it is a ladder

The default posture moves one stage at a time: to `pqReady` in a 4.x
release after 4.0.0, and to `pqActive` at 5.0.0. An app that names no
posture rides the default; an app can name a later stage at any time, or
name `legacy` to stay put.

| `at_client` | Default posture      | A client that names no posture                                                                                  |
| ----------- | -------------------- | --------------------------------------------------------------------------------------------------------------- |
| 3.x, 4.0    | `PqPosture.legacy`   | Byte-for-byte the pre-posture SDK: RSA authentication, legacy encryption, no post-quantum startup, reads no post-quantum data |
| later 4.x   | `PqPosture.pqReady`  | ML-DSA-65 authentication, publishes its key package and namespace keys, **reads** post-quantum data, still **writes** legacy so every peer can read it |
| 5.x         | `PqPosture.pqActive` | Writes post-quantum by default and refuses a legacy write                                                       |

The order follows from the one invariant above: a record may only be
written in a scheme every reader of it supports. So the whole population of
clients has to be *able to read* post-quantum data (`pqReady`) before any
client *writes* it by default (`pqActive`), and the stage that adds the
reading has to be rolled out before the stage that changes the writing. Two
stages give every app one release to become a reader and another to become
a writer, with the SDK's default carrying apps that never think about it.
Legacy key material is still minted at every stage, because when an atSign
can stop holding it is a question about every client of that atSign, not
about one build.

**You do not have to wait for the default to move.** The stages are
postures, and a posture is a construction-time choice, so an app names the
stage it wants:

```dart
// Reads post-quantum data, authenticates with ML-DSA-65, writes legacy
// until every reader of your namespaces has done the same.
final ready = AtClientPreference(posture: PqPosture.pqReady)..namespace = 'todos';

// Writes post-quantum by default and refuses legacy writes: for a
// deployment whose every client already runs pqReady or later.
final active = AtClientPreference(posture: PqPosture.pqActive)..namespace = 'todos';
```

An app built on 3.x, whose data is legacy-encrypted, takes two steps:
rebuild it with `PqPosture.pqReady` and roll that out to every client,
then rebuild it with `PqPosture.pqActive` and roll that out. A new app
has no legacy readers and starts at `pqActive`. A posture is a floor for
what a client drives, never a downgrade of what its atSign already holds.

A client also has a floor of its own, and runs at the higher of the two: a
keyfile holding a namespace key's private sets `pqReady`, and an active
ML-DSA-65 data signing key sets `pqActive`. A client configured below its
floor logs a warning and is raised to it on authentication, the data signing
key, and reading and writing post-quantum. It seeds no namespace keys and
mints no signing root that its configured posture would not, and its other
settings, `disallowLegacyEncryption` among them, stay as configured.

| Posture                      | Authentication                                                       | Data written                                    | Reads post-quantum data                                   |
| ---------------------------- | -------------------------------------------------------------------- | ----------------------------------------------- | --------------------------------------------------------- |
| `PqPosture.legacy` (default) | RSA-2048 APKAM                                                       | legacy encryption                               | no: a record sealed to a namespace key is refused         |
| `PqPosture.pqReady`          | ML-DSA-65 APKAM; publishes a key package and the atSign's namespace keys | legacy encryption, so pre-quantum peers read it | yes                                                       |
| `PqPosture.pqActive`         | ML-DSA-65 APKAM and an ML-DSA-65 data signing key                    | post-quantum by default; legacy writes refused  | yes                                                       |

What each posture switches on:

- **The `nskey` data path.** Each namespace an atSign owns gets a
  key-establishment keypair, published as an APKAM-signed advertisement
  (`public:__nskey.<namespace>@<atSign>`). A writer establishes a content key
  to the recipient's namespace key and encrypts the record with AES-256-GCM;
  a reader that holds the namespace key's private half opens it. A sender
  follows whatever the recipient advertised, ordered by
  `AtClientPreference.sealsToKeyAlgorithms`. The X-Wing hybrid (ML-KEM-768 +
  X25519) is the default; pure ML-KEM-1024 is selected with
  `keyEstablishmentAlgorithms` and `sealsToKeyAlgorithms` (see
  [ML-KEM-1024 beside or instead of X-Wing](#ml-kem-1024-beside-or-instead-of-x-wing)),
  and every build opens both.
- **Writing in an atSign's own namespace.** Each value is encrypted under a
  key of its own, derived from the content key and a fresh salt. A write to
  the client's own Atsign is sealed to the published namespace key, verified
  as a share's is, whether or not this client holds its private, so programs
  enrolled for different namespaces on one Atsign can write to each other.
  Own post-quantum data therefore rests, as a share does, on the
  advertisement the atServer serves. A
  client without that private cannot read back what it wrote after a
  restart (within the same process it still can, from memory, so a read-back
  test there proves nothing), and a program that needs a value back later
  keeps its own copy.
  `ensureReachable` reports `holdsPrivate`, but publishes a key itself when
  none is there and the client seeds, so call it only for a namespace this
  program is meant to own; for another program's namespace, `canSealTo`
  says whether a write can be sealed, and reading back is not assumed. A
  reader on 4.1.0-rc.1 or earlier cannot open a value whose content key is
  filed beneath its namespace key's level, as a narrow writer files it;
  4.1.0-rc.2 and later can. A write that names no namespace key
  is sealed to the most specific key advertised from its start level upward,
  whether or not this client holds that key's private. `sealToNamespace` on
  a write to the client's own Atsign requires that one namespace, as for a
  share below: it is sealed to the Atsign's key there, never a broader one, and with no
  key there it throws `NamespaceKeyUnavailableException`, or uses legacy
  encryption where `allowLegacyCryptoFallback` allows. A daemon on the
  client's own Atsign that advertises no `<device>.sshnp` key then gets
  legacy rather than a value sealed to the broader `sshnp` key.
- **Sharing.** A share is sealed to the most specific namespace key the
  recipient advertises for the key's whole name: `x.notes.todos.demos` goes
  to the recipient's `notes.todos.demos` key if it has one, else its
  `todos.demos` key, else its `demos` key. The levels are looked up in one
  batch. A found key is reused for 15 minutes, and a level found missing is
  not asked about again for 30 seconds. `PutRequestOptions.sealToNamespace`,
  or `sealToNamespace` on a notification, requires one namespace instead,
  and `CryptoRuntime(atClient).canSealTo(recipient, namespace)` says whether
  a share can be sealed to the recipient's key there, answering false with a
  warning when it cannot tell. To ask whether an Atsign advertises a key at a
  namespace, application code calls
  `CryptoRuntime(atClient).advertisesKeyAt(atSign, namespace)`, which asks
  the atServer each time. For another Atsign it answers false only where no
  key is published there, and throws when it cannot tell; for the client's
  own, an advertisement that does not verify also answers false. When nothing
  fits, the share throws `NamespaceKeyUnavailableException`, or uses legacy
  encryption where `allowLegacyCryptoFallback` allows; it is never sealed to
  a broader key than a required namespace. A program serving a mixed fleet,
  such as daemons only some of which advertise `<device>.sshnp`, runs
  `PqPosture.pqActive.copyWith(disallowLegacyEncryption: false)` with
  `allowLegacyCryptoFallback` and requires each daemon's namespace. It can
  instead run `pqReady` with `allowLegacyCryptoFallback`, ask
  `advertisesKeyAt`, and send with `sealToNamespace` where the answer is
  true; true says a key is published there, not that this client's
  `sealsToKeyAlgorithms` can use it. Where the call throws, it holds the send
  and asks again; a failure to verify lasts until the recipient publishes
  again. A share with `sealToNamespace` and no `cryptoProviderId` is sealed
  with the namespace-key provider, `symmetricAesGcmCryptoProviderId`,
  wherever the client's config registers it, as `pqReady` and above do, and
  is refused, naming the posture or the config, where it does not.
- **Writing from a narrower grant.** At `pqActive`, a client that seeds
  namespace keys but may not write at the level of the key it seals to,
  such as one holding `pump.dev.x.atsc:rw` sharing with a service keyed at
  `dev.x.atsc`, files the content key at its own grant instead, for a share
  and for a write to its own Atsign alike. A write no grant lets it file
  throws `ContentKeyFilingRefusedException`, which no legacy fallback takes.
  Upgrade readers first: a reader on 4.1.0-rc.1 or earlier cannot open such
  a value.
- **What a client's own grants cover.** `await client.ownGrants()` gives
  the grants of the credential a client authenticates with: `isPrimary` for
  its Atsign's own keys, which answer `*: rw` and `__manage: rw`, and the
  namespaces and access its enrollment holds. It throws an `AtException`
  when it cannot tell, or `StoppedException` when a stopped client must ask
  its atServer. `grantCovering(grants, key)` answers which of those grants
  covers a key, with its Atsign, and the access it gives:
  `grantCovering((await client.ownGrants()).namespaces, 'x.sshnp@alice')`.
- **A write right after opening.** A client's start-up publishes its
  namespace keys after `open` returns. A write to the client's own atSign
  that finds no key while start-up is still to publish one for its
  namespace waits for it, up to 30 seconds, then throws
  `NamespaceKeyUnavailableException` naming the key, with start-up's reason
  when it could not publish it. A write made with no atServer reachable does
  not wait, and nor does a share. A write that finds the key published but
  holds no private for it does not wait for one.
- **What start-up did.** `AtClientImpl.retrofitOutcomeOf(client)` says, as
  soon as the client opens, whether its enrollment was replaced by one with
  a stronger authentication key, and if not, why.
  `client.pqBootstrap.startupReport` completes when start-up ends, with how
  it ended, that outcome, the algorithms of the signing keys the enrollment
  holds, and `ownKeysLinked`, which a program that needs its keys linked
  requires to be true. Bound the wait yourself, with `timeout`. Whether a
  namespace key is published and held is `ensureReachable`'s answer.
- **Who mints a namespace key.** Only an enrollment carrying a key package
  mints one, and it conveys the private to the namespace's other enrollments
  before publishing it. A client on the primary enrollment mints nothing,
  and `ensureReachable` answers `AtReachability.noKeyPackage`.
- **Rotation.** A content key is replaced once it is a year old, and a
  namespace key once its generation is a year old; `CryptoConfig`'s
  `ckRotationPolicy` and `nskeyRotationPolicy` change that. The first write
  under a content key after a restart does not ask its policy, so a program
  that writes to a destination once per run keeps its content key.
  `CryptoConfig.nskey` and `CryptoConfig.readsNskeyWritesLegacy` hand
  `ckRotationPolicy` to their `CkManager`; on a hand-built config the SDK does
  not read it. A revocation rotates the namespace keys the revoked enrollment
  held, and a content key a client shares is replaced by a fresh one on its
  first write after it holds the new generation.
- **OpenSSL.** On macOS (Homebrew) and Linux, where OpenSSL 3's libcrypto is
  installed, wherever `AT_CHOPS_LIBCRYPTO_PATH` points, or on the platforms
  `openssl3` supports when the app depends on it (at_chops 3.11.0 or later), value
  AES-256-GCM runs through it, and X-Wing does too with OpenSSL 3.5.1 or later.
  Elsewhere both are pure Dart, and each opens what the other wrote.
- **Post-quantum enrollment.** Under `pqReady` or `pqActive`,
  `Atsign.enroll` submits a request that advertises a key package, and the
  approving client (`client.enrollments.approve`) seals the atSign's secrets
  to it instead of wrapping them with RSA; `enroll(keyExchangeMode: ...)`
  overrides that per request. A `legacy` client cannot approve such a
  request and refuses before anything reaches the atServer.
- **ML-DSA-65 authentication.** The enrollment's APKAM keypair is ML-DSA-65,
  filed as typed material in the keys store while the flat legacy fields are
  left as they were. A client whose posture asks for a stronger
  authentication key than its enrollment holds re-enrolls itself at its
  first start and comes up on the new enrollment. This needs an atServer
  that verifies ML-DSA signatures; a `legacy` client makes no such demand
  unless its key material raises it to a floor.
  The new enrollment receives no namespace keys from an approval, so it asks
  the atSign's other enrollments for them, and only one online at the time
  can answer. On an atSign that has published any namespace key, enroll a
  device at the posture its app runs at, `pqReady` or above, so that its
  approval conveys the namespace keys.
- **Signed advertisements and key packages.** Everything a peer relies on
  is carried in a signed envelope and verified before use; the signing keys
  chain to a per-atSign signing root that only fully privileged
  enrollments hold.

**atServer version.** Minting a namespace key or a signing root needs
atServer 3.16.2 or later. Each mint takes a lock. The client holding a
namespace key's lock deletes it when its turn ends without an error and at
least 60 seconds of the lock's lease are left; otherwise its ttl releases it:
two minutes for a namespace key, plus a budget for each enrollment a mint
conveys to, up to 15 minutes. The root's
lock, 15 seconds, is released only by its ttl. An older atServer keeps an
expired lock until its expiry sweep, up to about ten and a half minutes, and
refuses another mint or rotation of the same key until then. The client
doesn't check the version.

`pqActive` is for a deployment that controls every client of its
namespaces and has seeded them: a destination with no published namespace
key is refused rather than written with the legacy provider. Set
`preference.namespace` under it: a client whose enrollment is granted `*`
holds a namespace key only for that namespace, so with none set it has none
to write with. A device's first write in a namespace needs the atServer,
which seeds or conveys that namespace's key, and a share needs it whenever
the client holds no current copy of the recipient's key. Once a device has
written in a namespace, it goes on writing there offline, across restarts.
The design,
the acceptance catalogue and the decision log are under
[`docs/projects/pq/`](../../docs/projects/pq/design.md).

### ML-KEM-1024 beside or instead of X-Wing

X-Wing is the default key-establishment algorithm. Pure ML-KEM-1024 is
CNSA 2.0's parameter set. Used alone it has no hedge against ML-KEM falling
to classical cryptanalysis, which X-Wing's X25519 half gives, and it always
runs in pure Dart, even where X-Wing goes through OpenSSL. Two lists on the
preference choose between them:

- `keyEstablishmentAlgorithms` is what this Atsign mints and advertises, in
  this client's key package and in the namespace keys it seeds, so it is
  what peers can seal to.
- `sealsToKeyAlgorithms` is this client's preference when it seals,
  strongest first. A sender uses the first algorithm on its own list that the
  recipient offers, so the sender chooses among what the recipient
  advertises. The default list is X-Wing, then ML-KEM-1024.

Both are deployment choices rather than rollout stages, so they go on the
preference beside the posture. Neither changes anything at
`PqPosture.legacy`, where the post-quantum start-up does not run, unless
the client's keys hold post-quantum material: that raises it to a
post-quantum posture, and the lists apply there. The
examples here run at `PqPosture.pqActive`, where new writes seal to
namespace keys and so meet the refusals described below; at `pqReady`,
writes stay on the legacy provider by default.

**Offer both, and let each sender choose.**

```dart
final preference = AtClientPreference(
  posture: PqPosture.pqActive,
  keyEstablishmentAlgorithms: [
    SecretSharingAlgos.xWing,
    SecretSharingAlgos.mlKem1024,
  ],
)..namespace = 'todos';
```

The Atsign then offers both. A peer on the default settings goes on sealing
to it under X-Wing, and this client goes on sealing as the defaults do. A
sender that prefers ML-KEM-1024 lists it first:

```dart
final preference = AtClientPreference(
  posture: PqPosture.pqActive,
  sealsToKeyAlgorithms: [
    SecretSharingAlgos.mlKem1024,
    SecretSharingAlgos.xWing,
  ],
)..namespace = 'todos';
```

That sender seals under ML-KEM-1024 wherever the recipient offers it, its
own namespace included, giving up X-Wing's hedge there, and under X-Wing to
a recipient that offers only X-Wing.

- On an Atsign that already has X-Wing keys nothing is retired: the
  client's next start adds an ML-KEM-1024 key beside the X-Wing one.
- A device enrolled under these lists starts with only the first listed
  algorithm in its key package, and its first start adds the rest. Listing
  X-Wing first keeps that device reachable by every sender on the defaults
  meanwhile.
- Every client of the Atsign needs the same `keyEstablishmentAlgorithms`.
  One left on the defaults offers only X-Wing in its own key package, and a
  namespace key rotation it runs mints X-Wing alone, until a start of a
  client listing both adds ML-KEM-1024 back.

**ML-KEM-1024 only, the stricter option.**

```dart
final preference = AtClientPreference(
  posture: PqPosture.pqActive,
  keyEstablishmentAlgorithms: [SecretSharingAlgos.mlKem1024],
  sealsToKeyAlgorithms: [SecretSharingAlgos.mlKem1024],
)..namespace = 'todos';
```

- Once the Atsign offers only ML-KEM-1024, a peer on the default settings
  seals to it under ML-KEM-1024, and a peer that seals only to X-Wing is
  refused: its share throws `AtEncryptionException`.
- This client refuses any key that offers only X-Wing. A share to an Atsign
  that offers only X-Wing throws `AtEncryptionException`, and so does a
  write in this client's own namespace until that namespace key carries an
  ML-KEM-1024 key. A namespace key's private is not conveyed to another
  enrollment of this Atsign whose key package offers only X-Wing, and a
  warning names it. Keeping X-Wing second in `sealsToKeyAlgorithms` reaches
  all of these instead.
- On an Atsign that already has X-Wing keys, the client's next start adds
  an ML-KEM-1024 key to its key package and leaves the X-Wing key active and
  offered, so a peer on the default settings goes on sealing to it under
  X-Wing: narrowing the list does not retire a key. The namespace keys it
  seeds gain an ML-KEM-1024 key but keep offering X-Wing until a client whose
  list omits X-Wing rotates each (see **Rotation** above), so a peer on the
  default settings goes on sealing to them under X-Wing until then. A
  rotation mints only the rotating client's list, and keeps the earlier
  generation's private halves.
- To stop this enrollment's key package offering X-Wing, ask for its X-Wing
  key to be retired:

  ```dart
  import 'package:at_client/at_client_mixins.dart' show AtClientSecretSharing;

  await AtClientSecretSharing.forClient(atClient)
      .retireKeyEstablishmentAlgorithm(SecretSharingAlgos.xWing);
  ```

  It waits for the client's start-up to finish, then retires the key in the
  keyfile and in the published key package. Start-up adds the ML-KEM-1024
  key first, so the X-Wing key is not the enrollment's last active one by
  then. The wait has no bound of its own: a timeout on the call does not
  stop the retirement, which still happens once start-up finishes, and
  asking again is safe. The key stays listed as retired, so nothing new is
  sealed to it, and its private half is kept, so what was sealed to it
  still opens. It throws `StateError` while this client's
  `keyEstablishmentAlgorithms` names X-Wing, and for the enrollment's last
  active key. Any program on the same keyfile whose list names X-Wing adds an
  X-Wing key again at its next start, so the key stays retired only while
  every program on the keyfile omits X-Wing. A client already running on the
  same file or keychain keyfile holds a key another program retires or adds
  there within a minute, at its periodic sweep, without a restart; a client
  whose keys the atServer holds (`AtServerAtKeysIo`) holds it once it next
  changes its own keys, or at its next start. Until it holds the change,
  when the change moves the key the published key package is addressed at,
  its kpid, which is the first active key in algorithm order (X-Wing, then
  ML-KEM-1024), the client's secret requests still name its old key, and
  responders ignore them.
- To stop offering X-Wing before a namespace key's year is up, rotate it
  from a client with these lists, once every enrollment of the Atsign has
  started with them, since a namespace key's private reaches none whose key
  package offers only X-Wing:

  ```dart
  await NskeyRotation.forClient(atClient).rotateNamespaceKey('todos');
  ```

  It throws `StateError` while the namespace key's lock is held. Peers
  learn of the new generation when they next fetch the advertisement;
  `rotateNamespaceKey`'s dartdoc says how long they can go on sealing to
  the old one.
- Every client of the Atsign needs the same lists: one that still lists
  X-Wing adds an X-Wing key back to a namespace key at its next start.

What a start changes needs a client with a key package of its own that may
write in the namespace (see **Who mints a namespace key** above), and that
runs until its start-up is done: start-up goes on after `open` returns, and
a process that exits first leaves the rest to its next start. A start that
finds the namespace key's lock held, by any client of the Atsign, its own
earlier start included, adds nothing there. The lock lasts two minutes or
more from when it was taken, longer with more enrollments, and the next
start after that adds the key.
[`example/bin/ml_kem_1024.dart`](example/bin/ml_kem_1024.dart)
starts a client either way and prints the keys its Atsign advertises.

## Known traps in sync

Each of these is about sync pushing this device's own queued writes to its
atServer, in 4.0.x.

- **A write the atServer refuses for good leaves the queue.** A refusal as
  unauthorized, for an immutable record, an invalid key, an illegal argument
  or invalid syntax, or with a code at_commons does not list, drops the
  write with a severe log line, so the writes behind it still push. The
  device keeps its local change, which the atServer does not have, until a
  pull brings a change to that key. Nothing else tells the app: no sync
  result or progress event names the write, and `isInSync()` can then
  return true.
- **The atServer, not the device's access check, has the last word.** A
  write the device allows and the atServer refuses as unauthorized is
  dropped as above.
- **A write refused any other way stays queued and is sent with every
  batch.** That is a refusal with any other code, a write the atServer
  leaves out of its reply, or an answer sync cannot read. Held writes that
  fill a whole batch at the head of the queue hold up every write behind
  them, round after round.
- **A queued write whose record this device cannot read back stops each
  round when sync reaches it**, so no write behind it pushes.
- **A batch that fails as a whole ends the round.** Sync tries again the
  next time it runs (after a write, a notification, an app's `sync()` or
  its 30-second timer), with no backoff.
- **A held write keeps sync from catching up.** While it stays queued,
  `SyncService.isInSync()` returns false and
  `SyncService.waitUntilCaughtUp()` does not complete, so pass it a
  `timeout`.

### Planned for 4.1.x

Planned, not promised:

- A failure that may pass holds the write at the head of the queue, and
  the next push waits 5, 8, 13, 21, 34 and 55 seconds, then 60, with up to
  a tenth of random jitter. Pulls back off the same way, separately.
- After a batch fails as a whole, sync sends one write per batch until one
  is answered, so the write at fault is named.
- A write sync cannot send, such as one whose record this device cannot
  read back, leaves the queue with a severe log line.
- Sync events an app can listen to, the write a failure holds, and a call
  to discard a queued write while the device keeps its copy.
- Push batches sized in bytes, within the atServer's inbound buffer.
- `AtClient.put` measuring a value in UTF-8 bytes, as sync will push it.

## Further reading

- [atPlatform overview](https://docs.atsign.com/)
- [Getting started guide](https://docs.atsign.com/start/)
- [pub.dev package page](https://pub.dev/packages/at_client)
