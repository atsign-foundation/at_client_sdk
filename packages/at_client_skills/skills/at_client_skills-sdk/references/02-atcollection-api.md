# AtCollection\<T> Complete API Reference

## Obtaining an Instance

**Always use `AtClient.collection(...)` — never instantiate directly.**

```dart
final collection = await atClient.collection<T>(
  namespace,                       // String: must contain '.', e.g. 'todos.my_app'
  defaultExpiration,               // Duration: default TTL for new items
  fromJson: T.fromJson,            // T Function(Map<String,dynamic>)? — auto-registers factory
  typeTag: 'T',                    // String? — required when fromJson is supplied
  cleanupOrphansOnCreation: false, // bool: run orphan sweep at startup (default: false)
  eventSource: EventSource.both,   // EventSource: default EventSource.both
);
```

The call is **cached per `(namespace, eventSource)` pair** — subsequent calls
with the same namespace AND the same `eventSource` return the same
`AtCollection<T>` instance. Different `eventSource` values for the same
namespace produce separate instances.

A collection's `defaultExpiration` is final once it is built. Reopening a
cached `(namespace, eventSource)` pair with **another** `defaultExpiration`
throws `ArgumentError` naming `defaultExpiration`, and the cached collection
is left as it was; reopening with the same one returns the cached instance.
Open a collection with one expiration everywhere in the app, or use another
namespace. A reopen that would stamp a different type tag is refused with
`ArgumentError` too.

---

## Constructor Validation Rules

- `namespace` must contain `.` → throws
  `ArgumentError('namespace must be fully qualified')`
- `fromJson` and `typeTag` must be supplied together → throws `ArgumentError`
  if one is given without the other
- `typeTag` must be non-empty / non-whitespace → throws `ArgumentError`

---

## Factory Registration

### `static void registerFactory<U>(U Function(Map<String,dynamic>) fromJson, {required String typeTag})`

Registers a deserialization factory. **Process-global** — shared across all
`AtCollection` instances in the Dart isolate.

```dart
AtCollection.registerFactory<Dog>(Dog.fromJson, typeTag: 'Dog');
AtCollection.registerFactory<Cat>(Cat.fromJson, typeTag: 'Cat');
// Then create a polymorphic collection:
final pets = await atClient.collection<Pet>('pets.my_app', ttl);
```

**Re-registration rules:**

- Same `(Type, typeTag)` → idempotent, last write wins
- Same `Type`, different tag → throws `StateError` (wire-format contract)
- Same tag, different `Type` → throws `StateError` (tag uniqueness)

---

## Basic Getters

| Getter              | Type       | Description                                  |
| ------------------- | ---------- | -------------------------------------------- |
| `atSign`            | `Atsign`   | The atsign this `atClient` is acting as      |
| `self`              | `Atsign`   | Alias for `atSign` — use for ownership tests |
| `namespace`         | `String`   | The fully-qualified namespace                |
| `defaultExpiration` | `Duration` | Default TTL for new items                    |
| `isSubCollection`   | `bool`     | True if created via `subCollection(parent:)` |

---

## Drafting (No I/O)

### `CItem<T> draft({required T obj, String? id, Set<Atsign>? sharedWith, DateTime? expiresAt, DateTime? availableAt})`

Builds an in-memory item without persisting. Use `create` to persist.

- `id` — auto-generates 8-character `[a-z0-9]` id if omitted; **no uniqueness
  check**. A supplied `id` is folded to lower case; `ArgumentError` if it is
  empty, starts with `_`, or contains `.`, `:`, `@`, whitespace or a control
  character
- `expiresAt` — defaults to `now + defaultExpiration`
- `availableAt` — `null` = visible immediately

---

## CRUD Methods

### `Future<CItem<T>> create({required T obj, String? id, Set<Atsign>? sharedWith, DateTime? expiresAt, DateTime? availableAt})`

Creates and persists a new item. On `EventSource.data` / `EventSource.both`,
awaits local emission so `watch()` listeners see the update before
`await create(...)` returns.

- A supplied `id` is folded to lower case and must then be 1 to 64
  characters of `a-z`, `0-9`, `-` and `_`, starting with a letter or digit;
  otherwise `ArgumentError` before any read or write
