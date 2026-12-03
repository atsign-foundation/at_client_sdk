---
name: at_client_skills-sdk
description: >
  Use this skill when a developer builds or upgrades a Dart or Flutter app on
  the Atsign Protocol with at_client_cli (CLI, daemon or server) or
  at_client_flutter, including upgrading to at_client 4.0. Covers onboarding
  (CRAM, atKeys files, keychain) and APKAM enrollment; opening, stopping or
  switching an AtClient and its connection state; sync and notification
  lifecycles; AtCollection<T>, CItem<T>, Query<T>, sub-collections, event
  streams, read receipts, wherePath and watchWithTree; NotificationService;
  AtRpc; headless agents and CLIs (CLIBase) and multiple agent instances;
  useRemoteAtServer; which pub.dev packages to add; unit tests without a live
  atServer; and AtCollection vs notifications plus SQLite. Warns against
  AtCollectionModel and the other APIs at_client 4.0 removed, the deprecated
  at_cli_commons and at_onboarding_cli, and at_common_flutter,
  at_backupkey_flutter, at_invitation_flutter, at_sync_ui_flutter and
  at_theme_flutter.
license: BSD-3-Clause
compatibility: Claude Code and any agentskills.io-compatible agent.
user-invocable: true
metadata:
  version: "1.4.0"
  last_modified: "Wed, 28 Oct 2026 00:00:00 GMT"
---

# atsign-dart-sdk Skill

> **Audience:** developers adding the Atsign Dart SDK (at_client 4.0) to their
> own Dart or Flutter app from pub.dev — not developers editing the SDK repo
> itself.

---

## 1. CRITICAL: Use the Modern Collection API

**Always use `AtCollection<T>`.** Never use `AtCollectionModel`.

```dart
// ✅ CORRECT — modern API, through the app's one platform package
import 'package:at_client_flutter/at_client_flutter.dart'; // CLI: at_client_cli
final todos = await atClient.collection<Todo>(
  'todos.my_app',
  const Duration(days: 7),
  fromJson: Todo.fromJson,
  typeTag: 'Todo',
);

// ❌ WRONG — removed in at_client 4.0; does not compile
class MyModel extends AtCollectionModel { ... }
```

at_client 4.0 removed the entire `AtCollectionModel` hierarchy
(`AtCollectionModel`, `AtJsonCollectionModel`, their factories and operations),
which 3.x had deprecated in favour of `AtClient.collection`.

> **If asked how to use `AtCollectionModel`:** do NOT show any
> `AtCollectionModel` code, even in a "before/removed" comparison. Show ONLY
> the `AtCollection<T>` pattern above, and state that at_client 4.0 removed
> `AtCollectionModel`, so code using it no longer compiles.

Read [references/01-deprecation-guide.md](references/01-deprecation-guide.md)
for the full migration table from old to new API, and everything else
at_client 4.0 removed.

---

## 2. Package Map

An app depends on **one platform package** and imports only its barrel. The
platform package re-exports at_client's API and supplies a working default for
everything that differs by platform (storage, transport, keys, logging).
Install with `dart pub add` — it resolves the latest compatible version:

