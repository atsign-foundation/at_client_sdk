# at_client examples

Runnable Dart examples for the [`at_client`](https://pub.dev/packages/at_client) package — the SDK for building apps on the [atPlatform](https://docs.atsign.com/).

## Prerequisites

- Two registered atSigns (two free atSigns available at [my.noports.com/no-ports-plans](https://my.noports.com/no-ports-plans)) with their `.atKeys` files
- Dart SDK ≥ 3.0.0

```bash
dart pub get
```

## Running the examples

Run sender and receiver in two separate terminals. Pass `--help` to any program to see all available options:

```bash
dart run bin/collections_primitives.dart --help
```

`--role` and `--other-at-signs` can be abbreviated as `-R` and `-O`.

The notifications and RPC examples, and the collections examples other
than the todos app, also take `--replay`, which chooses where a client's
notification replay starts: `resume` (the default), `connect`, `window` or
`full`. The at_client README's
[Notifications: where replay starts](../README.md#notifications-where-replay-starts)
section says what each does. These examples share one local store for an
Atsign, so `resume` and `window` start from the last notification any of
them received for it.

The collections, notifications and RPC examples run at `PqPosture.pqActive`,
as a new app should, so both sides of an example must run it to read what
the other shares. The at_client
README's [Post-quantum cryptography](../README.md#post-quantum-cryptography)
section says what that needs. A sender shares only with an atSign that has
published a key for `examples.demos`, which an atSign does the first time it
runs any of these examples, so start the receiver first; a sender started
before then waits up to five minutes for it.

### Collections — primitives
Share `String` and `Map` values between atSigns.
```bash
dart run bin/collections_primitives.dart -R sender   -O @receiver
dart run bin/collections_primitives.dart -R receiver -O @sender
```

### Collections — domain objects
Share typed polymorphic domain objects (`Dog`, `Cat` as `Pet`) using registered type factories and a typed `AtCollection<Pet>`.
```bash
dart run bin/collections_domain_objects.dart -R sender   -O @receiver
dart run bin/collections_domain_objects.dart -R receiver -O @sender
```

### Collections — generic / polymorphic objects
Mix different types (`Uint8List`, `Dog`, `Cat`, `Map`, `String`) in a single untyped `AtCollection`. Also demonstrates read receipts and event-stream watching.
```bash
dart run bin/collections_generic.dart -R sender   -O @receiver
dart run bin/collections_generic.dart -R receiver -O @sender
```

### Collections — binary data
Share raw `Uint8List` binary payloads.
```bash
dart run bin/collections_binary.dart -R sender   -O @receiver
dart run bin/collections_binary.dart -R receiver -O @sender
```

### Collections — todos app
Interactive terminal-based shared todo list, built on the `nocterm`
widget framework. There is an equivalent Flutter app at
[`packages/at_client_flutter/example/todos/`](../../at_client_flutter/example/todos/README.md)
— the two apps have been deliberately given a similar UX so you
can A/B the same scenarios across keyboard-driven and mouse-driven
front-ends, and their wire formats are byte-compatible so logging
into both with two atSigns and sharing a todo from one shows it
live in the other. Both run at `PqPosture.pqActive` in namespace
`todos.demos`, and both open their collection through
`lib/todos_tui/todos_collection.dart`'s settings: the Flutter app's
`test/todos_examples_pq_test.dart` imports that file to share todos both
ways with this app's calls.

The app is a split-pane TUI: filter chips / dashboard counts header,
list of todos on the left (keyboard-navigable), live detail pane on
the right (per-reader read-receipt timeline via
`item.receipts.query().watch()`, stitched notes via
`Query.watchWithSub`), log pane, context-sensitive footer hints.
Every command that takes input opens a modal form overlay.

```bash
dart run bin/collections_todos.dart --atsign @alice
```

Keyboard shortcuts (from the list pane):

| Key           | Action                                                      |
|---------------|-------------------------------------------------------------|
| ↑ ↓ / j k     | Move selection                                              |
| g / G         | First / last todo                                           |
| ⏎ or →        | Focus detail pane                                           |
| Esc or ←      | Back to list pane                                           |
| c             | Create todo (modal form)                                    |
| e             | Edit selected todo (modal form)                             |
| d             | Delete selected todo (modal confirm)                        |
| space         | Toggle done on selected                                     |
| n             | Add note to selected (modal form)                           |
| s             | Share selected — add atSigns (modal form)                   |
| u             | Set due date (modal form, YYYY-MM-DD)                       |
| S             | Schedule visibility via `availableAt` (modal form, seconds) |
| r             | Reverse sort direction                                      |
| /             | Live-narrow find bar                                        |
| m or Alt-M    | Open command menu (searchable)                              |
| ?             | Open help overlay                                           |
| q             | Quit                                                        |

The command menu (`m`) lists every shortcut and also includes
`Cleanup orphans` (wraps `collection.cleanupOrphans()`) and `Stats`
(composes `.count` / `.any` / `.firstOrNull` / `.groupBy` terminals
on the active query). Presets (`All` / `Mine` / `Shared with me` /
`Open` / `Done` / `Overdue`) are live `Query<Todo>` values — tapping
one swaps the stream source; the list re-narrows live as shared
todos come in.

Shared TUI plumbing (palette, presets, typedefs) lives under
`lib/todos_tui/`; the entry point and widget tree are in
`bin/collections_todos.dart`.

### Dockerstats — notification-based live telemetry
Publishes one `docker stats` sample per container per polling cycle
as a single `notificationService.send(...)` call — no AtCollection,
no keystore writes, no sync queue. Each notification carries the
JSON-encoded sample as its body, namespaced
`sample.<container>.<host>.dockerstats.demos` so a single
subscriber regex catches every container's stream.

This is the deliberate counterpart to the AtCollection-based
examples above. It demonstrates **picking the right tool for the
job**: high-frequency observations don't belong in a typed shared
dataset — they belong on a transient delivery channel
(notifications) feeding a database designed for time series. The
companion [Flutter dashboard](../../at_client_flutter/example/dockerstats/README.md)
shows the full pipeline: subscribe, persist every sample to
SQLite (no roll-up, no compaction at rest), and render charts off
the local store with one SQL `GROUP BY` aggregation per
window-change sized to the chart's pixel budget.

Real mode shells out to the `docker` CLI; simulate mode synthesises
fake hosts via a bounded random walk, useful for development
without running containers.
```bash
# Publisher — real (requires `docker` on PATH):
dart run bin/dockerstats_publish.dart \
    -a @alice -P 5s --other-at-signs @bob

# Publisher — simulated multi-host fanout:
dart run bin/dockerstats_publish.dart \
    -a @alice -P 2s --other-at-signs @bob \
    --simulate --simulate-hosts 3

# Subscriber — prints one line per arriving sample:
dart run bin/dockerstats_subscribe.dart -a @bob
```
`-P` is the polling interval. The subscriber runs with
`NotificationReplay.connect()`, as the Flutter dashboard does, so a
restarted subscriber starts from the next live sample rather than
replaying the ones it missed; start it before a publisher whose samples
it counts with `--expect`. A subscriber that stays running and reconnects
still receives the samples it missed, as long as they are within their
5-minute expiry (`ttln`).

The subscriber is the CLI counterpart to the Flutter dashboard —
prints one line per arriving sample, useful for verifying
publisher↔receiver round-trip without launching the dashboard. The
full app design, query-time aggregation semantics, and seed-DB
workflow are in the
[Flutter dashboard's README](../../at_client_flutter/example/dockerstats/README.md).

### Notifications
Fire-and-forget messaging via `NotificationService`.
```bash
dart run bin/notifications.dart -R sender   -O @receiver
dart run bin/notifications.dart -R receiver -O @sender
```
To see what `--replay` changes, run the receiver once with the default and
stop it, run the sender, then start the receiver again within 15 minutes,
the default expiry of a notification. With `--replay resume`, the default,
it delivers what was sent while it was stopped; with `--replay connect`, it
does not. Run no other of these examples as the receiver's Atsign in
between: they share its store, so one would take the backlog instead.

### RPCs
RPC-style method invocation between atSigns.
```bash
dart run bin/rpcs.dart -R sender   -O @receiver
dart run bin/rpcs.dart -R receiver -O @sender
```

### ML-KEM-1024 beside or instead of X-Wing
Starts a client that offers ML-KEM-1024 beside the X-Wing default, or with
`--ml-kem-only` instead of it, and prints the keys its Atsign advertises for
`examples.demos`. The at_client README's
[ML-KEM-1024 beside or instead of X-Wing](../README.md#ml-kem-1024-beside-or-instead-of-x-wing)
section says what each choice does. The program exits once it has its
answer, so a change start-up makes to the client's key package after that
can wait for its next start.
```bash
dart run bin/ml_kem_1024.dart -a @alice
dart run bin/ml_kem_1024.dart -a @alice --ml-kem-only
```
The program mints keys and files their private halves in the keys file it
runs against, and `--ml-kem-only` changes that enrollment's key package for
every namespace, not only `examples.demos`, so run it with a keys file you
can spare, or back the file up first. The collections, notifications and
RPC examples share `examples.demos` and run at `PqPosture.pqActive` with
the X-Wing default. Run one of them with the same keys file afterwards and
its client's key package goes back to X-Wing alone; where `--ml-kem-only`
minted the `examples.demos` namespace key, it also adds an X-Wing key back
to it.

### Signed envelopes
Signs a payload as this Atsign's enrollment, then fetches the signer's
`_apsk` from the atServer and verifies it as a reader would: once as
signed, and once with its payload changed, which is refused.
It needs one Atsign and no `--role`.
```bash
dart run bin/verify_envelope.dart -a @alice
```
The at_client README's
[Verifying a signed envelope offline](../README.md#verifying-a-signed-envelope-offline)
section says what each step checks.

## Key concepts

- **`AtClient`** — authenticates with an atServer and provides encrypted key-value get/put/notify operations.
- **`AtCollection<T>`** — higher-level API for sharing typed, expiring collections with other atSigns; supports read receipts and event streams.
- **`CItem<T>`** — wrapper around a single collection item with value, metadata (TTL, expiry), and read-receipt state.

Shared initialization logic (argument parsing, `AtClient` setup) lives in `lib/init_example_context.dart`. Domain objects used across examples are in `lib/domain_objects.dart`.