- With a supplied `id`, every call asks the store whether an item with that
  id is held, instead of trusting the ids this process has written, so an
  item deleted or expired elsewhere can be created again. Throws `StateError`
  if one is held. A check the atServer fails refuses the create, writes
  nothing, and throws the lookup's own error (a `StateError` from the lookup
  arrives as an `AtClientException`), so a failed check never overwrites an
  item; a local lookup that fails counts as holding the item. A `remoteOnly`
  client asks the atServer alone
- If `id` omitted: retries on collision (astronomically unlikely); throws
  `StateError` after 10 attempts
- Throws `CollectionOpException` on any key-level write failure. When the
  item's own copy is the one that failed, no recipient's copy is written:
  each is in the exception's `results` as `OpNotAttempted`
- When the own copy was written and a recipient's was not, catch
  `CollectionOpException<T>`: its `item` is the item written, naming only
  the recipients whose copies were written. Retry the share with
  `updateSharedWith(e.item!, recipients)`, never `create`, which writes a
  second item
- At `pqActive`, each `sharedWith` recipient must have published a key for
  the namespace; one that has not fails the write with a
  `NamespaceKeyUnavailableException` naming them.
  `CryptoRuntime(atClient).isReadyFor(recipient, namespace)` asks first
- At `pqActive`, an enrollment with no grant that lets it file the share's
  content key, at the recipient's key level or at its own grant beneath
  it, fails the write with `ContentKeyFilingRefusedException`

### `Future<CItem<T>> upsert({required String id, required T obj, Set<Atsign>? sharedWith, DateTime? expiresAt, DateTime? availableAt})`

Idempotent write. Creates if not exists, rewrites if it does.
Use for re-runnable publishers that may restart within the TTL window.

- `id` is checked and folded as for `draft`; when neither local storage nor
  the atServer holds an item with it, it must also meet `create`'s rule for a
  new id; a `remoteOnly` client asks the atServer alone, so an item only
  local storage holds does not count; whether an item is held is decided
  from its metadata, so one this
  client cannot decrypt counts as held, and an atServer lookup that fails
  for any reason but the item's absence counts as holding none

### `Future<void> update(CItem<T> item, {bool unshareWithOthers = true})`

Persists an existing item. With `unshareWithOthers: true` (default), deletes
recipient copies for atsigns removed from `item.sharedWith`.

- Throws `ArgumentError` if `item.owner != self`
- Throws `StateError` if self-key does not exist

### `Future<void> updateSharedWith(CItem<T> item, Set<Atsign> sharedWith, {bool unshareWithOthers = true})`

Changes the recipient set **without rewriting the self-key**. Delta-only: adds
new recipients, removes dropped ones (when `unshareWithOthers: true`), leaves
unchanged recipients untouched.

Does NOT emit a local `CItemUpdated` on this collection (value unchanged).

- Throws `ArgumentError` if `item.owner != self`
- Throws `StateError` if self-key does not exist
- Throws `ArgumentError` if adding recipients to an expired item

### `Future<void> delete(CItem<T> item, {bool cascade = false})`

Deletes the item and all recipient copies.

- Throws `ArgumentError` if `item.owner != self`
- Throws `StateError` if `cascade: false` and self-owned descendants exist
- With `cascade: true`: deletes self-owned descendants at any depth first

### `Future<void> deleteById(String id, {bool cascade = false})`

Deletes this atsign's own item by `id` and all its recipient copies, with no
`CItem` needed. Use it to remove an item whose stored value cannot be decoded,
which `getItems` reports as a `CItemReadException` with `isUndecodable` true
and `delete` cannot be handed. Remove only when `isUndecodable` is true: any
other unreadable record, such as a refused read, is left.

- Same bookkeeping as `delete`: the `cascade` refusal (`StateError`) while
  self-owned descendants exist, the `CItemDeleted` event, and the ancestors'
  `CSubItemDeleted` events
- `id` is folded to lower case; `ArgumentError`, before any read, if it is
  empty or contains `.`, `:`, `@`, whitespace or a control character
- When nothing is stored under `id`, nothing is deleted and nothing fails;
  self-owned sub-items left under an id whose own key is gone still count as
  descendants, so without `cascade` it throws `StateError` and deletes nothing