| Use case                                   | packages to add                                                          |
| ------------------------------------------ | ------------------------------------------------------------------------ |
| Dart CLI / daemon / server / IoT           | `at_client_cli` (`CLIBase`, `CliKeys`, and all of at_client's API)       |
| Flutter app                                | `at_client_flutter` (the dialogs, the keychain, and all of at_client's API) |
| Onboarding, login, APKAM                   | the platform package: the `Atsign` verbs, `CLIBase`, or the Flutter dialogs |
| Raw cryptographic operations               | the platform package, plus `at_chops` (at_client 4.0 is on at_chops 3.7) |
| A platform package, or a program that passes every dependency itself | `at_client`, the platform-neutral core                 |

An app imports `package:at_client_cli/at_client_cli.dart` or
`package:at_client_flutter/at_client_flutter.dart`, and nothing else from the
SDK beyond any feature package it adds (`at_contact`, `at_policy`,
`at_telemetry`). An app never imports `at_auth`: `at_client` owns onboarding,
login and enrollment (see §11), and both platform packages re-export the one
at_auth type an app may want, `RegistrarService`. `RegistrarAdminService`
(super-API-key registration and deletion) is admin/backend tooling, never a
client app; its `registerAtsign` returns a `RegisteredAtsign`, and callers
activate as `registeredAtsign`.

**Never add:** `at_common_flutter`, `at_onboarding_flutter` (discontinued — use
the `at_client_flutter` auth dialogs), `at_backupkey_flutter`,
`at_invitation_flutter`, `at_sync_ui_flutter`, `at_theme_flutter`, and the
deprecated `at_cli_commons` and `at_onboarding_cli`, whose last majors only
re-export `at_client_cli`.

> **Never hardcode version constraints** for `at_client_cli` /
> `at_client_flutter` (e.g. `at_client_flutter: ^2.0.0`) in `pubspec.yaml` or
> generated templates — run
> `dart pub add` and let pub choose. Pinned constraints go stale between SDK
> releases and cause resolution conflicts; stability comes from a fixed
> `typeTag` string literal (§3), not a fixed SDK version.

Read [references/06-package-map.md](references/06-package-map.md) for
per-use-case checklists and the full list of in-migration packages to avoid.

---

## 3. Getting an AtCollection\<T>

Obtain via `AtClient.collection(...)` — never construct `AtCollection` directly.

```dart
final todos = await atClient.collection<Todo>(
  'todos.my_app',                    // namespace: MUST contain '.' (fully qualified)
  const Duration(days: 7),           // defaultExpiration for new items
  fromJson: Todo.fromJson,           // auto-registers factory; typeTag required with this
  typeTag: 'Todo',                   // pin as a string literal — NOT T.toString()
  cleanupOrphansOnCreation: true,    // sweeps before returning; use with sub-collections
  eventSource: EventSource.both,     // default (see below)
);
```

- **Cached per `(namespace, eventSource)` pair** — same namespace + different
  eventSource = separate instances
- **`namespace` must contain `.`** (e.g. `'todos.my_app'`) — throws
  `ArgumentError` otherwise. It is folded to lower case, as atProtocol keys
  are, so `Todos.my_app` and `todos.my_app` hand back the same collection
- **Reopening an open namespace with another tag throws `ArgumentError`** —
  while any collection of the namespace is open on this client, an open that
  would stamp a new `T` with a different tag is refused and caches nothing.
  The tag is `typeTag`, else the factory tag registered for `T`, else
  `writeTypeTag`, else `n/a`
- **`writeTypeTag`** stamps items created with no factory registered for their
  type, without a `fromJson`: pass it (and neither `fromJson` nor `typeTag`)
  to store untyped payloads under a stable tag. It must be non-blank, and must
  equal `typeTag` when both are given. Reading such an item back into a typed
  `T` still needs a factory registered for its tag
- **At `pqActive`, `namespace` ends with `.` and the client's
  `preference.namespace`** (or a namespace its enrollment is granted):
  `'todos.my_app'` under `my_app`. In any other namespace the client's
  start-up publishes no key, and the first write throws
  `NamespaceKeyUnavailableException`
- **`typeTag` is mandatory when `fromJson` is supplied** — always a string
  literal, never derived from `T.toString()` (minifier renames types in
  release builds)

**EventSource:**

| Value                | Events seen                                                   |
| -------------------- | ------------------------------------------------------------- |
| `EventSource.data`   | All local keystore mutations (requires `SyncService` running) |
| `EventSource.notifs` | Cross-atsign writes via notification pipeline only            |
| `EventSource.both`   | Both sources; same change may fire twice (no dedup); default  |

Read [references/02-atcollection-api.md](references/02-atcollection-api.md) for
the complete API surface including `getDescendant`, `cleanupOrphans`, and
`registerFactory`.

---

## 4. CRUD Cheatsheet

```dart
// create — strict: throws StateError if id already exists
final item = await todos.create(
  obj: Todo('buy milk'),
  sharedWith: {'@bob'.toAtsign()},
);

// upsert — idempotent: use for re-runnable publishers
await todos.upsert(id: 'my-known-id', obj: Todo('buy milk'));

// update — mutate, then persist
item.obj.done = true;
await todos.update(item);

// updateSharedWith — change recipients without rewriting the item
await todos.updateSharedWith(item, {'@alice'.toAtsign(), '@carol'.toAtsign()});

// delete
await todos.delete(item);                    // throws StateError if has sub-items
await todos.delete(item, cascade: true);     // removes self-owned descendants first
```

At `pqActive`, a share is sealed to each recipient's namespace key. A
recipient that has published none makes `create`, `upsert`, `update` or
`updateSharedWith` throw `CollectionOpException`, whose failure is a
`NamespaceKeyUnavailableException` naming them;
`CryptoRuntime(atClient).isReadyFor(recipient, namespace)` asks first. A
share is sealed to the most specific key the recipient advertises for the
key's whole name; `PutRequestOptions.sealToNamespace` requires one
namespace, and `CryptoRuntime(atClient).canSealTo(recipient, namespace)`
asks whether the recipient advertises a key there; it never throws, and
answers false, with a warning, when it cannot tell.

An enrollment granted only a namespace beneath the recipient's key, such
as a device holding `pump.dev.x.atsc:rw` sharing with a service keyed at
`dev.x.atsc`, files the share's content key at its own grant; a
recipient on at_client 4.1.0-rc.1 or earlier cannot open such a value. It needs `seedNamespaceKeys`, which `pqReady` and `pqActive`
set. A share whose name no grant lets the enrollment file is refused the
same way, with `ContentKeyFilingRefusedException`, and never falls back to legacy
encryption. The first such share may ask the atServer for the
enrollment's grants, waiting up to 30 seconds; with no answer it files at
the recipient's level, with a warning, where the write is refused.

> **Ownership model:** `AtCollection` is **owner-writes-only** — an atsign can
> only mutate items it owns. `update` / `updateSharedWith` / `delete` throw
> `ArgumentError` on an item whose `owner` isn't you. Collaboration is
> **additive**: sharing grants the recipient a *readable* copy, not write
> access. For a peer to contribute, they create their own item and share it
> back — you never edit theirs in place. (Reading a received item works;
> mutating it doesn't.)

---

## 5. Reading Data

```dart
final all = await todos.getItems();
final mine = await todos.getItems(owner: atClient.atSign);
final one  = await todos.getOrNull('abc', atClient.atSign);  // null if not found
final one2 = await todos.get('abc', atClient.atSign);         // throws if not found
final has  = await todos.exists('abc', atClient.atSign);

// Streaming — decode errors surface as stream errors (not silently swallowed)
todos.getItemsAsStream()
    .handleError((e) => _log.warning('decode error: $e'))
    .listen((item) => handle(item));
```

---

## 6. Query Builder

Queries are **immutable** — each modifier returns a new `Query<T>`. Execution
is always **on-device** (E2E encryption means the atServer cannot filter
plaintext).

```dart
final q = todos.query()
    .where((t) => !t.obj.done)
    .orderBy((t) => t.obj.due)
    .thenBy((t) => t.obj.title)
    .limit(20);

final list  = await q.get();          // Future<List<CItem<Todo>>>
final live  = q.watch();              // Stream<List<CItem<Todo>>>
final count = await q.count();
final any   = await q.any();
final first = await q.firstOrNull();
```

**Typed predicates (`wherePath`):** prefer over `.where()` when you want future
push-down optimisation on indexed fields.

```dart
abstract class $Todo {
  static final done = PathField<bool>(path: ['obj','done'], extract: (i) => (i.obj as Todo).done);
  static final due  = PathField<DateTime>(path: ['obj','due'], extract: (i) => (i.obj as Todo).due);
}

todos.query()
    .wherePath($Todo.done.eq(false).and($Todo.due.lt(DateTime.now())))
    .watch();
```

> **Flutter rule:** create a `watch()` stream **once** and hold it in `State`
> (a `late final` field or `initState`); never call `watch()` inside `build()`,
> or each rebuild mints a new stream and drops live updates. Memoise the `Query`
> and recreate the stream only when its inputs change.

Read [references/03-query-api.md](references/03-query-api.md) for all terminals
(`distinct`, `groupBy`, `watchWithSub`, `watchWithTree`) and the full
`PathField` operator list.

---

## 7. Sub-collections

```dart
// Create a sub-collection — NEVER call atClient.collection(composedNamespace)
final notes = todos.subCollection<TodoNote>(
  parent: todo,
  subName: 'notes',                           // folded; no '.', ':', '@', whitespace or '__rr'
  defaultExpiration: const Duration(days: 30),
  fromJson: TodoNote.fromJson,
  typeTag: 'TodoNote',
);

// Walk ancestry from a CSubItemUpdated event
final leaf = await todos.getDescendant<Reply>(
  ancestry: event.ancestry,  // root-to-direct-parent; ancestry.last is direct parent
  id: event.id,
  owner: event.owner,
  leafExpiration: const Duration(days: 7),
);  // returns null if any ancestor expired
// ⚠️ THROWS ArgumentError if any CAncestor.owner in ancestry is null.
//    CAncestor.owner IS null on CSubItemDeleted events — never call getDescendant from a delete handler.
//    Cache the ancestry from the preceding CSubItemUpdated if you need it on delete.
```

`subName` is folded to lower case, may start with `_`, and `__rr` is reserved
for the built-in read-receipt sub-collection. Sub-collections are not cached,
so opening the same composed namespace again with another tag is not refused.

For 3+ levels use `watchWithTree` with `SubSpec<U>`. Each `TreeNode<T>` has a
`parent` (`CItem<T>`) and `branches` (`Map<String, List<TreeNode<dynamic>>>`).
When handling sub-collection events, `ancestry` is always **root-first**:
`ancestry[0]` is the root ancestor, `ancestry.last` is the direct parent.
Read [references/03-query-api.md](references/03-query-api.md) when working with
deep hierarchies.

---

## 8. Events & Streams

```dart
collection.updates           // Stream<CItemUpdated>
collection.deletes           // Stream<CItemDeleted>    (item.wasExpired flag)
collection.readReceipts      // Stream<CReadReceipt>    (r.from, r.readAt)
collection.subUpdates        // Stream<CSubItemUpdated> (ancestry chain; ancestry.last = direct parent)
collection.subDeletes        // Stream<CSubItemDeleted> (ancestry[n].owner is null — cache from subUpdates)
collection.availableEvents   // Stream<CItemAvailable>  (e.availableAt fired)
collection.expiringSoonEvents(leadTime: const Duration(hours: 1))
```

**Flutter subscribe/dispose:**

```dart
late StreamSubscription<CItemUpdated> _sub;
@override void initState() { super.initState(); _sub = collection.updates.listen((_) => setState(() {})); }
@override void dispose() { _sub.cancel(); super.dispose(); }
```

Read [references/04-events-api.md](references/04-events-api.md) for all event
class fields, the EventSource decision guide, and the ancestry ordering
(root-first: `ancestry[0]` = root, `ancestry.last` = direct parent of the leaf).

---

## 9. Read Receipts

```dart
await item.markReadByMe();                   // mark as read (idempotent)
final readers = await item.readBy;           // Future<Set<Atsign>>
item.readBySnapshot;                         // sync snapshot
final didRead = await item.wasMarkedReadByMe();
collection.readReceipts.listen((r) => print('${r.from} read ${r.id} at ${r.readAt}'));
```

---

## 10. Flutter Auth (`at_client_flutter`)

Four flows, four dialogs. Every dialog hands back the **`AtClient` it opened**
(`null` means the user cancelled or the dialog failed) and the app owns it: it
uses it, makes it current if its screens read the manager, and `stop()`s it
when done. Nothing here needs `at_auth`.

**Flow 2 (existing `.atKeys` file) — most common for returning developers:**

```dart
final atKeysIo = await AtKeysFileDialog.show(context);          // FileAtKeysIo?
if (atKeysIo == null) return;
final atSign = atKeysIo.getAtsign();                            // extensions.dart
final client = await PkamDialog.show(context,
  atSign: atSign,
  keys: atKeysIo,
  preference: AtClientPreference(posture: PqPosture.pqActive)
    ..namespace = 'my_app',
  backupKeys: [KeychainAtKeysIo()],   // copies the keys into the keychain for next time
);
if (client == null) return;
_adopt(client);
```

**Flow 3 (device keychain — returning user on same device):**

```dart
final atSigns   = await KeychainStorage().getAllAtsigns();
final selection = await AtSignSelectionDialog.show(context, existingAtSigns: atSigns);
if (selection == null) return;                                 // AtsignSelection: atSign, rootDomain
final client = await PkamDialog.show(context,
  atSign: selection.atSign,
  rootDomain: selection.rootDomain,
  keys: KeychainAtKeysIo(),
  preference: AtClientPreference(posture: PqPosture.pqActive)
    ..namespace = 'my_app',
);
if (client == null) return;
_adopt(client);
```

**Storage and adoption (all flows).** With no `storage`, the dialogs open Hive
in the app's support directory; pass an `AtClientStorage` only to keep the store
elsewhere or to choose another backend.

```dart
// An app whose screens read AtClientManager.getInstance().atClient makes the
// client current; an app that passes the client around needs no manager.
void _adopt(AtClient client) => AtClientManager.getInstance().use(client);

// Logout: stop the client. Opening the same atSign again while it is live is
// refused, so every sign-in stops the previous client first.
await client.stop();
```

Read [references/05-flutter-auth.md](references/05-flutter-auth.md) for all 4
flows (including Flow 1: CRAM new-atsign and Flow 4: APKAM enrollment) with
complete code, and what a `PkamDialog` that comes back **offline** means.

> **Sync setup:** set `AtClientPreference.syncRegex = '<your namespace>'` —
> without it, sync covers the atsign's whole keystore and can wedge, so shares
> and updates never propagate. Reads are local; writes sync in the background.
> See [references/11-sync.md](references/11-sync.md).

---

## 11. AtClient Lifecycle: Open, Own, Stop

`at_client` owns the atSign lifecycle. An app holds an `AtKeysIo` (a `.atKeys`
file or the keychain, never one that dies with the process) and asks the
atSign for a client; every verb hands back an `AtClient` the app **owns and
stops**. The Flutter dialogs (§10)
and `CLIBase` (§16) are these verbs behind UI and argument parsing.

```dart
import 'package:at_client_cli/at_client_cli.dart'; // a Flutter app: at_client_flutter

final preference = AtClientPreference(posture: PqPosture.pqActive)
  ..namespace = 'my_app'
  ..syncRegex = 'my_app';
final client = await Atsign('@alice').open(
  keys: FileAtKeysIo(filePath: (_) => '/keys/@alice_key.atKeys'),
  preference: preference,
  storage: HiveAtClientStorage(atSign: '@alice', storagePath: dir.path, closedByClient: true),
  lookUps: secureSocketLookUps(),   // how every connection is built
  secondaryAddressFinder: CacheableSecondaryAddressFinder(
      preference.rootDomain, preference.rootPort),   // where the atServer is
);
// Also: Atsign(a).activate(cramSecret:, keys:, preference:, storage:, lookUps:, secondaryAddressFinder:)
//         — onboard a new atSign
//       Atsign(a).enroll(otp:, app:, device:, namespaces:, keys:, preference:, lookUps:,
//         secondaryAddressFinder:) → PendingEnrollment; pending.client(preference, storage:)
//       Atsign(a).resumeEnrollment(keys:, preference:, lookUps:,
//         secondaryAddressFinder:) — after a restart
```

**The platform bundle** is what every verb that builds a client takes, all of
it **required** in at_client 4.0: `keys:` (where the keys live), `storage:`
(the local store), `lookUps:` (an `AtLookUpFactory` that builds **every**
connection the client opens: its own, its sync's, its monitor's) and
`secondaryAddressFinder:` (how the atDirectory is asked where the atServer is).
`secureSocketLookUps()` is TLS on TCP with the defaults; pass
`secureSocketLookUps(config: SecureSocketConfig()..pathToCerts = ...)` for TLS
settings (at_lookup 4.1.0 sends `from:<atSign>` itself for a `proxy:host:port` root; at_client_cli's `lookUpsFor` and `proxyLookUps()` are deprecated for it), or a factory
of your own for another transport. A CLI
program takes its keys and store from `CliKeys.fileFor(atSign)` and
`CliKeys.storageFor(atSign, program: ...)`. The Flutter dialogs and `CLIBase`
supply the whole bundle themselves and take `lookUps:` (and the dialogs
`storage:`) only to override it. A Flutter app with its own UI gets the same
bundle from at_client_flutter's `AtsignFlows`
(`const AtsignFlows().open(atSign, keys:, preference:)`, and `activate`,
`enroll` and `resumeEnrollment` likewise), and a pending enrollment's client
takes `storage: await storageOrDefault(atSign, preference)`. at_client 4.0 removed the preference's
`decryptPackets`, `pathToCerts` and `tlsKeysSavePath`: a `SecureSocketConfig`
carries them.

Every connection that authenticates names the app to its atServer: set
`AtClientPreference.atClientParticulars.appName` and `appVersion`. Unset,
`appName` is the program file's name (or `unknown` where there is none) and
`appVersion` is `unknown`; the SDK's name and version are sent too, and a
client with no `appName` logs one warning when it starts.
`Atsign.authenticatesAs` and `PendingEnrollment` take an optional
`particulars:` for the same purpose.

**Posture — how far into post-quantum the client runs**, fixed when the
preference is built. **A new app names `PqPosture.pqActive`** and sets
`namespace`, as every snippet here does:

| Posture                          | Writes                                  | Reads post-quantum data | Needs                                                                       |
| -------------------------------- | --------------------------------------- | ----------------------- | --------------------------------------------------------------------------- |
| `PqPosture.legacy` (4.0 default) | legacy encryption                       | no                      | nothing new                                                                 |
| `PqPosture.pqReady`              | legacy, so every peer can read it       | yes                     | an atServer that verifies ML-DSA-65 signatures                              |
| `PqPosture.pqActive`             | post-quantum; a legacy write is refused | yes                     | every client of its namespaces on `pqReady` or later first; `namespace` set |

- An app built on 3.x, whose data is legacy-encrypted, moves in two steps:
  rebuild it with `PqPosture.pqReady` and roll that out to every client, then
  rebuild it with `PqPosture.pqActive` and roll that out.
- A preference that names no posture rides the SDK's default: `legacy` in
  4.0, `pqReady` from a later 4.x and `pqActive` from 5.0.
- A client never runs below its floor. A keyfile holding a namespace key's
  private sets `pqReady`; an ML-DSA-65 data signing key sets `pqActive`.
  Configured lower, the client logs a warning and is raised on
  authentication, data signing, and reading and writing post-quantum. It
  seeds no namespace keys and mints no signing root that its configured
  posture would not, and `disallowLegacyEncryption` stays as configured.
- Under `pqActive`, a client whose enrollment is granted `*` holds a
  namespace key only for `preference.namespace`; with none set it has nothing
  to write with. A collection's namespace therefore ends with `.` and
  `preference.namespace`, as §3 says.
- Under `pqActive`, a device's first write in each namespace needs the
  atServer (see **offline** below).
- Under `pqActive`, a write made right after the client opens, before its
  start-up has published the namespace key, waits up to 30 seconds for it,
  then throws `NamespaceKeyUnavailableException` naming that key. One made
  while start-up is yet to ask, or is asking, the atSign's other enrollments
  for the key's private waits up to 30 seconds in all for the answer, then
  throws `NskeyPrivateNotHeldException`.
- A program whose peers are a mixed fleet, some advertising a namespace key
  and some not, builds `PqPosture.pqActive.copyWith(disallowLegacyEncryption:
  false)` and sets `allowLegacyCryptoFallback`: each send requires the peer's
  namespace with `sealToNamespace`, and a peer advertising nothing there gets
  legacy encryption. A `pqReady` client with `allowLegacyCryptoFallback` can
  instead ask `canSealTo` before each send and send with `sealToNamespace`
  where it answers true: with no `cryptoProviderId`, `sealToNamespace`
  selects the namespace-key provider wherever the client's config registers
  it, as `pqReady` and above do.
- The at_client README's "Post-quantum cryptography" section has the full
  ladder and what each stage switches on.

**Connection state — the client comes back whatever the network did:**

```dart
client.connection.current;        // AtConnectionState: online | offline | refused, plus cause
client.connection.changes.listen((s) => ...);       // every change, in order
await client.connection.awaitOnline(budget: const Duration(seconds: 30));
await client.connection.attempt();                  // try again now
```

- **offline** (`unreachable`, `noAtServer`): no atServer accepted or refused
  the keys. A connect attempt the atServer answers with neither a challenge
  to sign nor a decision, such as a server error (AT0011), also ends
  `unreachable`, and the state's `error` says what it answered; a server
  error that a verb meets later does not make the client offline. The
  client serves its local store; writes queue and sync when the atServer is
  reached. Under `pqActive`, a device's first write in a namespace needs the
  atServer, which seeds or conveys that namespace's key, and a share needs it
  whenever the client holds no current copy of the recipient's key. Once a
  device has written in a namespace, it goes on writing there offline,
  across restarts.
- **refused** (`revoked`, `unauthenticated`, `invalidEnrollment`,
  `enrollmentNotApproved`, `enrollmentDenied`): the atServer rejected the keys
  — the app decides (`otherRefusal` is reserved and nothing reports it; a
  refused notification connection reads here too, while the monitor retries).
  An `error:` reply to a connection's `from:`, `pkam:` or
  `cram:` is an `AtAuthErrorReplyException` (exported by at_client 4.1.0)
  whose `errorCode` is the reply's code, or null when it names none: a
  refusal code gives the cause and no code gives `unauthenticated`. A verb
  sent through `getRemoteSecondary()` that meets one throws it.
  The one refusal that **throws** (`AtOpenRefusedException`) is the first open
  of these keys on a device: nothing is held locally, so there is nothing to
  serve. Keys `open` cannot use throw `AtKeysUnusableException` before it
  connects, on any device, its `cause` saying why: absent, unreadable,
  holding no authentication keypair it can use, or for another atSign. Keys
  holding only a pending enrollment throw its subclass
  `AtEnrollmentPendingException` — call `resumeEnrollment`. Keys
  holding neither, as a denial, a cancel or an expiry leaves them, throw its
  subclass `AtNoCredentialException` — enroll again.
- **`stopped`**: what `current` reads after `stop()`; `changes` is done.

**Services — both belong to the client, start with it and stop with it:**

- `client.syncService` runs on its own: on every stats notification from the
  atServer and on a 30-second timer. `sync()` expedites a round,
  `isInSync()` asks the atServer fresh, `addProgressListener` observes.
  at_client 4.0 removed the `AtClientManager` getters for these services.
- `client.notificationService.subscribe(regex:, shouldDecrypt:)` — the monitor
  starts on the first `subscribe` (or 30 s after creation) when
  `monitorAutoStart` is true. **`subscribe()` returns before the monitor is
  connected**: wait for `listening` (or `currentListenerStateStream`) before a
  notify you expect to receive, or the send reports `delivered` and nothing
  arrives.
- `AtClientPreference.notificationReplay` chooses where the monitor's replay
  starts: `connect` (nothing sent before the service was created), `resume`
  (the default; from the last notification the store holds), `window()` (the
  default one hour) or `full` (everything the atServer retains). The service
  reads it once, when it first connects; `fetchOfflineNotifications` is a
  deprecated alias.
- A notification is delivered once per `(from, id)` pair, even after a
  reconnect; a conflicting duplicate id is logged and reported on
  `droppedEvents`.

**Own it, then stop it:**

- **One live client per (atSign, enrollment) and per storage location** in a
  process: opening again while one is live throws `StateError` — `stop()` the
  previous client first. Another enrollment of the same atSign opens beside it
  on its own store.
- `await client.stop()` stops sync, notifications and the connection, and
  closes storage built with `closedByClient: true`. It does **not** drain: a
  sync round in flight is abandoned and its work stays queued for the next
  client on that store. Wait for `isInSync()` first if the writes must land.
- Work the stop cuts short, and any later call on the client, fails with
  `StoppedException` (at_commons). It is not an `AtException`: catch it by
  type to treat a stop as expected rather than as an error.
- A stopped client is not restarted — open the atSign again.
- `AtClientManager.getInstance().use(client)` makes a client current for code
  that reads `AtClientManager.getInstance().atClient`; `use` does **not** stop
  the previous current client. at_client 4.0 removed `setCurrentAtSign` and
  `fromAuthSession`. `reset()` is a test hook, not a logout.

Read [references/15-client-lifecycle.md](references/15-client-lifecycle.md)
for the full verb list, the storage object, every `AtConnectionCause`, the
service lifecycles and the shutdown checklist.

---

## 12. Domain-Object Checklist

```dart
class Todo {
  String title; bool done; DateTime due;
  Todo(this.title, {this.done = false, required this.due});

  Map<String, dynamic> toJson() => {'title': title, 'done': done, 'due': due.toIso8601String()};
  factory Todo.fromJson(Map<String, dynamic> j) => Todo(j['title'] as String,
      done: j['done'] as bool, due: DateTime.parse(j['due'] as String));
}

// Call once at startup — before any atClient.collection() call
AtCollection.registerFactory<Todo>(Todo.fromJson, typeTag: 'Todo');
```

- `typeTag` must be a string literal — never `T.toString()` (breaks in release
builds)
- Primitives (`String`, `Map<String,dynamic>`, `List`, `Uint8List`) need no
registration
- Use `typeTag: 'binary'` for `Uint8List`

<!-- pyml disable-next-line md013-->
Read [references/08-domain-object-patterns.md](references/08-domain-object-patterns.md)
for polymorphic types, schema evolution, and the full re-registration rules.

---

## 13. Architecture Decision: AtCollection vs Notifications+SQLite

|                 | `AtCollection<T>`               | Notifications + SQLite            |
| --------------- | ------------------------------- | --------------------------------- |
| **Data shape**  | Typed records, discrete items   | High-frequency events / telemetry |
| **Persistence** | Synced via atServer             | Local-only, from notifications    |
| **Volume**      | Low-medium (hundreds-thousands) | High (per-second metrics, logs)   |
| **Example**     | Todos, notes, contacts          | Live dashboard, analytics         |

These patterns are complementary and can coexist in the same app.

**Sending / receiving notifications** (the fire-and-forget side):

```dart
// Send — returns the notification id; body is usually JSON
await atClient.notificationService.send(
  to: '@bob'.toAtsign(),
  idAndNamespace: 'sample.my_app',          // an id, a dot, then the namespace
  body: jsonEncode(payload),
  expiration: const Duration(minutes: 5),   // short TTL for telemetry
);

// Receive, on @bob's client — only from the senders it accepts
atClient.notificationService
    .subscribeFiltered(
        acceptedSenders: {'@alice'.toAtsign()}, namespace: 'sample.my_app')
    .listen((n) => handle(n.value));
```

`subscribeFiltered` matches `sample.my_app` and any id before it, decrypts
each value, and drops a notification from any other sender, and one it
cannot decrypt. Each drop is logged at warning and emitted on
`notificationService.droppedEvents`. A notification a `legacy` client
cannot open is lost; one configured `pqReady` or above reads the ones that
follow. Plain
`subscribe(regex:, shouldDecrypt:)` takes every sender, and its
`shouldDecrypt` defaults to `false`, which hands back each value still
encrypted.

Read [references/10-architecture-guide.md](references/10-architecture-guide.md)
for the full decision guide and the dockerstats Notifications+SQLite example.
See `packages/at_client/example/bin/notifications.dart` for a minimal
send/subscribe walkthrough.

---

## 14. Testing Without a Live atServer

```dart
// The test hooks come through the platform package (a Flutter app's tests
// import package:at_client_flutter/at_client_flutter.dart).
import 'package:at_client_cli/at_client_cli.dart';

final ctrl = StreamController<AtNotification>.broadcast();
final coll = collectionWithInjectedNotifications<Todo>(
  fakeAtClient, 'todos.my_app', const Duration(days: 7),
  notifications: ctrl.stream, fromJson: Todo.fromJson, typeTag: 'Todo',
);

clearFactoriesForTest();  // call in setUp() to prevent cross-test pollution
```

Available helpers: `collectionWithInjectedNotifications`,
`collectionWithInjectedDataEvents`,
`collectionWithInjectedBoth`, `handleNotificationForTest`,
`handleDataEventForTest`,`clearFactoriesForTest`,
`clearMissingFactoryWarningsForTest`

Read [references/09-testing-patterns.md](references/09-testing-patterns.md) for
the complete test template including the correct `AtNotification` constructor
and MockAtClient stubs.

---

## 15. RPC — Request/Response Between Atsigns

For "call another atsign and get an answer back" (actions and queries — not
data), use `AtRpc`/`AtRpcClient` from `at_client`, re-exported by both
platform packages:

```dart
// Requester — call() sends, awaits the success response, returns its payload
final client = AtRpcClient(serverAtsign: '@server', atClient: atClient,
    baseNameSpace: 'my_app', domainNameSpace: 'route_planning');
final answer = await client.call({'from': 'A', 'to': 'B'});

// Responder — handler's return value is sent back; thrown errors become nacks
final rpc = AtRpc.server(atClient: atClient, baseNameSpace: 'my_app',
    domainNameSpace: 'route_planning', requestHandler: handleRequest,
    allowList: {'@requester'.toAtsign()}, allowAll: false,
    enableRequestMutex: false);
rpc.start();
```

Requests from atsigns not on `allowList` are discarded before your handler
runs. Persist durable results via `AtCollection<T>`, not RPC payloads.

When each asker's enrollment holds only a namespace one label beneath the
service's, such as `pump.dev.x.atsc` beneath `dev.x.atsc`, build the
responder with `serveAskersBeneath: true` at its role namespace and read the
asker's namespace from `AtRpcReq.arrivedUnder`; build each requester at its
own namespace with `answererNameSpace: 'dev.x.atsc'`. Construction refuses
either parameter on the wrong kind of instance, and `answererNameSpace`
unless `baseNameSpace` equals it or lies one label beneath it. Do not also
run an `AtRpc` built without them at `pump.dev.x.atsc` on the service's
Atsign: both would answer each request. As in any construction, a request that
notify refuses for want of a key, a pin it can take, a registered crypto
provider, a posture that allows legacy or a grant to file the content key
completes `call()` at once with that error, and any other failure with the
last attempt's error, unless the answer has already arrived. Where the client
allows the legacy fallback (not at `pqActive`), a request to a service with
no key at that namespace goes with legacy encryption instead. At `pqReady`
and above, a `call()` to another Atsign that names the legacy crypto
provider is refused.

Read [references/13-rpc.md](references/13-rpc.md) when implementing
request/response between atsigns — response types, retries, expiry, the
multi-instance mutex, and askers that hold a narrower namespace.

---

## 16. Headless Agents & Multi-Instance Coordination

Authenticate a UI-less process (agent, daemon, CLI) in one line with
`CLIBase` from `at_client_cli` (the one dependency: `dart pub add
at_client_cli`):

```dart
import 'package:at_client_cli/at_client_cli.dart';

final AtClient atClient =
    (await CLIBase.fromCommandLineArgs(args,
            namespace: 'my_app',
            preference: AtClientPreference(posture: PqPosture.pqActive)))
        .atClient;
```

- **`CLIBase` tells a refusal from an outage.** Opening the client, it
  throws `AtCredentialRefusedException` when the atServer refuses the keys,
  `SecondaryNotFoundException` when the atDirectory has no atServer for the
  Atsign, and `SecondaryServerConnectivityException` only when no atServer
  accepted or refused the keys: an outage, or an atServer that answers with
  a server error such as AT0011 or no challenge to sign. That is the one
  exception a retry loop around opening should catch. Keys `CLIBase` cannot
  use, such as a missing keyfile or one recorded for another Atsign, throw
  `AtKeysUnusableException` before any connection; it is neither an
  `ArgumentError` nor an `UnAuthenticatedException`. A keyfile holding only
  an enrollment request is resumed: `CLIBase` waits for its approval, as
  at_activate does, saying that `at_activate cancel` gives the request up,
  and throws `AtEnrollmentDeniedException` when it is denied and
  `AtEnrollmentExpiredException` when it expires (both at_client 4.1.0; 4.0
  throws a plain `AtEnrollmentException` for each), each an
  `AtEnrollmentException`; both remove the request, unless the message says
  its pending keys stay because the AtKeys store could not remove them. A
  wait the atServer keeps answering with anything else, a server error
  included, also ends in `AtEnrollmentException` and keeps the request, and
  an atServer not reached ends it with the connection's own failure.
- **Every process needs its own storage** (`CliKeys.storageFor(atSign,
  program:, path:)`, a `HiveAtClientStorage(atSign:, storagePath:)`, or
  `CLIBase`'s `-s` flag) — one store is held by one live client and a second
  open on it is refused. Use `Directory.systemTemp.createTempSync('agent_')`
  per instance, and `client.stop()` when the process is done.
- **Multiple instances of one agent** coordinate via a server mutex
  (`atClient.tryAcquireServerMutex(key, ttl: …)`, which returns null when
  an immutable record already exists at the lock's key and throws any other
  failure; a lease's `isSpent` / `remaining` count elapsed time; it needs an
  atServer from p3.13.0), or run
  stateless with `Atsign(a).open(..., serviceFactory:
  ServiceFactoryWithNoOpSyncService())` (from `at_client_cli`, NOT
  `at_client`; `CLIBase`'s `--never-sync` flag does the same) + remote
  operations.

Read [references/14-multi-agent.md](references/14-multi-agent.md) when
building headless agents, daemons, or anything that runs more than one
instance.

---

## 17. Remote vs Local atServer Operations

By default (`AtClientPreference.remoteLocalPref = RemoteLocalPref.localOnly`)
`put`/`get`/`delete` hit the **local** secondary and sync in the background —
the right default for app data. (Reading another atsign's non-`cached:` key is
always a remote lookup.) For coordination keys and read-your-write
consistency, target the cloud secondary per operation:

```dart
await atClient.put(key, value,
    putRequestOptions: PutRequestOptions()..useRemoteAtServer = true);
await atClient.get(key,
    getRequestOptions: GetRequestOptions()..useRemoteAtServer = true);
await atClient.get(key,   // force-refresh another atsign's key past caches
    getRequestOptions: GetRequestOptions()..bypassCache = true);
```

`AtCollection<T>` takes no per-operation options — collection ops follow the
client-wide `remoteLocalPref` (set `RemoteLocalPref.remoteOnly` to route the
whole client, collections included, to the remote atServer). Remote ops cost a
round-trip and fail offline; scope per-operation overrides to infrastructure
keys (give those a distinct key-name prefix within your app's namespace, e.g.
`lock.`).

Read [references/12-remote-atserver.md](references/12-remote-atserver.md) when
an operation must see or produce server-side truth immediately.

---

## 18. Removed or Deprecated — Do Not Use

**Removed in at_client 4.0 and its platform packages** — code using these no
longer compiles:

| Avoid                                                                                                                                                        | Use instead                                      |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------ |
| `AtCollectionModel` / `AtJsonCollectionModel`, their factories and operations                                                                                | `AtCollection<T>` via `atClient.collection(...)` |
| `AtClientManager.setCurrentAtSign(...)`, `fromAuthSession(...)`                                                                                              | `Atsign(a).open(...)` (§11), then `AtClientManager.getInstance().use(client)` only for code that reads the manager |
| `AtClient.atChops`; the `atChops:` parameters                                                                                                                | The client signs and encrypts with the `AtKeysIo` it was given |
| `isDedicated:` (on `put`, `get`, `delete`, `notify`, `getMeta`, `notifyList`), `sync:` (on `executeVerb`, `executeAndParse`)                               | Delete the argument                              |
| `atClient.notify(...)`, `notifyChange(...)`, `notifyAll(...)`                                                                                              | `notificationService.notify(...)`, once per recipient |
| `atClient.startMonitor(...)`                                                                                                                               | `notificationService.subscribe(...)`                  |
| `startCompactionJob`, `stopCompactionJob`                                                                                                                  | none; they did nothing                                |
| `NotificationParams.forText(...)`                                                                                                                          | `NotificationParams.forUpdate(...)`; atServers refuse text notifications |
| `notificationService.send(namespace: ...)`                                                                                                                 | `send(idAndNamespace: ...)`, the same value           |
| `AtClientManager.getInstance().syncService`, `.notificationService`                                                                                        | `client.syncService`, `client.notificationService`    |
| `syncService.sync(onDone: ...)`, `setOnDone(...)`                                                                                                          | a `SyncProgressListener` added with `addProgressListener` |
| `syncService.sync(onError: ...)`                                                                                                                           | a `SyncProgressListener`, which hears each sync that fails |
| `AtServiceFactory.atClient(...)`                                                                                                                           | `Atsign(a).open(...)` or `buildAtClient(...)`         |
| `AtClientPreference.syncStrategy`, `SyncStrategy`                                                                                                          | nothing; they did nothing                             |
| `AtClientPreference.isLocalStoreRequired`, `useAtChops`, `hashingAlgoType`                                                                                 | nothing; they did nothing                             |
| `AtClientPreference.privateKey`, `signingAlgoType`                                                                                                         | keys in the client's `AtKeysIo`                       |
| `PutRequestOptions.storeSharedKeyEncryptedMetadata`, `RemoteSecondary(signingAlgoType:)`                                                                   | nothing; they did nothing                             |
| `AtClientPreference.commitLogPath`, `keyStoreSecret`, `downloadPath`, `atProtocolEmitted`, `outboundConnectionTimeout`, `enforceNamespace`                   | Delete the assignment                            |
| `AtClientPreference.decryptPackets`, `pathToCerts`, `tlsKeysSavePath`                                                                                        | A `SecureSocketConfig` given to `secureSocketLookUps(config:)` |
| `atClient.stream(...)`, `sendStreamAck`; `uploadFile`, `downloadFile`, `reuploadFiles`, `shareFiles`                                                         | `put` or `notify` the value; file transfer belongs in the app |
| `ConnectivityListener`; `RemoteSecondary.isAvailable()`; `atClient.persistenceBundle`                                                                        | The app's own connectivity package; `checkAtSignServer(lookUp, atSign)`; the `AtClientStorage` the client was given |
| `AtOnboardingService`, `AtOnboardingPreference`, `OnboardingUtil`, `AuthKeyType`, `MySyncProgressListener` (at_onboarding_cli, at_cli_commons)                   | `CLIBase`, or `Atsign(a).open(...)` with `CliKeys` (§16)  |
| `AtAuthRequest`, `AuthResponse`, `AuthService`, `FlutterEnrollmentService` (at_client_flutter 1.x); importing `at_auth` in an app                              | The dialogs hand back the `AtClient` (§10); the `Atsign` verbs (§11) |

**Deprecated, or being retired** — avoid in new code:

| Avoid                                                                                                                                                        | Use instead                                      |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------ |
| `at_cli_commons`, `at_onboarding_cli` (their last majors re-export `at_client_cli`)                                                                          | `at_client_cli`                                  |
| `AtClientPreference.hiveStoragePath` (at_client ignores it; at_client_flutter's dialogs read it when given no storage); removed in 5.0                       | `HiveAtClientStorage(atSign:, storagePath:, closedByClient: true)` as `storage` |
| `AtClientPreference.fetchOfflineNotifications` (deprecated in 4.1)                                                                                          | `notificationReplay` — `NotificationReplay.connect()`, `.resume()`, `.window()` or `.full()` |
| `resumeEnrollment(app:, device:)` (deprecated and ignored)                                                                                                   | Omit them; it resumes the AtKeys store's one pending request |
| `at_common_flutter`                                                                                                                                          | `at_client_flutter`                              |
| `at_backupkey_flutter`                                                                                                                                       | Copy `at_client_flutter` backup-key snippet      |
| `at_invitation_flutter`                                                                                                                                      | `AtClientInvitations` in `at_client`             |
| `at_sync_ui_flutter`, `at_theme_flutter`                                                                                                                     | Deprecated — do not use                          |
| `at_chat_flutter`, `at_contacts_flutter`, `at_contacts_group_flutter`, `at_events_flutter`, `at_follows_flutter`, `at_location_flutter`, `at_notify_flutter` | In migration — copy example code instead         |

Read [references/01-deprecation-guide.md](references/01-deprecation-guide.md)
for the full migration table from old `AtCollectionModel` patterns to
`AtCollection<T>`, and the rest of what at_client 4.0 removed.

---

## 19. Canonical Examples & Future Scope

- `packages/at_client/example/bin/collections_domain_objects.dart`
- `packages/at_client/example/bin/collections_subcollections.dart`
- `packages/at_client/example/bin/collections_todos.dart` — terminal-UI (TUI)
  todos app using `AtCollection` + `query().watch()` (Dart/CLI reference); it
  and the Flutter todos app run at `PqPosture.pqActive` and share todos with
  each other
- `packages/at_client/example/bin/notifications.dart` — minimal
  `NotificationService` send/subscribe
- `packages/at_client_flutter/example/todos/` — canonical Flutter reference app
- `packages/at_client_flutter/example/dockerstats/` — notifications + SQLite
- `docs/upgrade-to-4.md` — upgrading an app from at_client 3.x, by the error
  `dart analyze` or `flutter analyze` reports

**If asked about migrating from `atClient.put()` / `atClient.get()` to
`AtCollection<T>`:** Both APIs share the same underlying atServer keystore but
use different key-naming conventions — `AtCollection` data will not appear in
raw `get()` queries and vice versa. Migration is non-trivial: read existing
data with the raw API and re-write it through `AtCollection<T>`. Always test
in a staging environment before touching production data. A formal migration
guide is **coming in skill v2.0**.