- Throws `CollectionOpException` on any key-level failure

```dart
try {
  await collection.getItems();
} on CItemReadException catch (e) {
  // e.key names the record; e.isUndecodable says its stored value is not an
  // item envelope. Remove it by id only then, and only when it is yours to
  // discard
}
await collection.deleteById('known-id');
```

**Ownership & collaboration.** `AtCollection` is owner-writes-only —
`update` / `updateSharedWith` / `delete` reject items whose `owner` isn't this
atsign. Collaboration is additive: each atsign owns what it creates, and
`sharedWith` grants recipients a readable copy, not write access. For a peer to
contribute, they create their own item and share it back — you never mutate
theirs in place. (`self` / `atSign` is the ownership test.)

---

## Read Methods

Each read that takes an `id` folds it to lower case and throws
`ArgumentError`, before anything is read, when it is empty or contains `.`,
`:`, `@`, whitespace or a control character. An id starting with `_` is
accepted.

### `Future<CItem<T>> get(String id, Atsign owner)`

Throws `AtKeyNotFoundException` if not found.

### `Future<CItem<T>?> getOrNull(String id, Atsign owner)`

Returns `null` if not found. Same error-propagation semantics for decode
failures.

### `Future<List<CItem<T>>> getItems({String? id, Atsign? owner})`

Returns all matching items as a list. One item this device cannot read, such
as one sealed to a namespace key it does not hold yet, fails the list with a
`CItemReadException` naming it. A read that fails in transit, such as a
timeout or an atServer that cannot be reached, fails the list with that error
itself (see Read failures below).

### `Stream<CItem<T>> getItemsAsStream({String? id, Atsign? owner})`

Yields each item as it is fetched. **An item this device cannot read is
yielded as a `CItemReadException` stream error** (not swallowed), and the
stream goes on. Listen with `onError`, or chain `.handleError(...)`, to list
the rest.

### Read failures

Two different failures come out of a read, and they are told apart by type:

| What failed | What you get | What it says |
|---|---|---|
| The record this device holds cannot be read: it does not decode, is sealed to a key this device lacks, carries an unusable `type`, or the read is refused | `CItemReadException` (`key`, `cause`, `isUndecodable`) | The record is unreadable. `isUndecodable` is true only when the record was read and its stored value is not an item envelope (not JSON, not a JSON object, no `obj`, or an unusable `type`); `deleteById` can then remove an own one. For a refused read, a decryption that fails on get or an envelope this collection cannot turn into its type, it is false: leave the record. A legacy record flagged unencrypted that does not decrypt is read as stored, so it is true |
| The read itself failed in transit: an `AtTimeoutException`, a `TimeoutException`, or an atServer that cannot be reached | The transport error itself, **not** wrapped | Nothing is known about the record; retry |

This holds for `getItemsAsStream` and for `get`, `getOrNull` and `getItems`
over it. A listener that treats every stream error as `CItemReadException`
therefore skips a record that was only slow to arrive: handle
`CItemReadException` as above and let other errors through. `isTransportFailure(Object error)`
(exported by `package:at_client/at_client.dart`) answers whether an error is
a transport failure: true for `AtTimeoutException`, `TimeoutException` and an
error that `classifyConnectionFailure` reads as an unreachable atServer or
no atServer; false for a refusal, which the atServer answered.

A stored item's `type` must be a string of at most 128 characters with no CR,
LF, U+2028 or U+2029 in it. Any other item, such as one a peer wrote with a
longer, line-breaking or non-string `type`, is unreadable:
`CItemReadException`, like any record that does not decode.

### `Future<bool> exists(String id, Atsign owner)`

Cheap presence check. Prefers the `_seenSelfIds` cache for self-owned items.

---

## Sub-collection Construction

### `AtCollection<U> subCollection<U>({required CItem<T> parent, required String subName, required Duration defaultExpiration, U Function(Map<String,dynamic>)? fromJson, String? typeTag})`

Opens a typed sub-collection scoped to `parent`. Sub-collections inherit the
parent's `eventSource`.

**Constraints:**

- `subName` is folded to lower case, must be non-empty, and must NOT contain
  `.`, `:`, `@`, whitespace, a control character or a character a key's name
  cannot hold
- `ArgumentError` thrown if the composed namespace would exceed 128 chars, the
  cap that keeps keys inside the atServer key length (max ~11 levels)

### `Future<CItem<U>?> getDescendant<U>({required List<CAncestor> ancestry, required String id, required Atsign owner, required Duration leafExpiration, Duration? intermediateExpiration, U Function(Map<String,dynamic>)? leafFromJson, String? leafTypeTag})`

Walks the parent chain from `ancestry` (from a `CSubItemUpdated` event) and
fetches the leaf item. Returns `null` if any ancestor is unavailable/expired.

- `leafFromJson` and `leafTypeTag` are **optional** — omit them if the leaf
  type's factory was already registered via
  `AtCollection.registerFactory<U>(...)`.
- `intermediateExpiration` — optional TTL for intermediate ancestors fetched
  during the walk (defaults to `leafExpiration` if omitted).
- Throws `ArgumentError` if any `CAncestor.owner` in `ancestry` is `null` (as
  happens on `CSubItemDeleted` events — cache the last `CSubItemUpdated`
  ancestry instead).

### `Future<List<OpResult>> cleanupOrphans()`

Sweeps the local keystore and removes sub-collection items whose parent chain
is broken (parent has been deleted or expired). Returns a list of `OpResult`
entries — inspect them to see which keys were removed and whether any
deletions failed. Runs asynchronously in the background when
`cleanupOrphansOnCreation: true` is passed to `atClient.collection()`.

---

## Query Builder Entry Point

### `Query<T> query()`

Returns an immutable `Query<T>` builder. See [03-query-api.md](03-query-api.md).

---

## Event Streams

| Stream                          | Type                        | Description                           |
| ------------------------------- | --------------------------- | ------------------------------------- |
| `watch()`                       | `Stream<CEvent>`            | All events below                      |
| `updates`                       | `Stream<CItemUpdated>`      | Item created or updated               |
| `deletes`                       | `Stream<CItemDeleted>`      | Item deleted (has `wasExpired` flag)  |
| `readReceipts`                  | `Stream<CReadReceipt>`      | Someone read your item                |
| `subUpdates`                    | `Stream<CSubItemUpdated>`   | Any sub-item changed (has `ancestry`) |
| `subDeletes`                    | `Stream<CSubItemDeleted>`   | Any sub-item deleted (has `ancestry`) |
| `availableEvents`               | `Stream<CItemAvailable>`    | Item's `availableAt` has passed       |
| `expiringSoonEvents(leadTime:)` | `Stream<CItemExpiringSoon>` | Item expiring within `leadTime`       |

See [04-events-api.md](04-events-api.md) for full event class fields.

---

## Namespace Budget

The SDK enforces a **128-character limit** on the composed namespace string
(the constant `maxComposedNsLength = 128`). `subCollection()` throws
`ArgumentError` before any I/O if the composed namespace would exceed
this limit.

With a 15-char application namespace and minimally-named collections, the
practical depth ceiling is **11 levels (root + 10 nested sub-collections)**.

---

## Key Naming (Internal, for debugging)

| Item type            | Key format                                         |
| -------------------- | -------------------------------------------------- |
| Self copy            | `<id>.<namespace>@<atSign>`                        |
| Recipient copy       | `<recipient>:<id>.<namespace>@<atSign>`            |
| Cached incoming copy | `cached:<id>.<namespace>@<sender>`                 |
| Read receipt         | `<receiptId>.__rr.<parentId>.<namespace>@<reader>` |

---

## EventSource Reference

```dart
enum EventSource {
  data,   // AtClient.dataEvents: all local keystore mutations + TTL expiries
  notifs, // NotificationService: cross-atSign writes via notification pipeline only
  both,   // both sources; same change may surface twice (no dedup)
}
```

**Which to pick:**

- `EventSource.data` — requires SyncService running; tightest write→event
  guarantee; locally-driven writes visible immediately
- `EventSource.notifs` — if app is primarily a notification receiver;
  locally-driven writes invisible to watch streams
- `EventSource.both` — default; works without SyncService; watch streams see
  everything but may fire twice for cross-atsign writes
