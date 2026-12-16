# decisions.md — Rulings, measured findings & open questions

**Status:** decision record. A ruling here binds only once it has a row in
[`docs/architecture/decisions.md`](../../architecture/decisions.md); until then it
is a proposal, and [`docs/architecture/invariants.md`](../../architecture/invariants.md)
outranks it.
**Scope:** the rulings D-1..D-33 that govern the implementation-neutral `AtClient`
work, the K-1..K-18 rulings on browser at-keys custody (K-6 and K-8 superseded; K-5 re-ruled and K-12 ruled 2026-10-27; K-13 ruled 2026-10-28; K-14..K-16 ruled 2026-10-30; K-17 amended K-10 2026-10-31; K-18 ruled 2026-11-05; K-5 amended 2026-11-19), the measurements that drove them, the superseded positions from the predecessor
`plan.md`, the open questions, and a dated log.
**Lane:** this doc owns *why*, not *how* or *when*. Mechanics live in
[`design.md`](design.md); sequencing in [`implementation-plan.md`](implementation-plan.md);
gates in [`acceptance.md`](acceptance.md); the thesis in [`roadmap.md`](roadmap.md); the
non-Dart consumer story in [`js-api.md`](js-api.md).

## Table of contents

- [1. The rulings](#1-the-rulings) — D-1..D-33, then [K-1..K-18 browser at-keys custody](#browser-at-keys-custody--k-1k-18)
- [2. Measured findings](#2-measured-findings)
- [3. Superseded positions](#3-superseded-positions)
- [4. Corrections to the predecessor doc](#4-corrections-to-the-predecessor-doc)
- [5. Open questions](#5-open-questions)
- [6. Decision log](#6-decision-log)

Companion: [`enterprise-identity.md`](enterprise-identity.md) — IdP integration, enrollment
lifecycle, and the registrar asks (D-16 and OQ-14 live there).

---

## 1. The rulings

### D-1 — Injection over conditional imports (2026-08-13)

**A neutral package contains zero `if (dart.library.*)`.** Platform-specific behaviour
is supplied from outside through an injected interface, implemented by an `_io` barrel
or a platform package.

**Why.** A conditional import is a compile-time answer to a runtime question. It keeps
platform knowledge inside the layer that is supposed to be neutral, it makes the core's
dependency graph platform-dependent, and its non-native branch is a stub — the failure
mode this project exists to remove. Injection also puts the platform code where the
platform knowledge is, which is the whole point of having platform packages.

**Cost, stated honestly.** Conditional imports are cheaper and non-breaking. Injection
is neither. D-3 accepts that cost deliberately.

**Scope.** Applies to `at_client`, `at_lookup`, `at_utils`, `at_chops` and
`at_server_status`. `at_auth` is governed by the PQ program (§5, OQ-1).

**Amended 2026-08-27, and again 2026-09-14 — one shipped exception, since removed.**
`at_auth` 4.0.0-rc1 ([#2179](https://github.com/atsign-foundation/at_client_sdk/pull/2179))
shipped `lib/src/auth/probe_default.dart`, a conditional export selecting the reachability
probe: `probe_default_web.dart`, or `probe_default_io.dart` under `dart.library.io`.

It stood on 2026-08-27 because the premise of this ruling did not hold for it. D-1 rejects
conditionals on the grounds that the non-native branch is a stub. There **both branches
were real implementations, and the choice was not substitutable**: an atServer answers an
HTTP GET only when the TLS handshake negotiates `http/1.1` over ALPN, which a browser does
as a matter of course and `package:http`'s VM client does not — the same GET on the VM
lands on the atServer's line protocol and comes back `@error:AT0003`.

`at_auth` 4.0.0-rc2 removes it, with the probes and the `probeSocket` hook. `at_auth`
builds no connection of its own: its atServer check is `at_lookup`'s `checkAtSignServer`,
in the neutral `at_lookup.dart`, which asks the atDirectory and then sends
`lookup:publickey` over the `AtLookUp` the caller hands it. Which transport carries that is
the caller's injection, so the question the conditional answered no longer arises. On
2026-09-14 no package `lib/` in this repository contains `if (dart.library.`.

What it cost, and what is open. The ban specified as [`acceptance.md`](acceptance.md) T0.3
was withdrawn for the exception — it would have had to allow-list the one construct it
exists to forbid, on the day it was written — and restated as an audit requirement: a
conditional in a gated package must have **both** branches walked, the web branch by the
ratchet and the native branch by a `control`, which resolves with io semantics. The
exception that forced the withdrawal is gone; whether the ban comes back is not yet ruled.

The construct remains discouraged, and the burden stays on the conditional: two real
implementations, a documented reason why one cannot serve both platforms, an injection
escape hatch, and a control. Anything short of that is the stub case, and D-1 still
refuses it.

**Amended 2026-10-13 — at_client's crypto backends, the one exception in a package `lib/`.**
gkc chose a conditional export on 2026-10-09 for at_client's post-quantum backends:
`lib/src/crypto/backends/crypto_backends.dart` exports `crypto_backends_dart.dart`, or
`crypto_backends_native.dart` under `dart.library.ffi`, which takes X-Wing and value
AES-256-GCM from at_chops's OpenSSL backends where the loaded libcrypto supports them.
Of the burden above it meets two parts. Both branches are real implementations, the
pure-Dart one complete, and the two are byte-compatible. The reason is recorded: the
OpenSSL code needs `dart:ffi`, which a wasm build does not have, and at_client may not
import `at_chops_ffi.dart` from anywhere a web build reaches
([PQ design](../pq/design.md#openssl-backends-behind-a-conditional-export-at_client)).
It has no injection escape hatch: `AT_CHOPS_LIBCRYPTO_PATH` chooses which libcrypto
loads, not which implementation runs. Its control came with the 4.0.0 io split: at_client is in the wasm gate
(`.github/wasm_gates.yaml`), whose control asserts the VM walk of
`package:at_client/at_client.dart` reaches `crypto_backends_native.dart` and `dart:ffi`.
The same release also picks `at_rpc.dart`'s logging handler by `dart.library.io`; that
conditional is not yet recorded here.

### D-2 — No throwing stubs (2026-08-13)

**A capability a platform lacks must be unreachable there, not reachable-and-explosive.**
`throw UnsupportedError` in a core platform-capability fallback is a defect, not a port.

**Why.** It is precisely the "compiles but fails at runtime" outcome, hand-written. A
stub converts a build error into a production error and moves the discovery point from
CI to a user.

Enforced by [`acceptance.md`](acceptance.md) T0.4, with an explicit allow-list for
legitimate uses (e.g. a read-only `AtKeysIo` subtype refusing `write`).

### D-3 — Breaking majors are accepted (2026-08-13)

`at_lookup` 4.x, `at_client` 4.x and `at_utils` 4.x are expected. Specifically:

- `Socket getSocket()` leaves `AtConnection`
- the hardcoded `HiveAtPersistenceFactory` is removed (`at_auth`'s
  `atServerStatus ??= AtStatusImpl(...)`, listed here too, went in `at_auth` 4.0.0-rc2)
- `dart:io File` leaves the `AtClient` public surface
- `at_utils.dart` stops exporting `pseudo_server_socket.dart` and `app_config.dart`

**Why.** D-1 rule 2 — a default that names an implementation re-imports the native
graph regardless of what the caller injects. There is no additive way to remove a
default, so neutrality is unreachable without a break.

**Precedent.** The PQ program already took this decision for `at_auth` 4.0.0 (S-5):
drop the `FileAtKeysIo` default, require injection. Consistency across the SDK argues
for the same shape everywhere.

**Bound.** "No regression on native" remains a **behavioural** commitment — native code
paths keep their current behaviour and the native suites stay green. It is explicitly
not an API-compatibility commitment.

### D-4 — `at_client_web` is the only new package for now (2026-08-13)

**Amended 2026-10-18 and 2026-11-20 — the package is `at_client_web`.** The Dart package was named `at_client_wasm` from 2026-10-18 until 2026-11-20, when it was renamed `at_client_web`; `at_client_wasm` in older text and in the log below means it. The npm facade stays `@atsign/at-client-web`.

Flutter and CLI platform-implementer packages are named as the eventual shape and
deferred. `at_client_flutter` is in scope as a breaking-change **consumer**;
`at_onboarding_cli` and `at_cli_commons` likewise.

**Why.** The web implementations have no home today and must be built. The native ones
already exist and work; relocating them into new packages is churn that buys nothing
this project needs.

### D-5 — Native implementations live in `_io` barrels, not new packages (2026-08-13)

Each neutral package gains a second barrel — `at_lookup_io.dart`, `at_utils_io.dart`,
`at_client_io.dart` — exporting the neutral barrel plus the native implementations.

**Why.** This is the seam D-3 requires and D-4 declines to build a package for. It
resolves the tension directly: the native code stays where it already lives (no
relocation, no new pubspecs, no dependency-direction problems), while leaving the
neutral barrel's import graph clean. Consumers add one import line.

**Precedent:** `at_auth_io.dart` under the PQ program's S-5, and the existing
`at_chops.dart` / `at_chops_ffi.dart` pair, which has held its separation successfully.

**Amended 2026-10-07 — storage backends get a barrel each.** at_client's storage backends
are not native code for `at_client_io.dart` to collect. Each has its own barrel
(`package:at_client/hive.dart`, `sqlite.dart` and `memory.dart`), so an app picks a backend
by its import (D-25). `at_client_io.dart` isn't built yet; when it comes with the WASM work,
it re-exports the backend barrels along with the native implementations above.

### D-6 — The structural gate is primary; the compiler is not a gate (2026-08-13)

[`acceptance.md`](acceptance.md) T0 (dependency-tree walk) ranks above T1
(`dart compile wasm`), and a green T1 may not be cited as evidence of WASM-readiness
without T0's result beside it.

**Why.** Measured: `dart compile wasm` accepts `dart:io` and `dart:isolate` (§2.1). The
compiler is blind to the two libraries that dominate this port's surface.

**Strengthened by D-7.** Under dart2js the compiler catches *less* still — only
`dart:ffi` and `dart:mirrors` (§2.4). Choosing dart2js makes T0 more load-bearing, not
less.

### D-7 — dart2js is the compile target for the JS/TS artifact (2026-08-13)

The npm artifact described in [`js-api.md`](js-api.md) is built with `dart compile js`.
dart2wasm stays available at zero cost.

**Why.** The facade source is **identical** for both compilers — same
`dart:js_interop`, same `@JSExport`, same `.toJS` — so this is a packaging decision, not
a design one, and it is reversible. Measured on the same source, dart2js gives a single
77 KB file (24.5 KB gzipped) against dart2wasm's four files at ~25 KB gzipped: **size
parity**, plus universal browser support, trivial bundling, no CSP allowance, and correct
`is`/`as` on interop types. For a library that other people bundle, every remaining
factor favours dart2js. Precedent: Sass, the most-consumed Dart library on npm, ships
dart2js.

**Consequences that must not be lost** (detail in [`js-api.md`](js-api.md) §3):

- `dart:html` and `dart:js` stop being compiler-rejected, so "do not import them" becomes
  a **policy** enforced by [`acceptance.md`](acceptance.md) T0.1 rather than by the
  toolchain. It is kept in order to leave dart2wasm open.
- Open question C1 changes character: `cryptography`'s Web Crypto path becomes reachable
  under dart2js, which may remove the deferred Argon2id work
  ([`design.md`](design.md) §2.10).
- **Neutrality is unaffected.** `dart:io` compiles and then throws under *both*
  compilers (§2.4).

### D-8 — The JS facade lives in `at_client_web`; D-4 is not amended (2026-08-13)

No new Dart package. The facade sits at `packages/at_client_web/lib/src/js/` with its
entry point at `web/at_client_js.dart`, and the npm package is a build artifact
(compiled `.js` + hand-written `index.js`/`index.d.ts`), not a pub package.

**Why.** `dart compile js` compiles a *program*, so the facade is an entry point rather
than a library; packages ship entry points routinely. It is reachable only from that
`main()`, so it tree-shakes out of any Dart app importing `at_client_web` as a library —
Dart consumers pay nothing.

**Amended 2026-09-02 — see D-23.** The clause *"hand-written `index.js`/`index.d.ts`"* is
**superseded**. D-23 rules that the JS surface is authored **once in TypeScript**, with both
`.js` and `.d.ts` **generated**; neither output is hand-edited. Everything else in D-8 stands
— the facade is still a build artifact of `at_client_web`, not a pub package. This pointer
exists because a faithful reading of D-8 alone regenerates the hand-written position, and
has already done so at least once.

### D-9 — Keys cross the JS boundary as strings; events as callbacks (2026-08-13)

`AtKey` and `AtValue` are never materialised in JavaScript.

**Amended 2026-08-18.** As ruled 2026-08-13, keys crossed as the wire form
(`public:phone.wavi@bob`) because `AtKey` has no JSON codec — every codec in
`packages/at_commons/lib/src/keystore/at_key.dart` belongs to `Metadata` (`:627`/`:661`)
or `AppMetadata` (`:852`/`:862`) — and `AtKey.fromString` is lossy on metadata. **D-10
removes the flat plane those wire-form keys belonged to**, so the rationale changes: it is
no longer "keys cross as strings because they have no codec," it is **"no raw key plane is
exposed at all,"** codec or not. `AtKey`/`AtValue` remain excluded either way; the reason
is now structural rather than a workaround for a missing codec.

Separately, and unaffected by D-10/D-11: `Stream` has no JS bridge in any Dart SDK,
official or community, so every event surface is `subscribe(cb) → unsubscribe` — including
`AtCollection`'s eight stream-returning members (`js-api.md` §5.2 F-findings).

### D-10 — Collections are the sole JS/TS data plane; the flat plane is removed (2026-08-18)

The flat key/value plane specified in the original `js-api.md` §5.2
(`put`/`get`/`putBinary`/`getBinary`/`delete`/`exists`/`getKeys`/`getMeta`/`putMeta`) is
**removed** from the JS/TS surface, not deprecated in place. `AtCollection<T>`
(`packages/at_client/lib/src/collections/collections.dart`) is the sole data plane. A JS
consumer cannot address a raw protocol key.

**Why.** Two things changed since D-9 was ruled: `AtCollection<T>` shipped in `at_client`
3.12.0 (`df1272374`, 2026-04-27) as the supported successor to the deprecated
`at_collection/` tree, and it is JSON end-to-end — `CItem.toJson()` emits
`{'type', 'obj'}`, persisted with `jsonEncode` — so it costs nothing to bridge that the
flat plane's wire-string keys did not already cost. Retaining both would mean documenting
and testing two parallel data-access idioms for one protocol; retaining only the flat
plane would mean shipping the weaker, more Dart-specific API to the audience (JS/TS
developers) least equipped to work around it.

**Retained, not part of the flat plane removed:** `create`/`close` (lifecycle),
`waitUntilCaughtUp`/`isInSync` (`SyncService` — collections read a local synced store and
are silently stale without it), `notify`/`notificationStatus` (`NotificationService` —
sending to another atSign is not a collection write). See `js-api.md` §5.3.

**Cost, stated honestly.** A JS/Dart mixed fleet loses the ability to read/write arbitrary
protocol keys from JS. This is accepted because no consumer profile in `js-api.md` §0
(browser SPA, Node service, TS AI agent) has asked for raw key access — all three want
structured, typed records.

### D-11 — The Dart gear is typed via a declared `typeTag`; app types are never compiled into `at_client_web` (2026-08-18)

The JS and Dart gears mesh at exactly one point: the wire `typeTag`, a plain `String`.
Layer B (§2.3 of the Layer A/B/C design note) holds the machinery for declaring and
honouring tags; it never contains an app-specific collection type (`Todo`, `BlogPost`).

**Why.** Measured (§2.6 below): `_rehydrate` looks up factories by the tag stored on the
envelope (string-keyed, JS-compatible), but `_resolveType` stamps the write-side tag from
`obj.runtimeType` (a reified Dart `Type`, not JS-compatible). An untyped JS binding — one
`AtCollection<dynamic>` with TS generics as compile-time phantoms — would therefore write
every record under `type: 'n/a'`, making a JS client and a Dart client unable to share a
collection as equals. That is a product defect, not a binding nicety, so the untyped
design is rejected in favour of a facade that requires a declared tag per collection.

**Cost, stated honestly, and left open.** Honouring a declared tag on writes requires
overriding `_resolveType`, which upstream does not expose today. Until an additive
`writeTypeTag` ships upstream (preferred) or the facade adopts a bounded carrier-class
shim (fallback, verified mechanically viable via `CItem.toJson()`/`jsonEncode`), **the JS
surface is read-compatible with typed Dart peers but not write-compatible.** See
`js-api.md` §11 JS-7 and §5.2.

**Status, 2026-11-14.** Route A is now implemented upstream: at_client 4.1.0
(unreleased) adds an optional `writeTypeTag` to `AtClient.collection` and
`AtCollection.subCollection`, which stamps items written without a registered factory
instead of `n/a`. The same change adds a per-client reopen check: `AtClient.collection`
throws `ArgumentError` when a namespace already open on the client would stamp a new item
with another tag than the new open asks for. The JS binding has not yet adopted
`writeTypeTag`, so JS writes still stamp `n/a` until it does; the read-only
compatibility described above stands for JS consumers today.

**Status, 2026-11-16.** The Dart-side collections adapter (`JsCollectionsAdapter`) passes
the JS `type` as `writeTypeTag`, so a record it writes carries the declared tag. JS
consumers still write `n/a` until the `@JSExport` facade exposes the adapter, and T6.9
(a record written by the JS facade) stays expected-red until then. The adapter scope is
set by D-27.

**Status, 2026-11-24.** The `@JSExport` facade (`BridgeCollection`) now exposes
`JsCollectionsAdapter`, which passes `type` as `writeTypeTag`, so JS writes carry the
declared tag and T6.9 is no longer expected-red.

**Bound.** Compiling app types into `at_client_web` — even as an opt-in — is rejected
outright: it would force every JS app into a Dart build step, destroying the
`npm install` story this entire project exists to deliver.

### D-12 — Client storage is one injected bundle, and it owns the sync queue (2026-09-05)

`at_client` gains a storage abstraction of its own: a single object owning **both** the
local keystore and the sync queue. This supersedes [§2.3](design.md#23-the-sync-queue)'s
design of a separate spec interface for the queue, and S3 with it. Three implementations
are in scope — the Hive-backed default, a SQLite-backed one, and an in-memory one that
touches no disk at all.

The abstraction is `at_client`'s, not an extension of `at_persistence_secondary_server`'s
`AtPersistenceBundle`. That package is owned by `at_server` and reaches this tree through
a `dependency_overrides` git ref, so extending it would mean a coordinated cross-repo
change and a publish before `at_client` could depend on the result.

**Why one bundle rather than two interfaces.** The keystore and the queue choose their
storage independently today, under two different keys, and neither key is the principal.
The keystore goes through `StorageManager` to `_factory.initialize(atSign, path)`; the
queue reads `preference.hiveStoragePath` and, when it is null, opens on the **global**
Hive instance under a box named from the atSign alone. The null case is exactly the
injected-keystore case, so a caller that injects a store today gets an isolated keystore
and a silently *shared* queue — and an "in-memory" store that still writes a Hive box to
disk. One owner makes both unrepresentable rather than guarded against.

**Ownership and lifetime.** The bundle refuses a second opener: ownership is enforced
inside the bundle rather than by a registry `at_client` keeps, so a backend cannot forget
the check and bundles `at_client` never sees are covered too. The claim is released when
the client closes, and `stop()` is what releases it.

**What this resolves.** [OQ-3](#5-open-questions), for storage: the capability hangs off a
factory rather than `AtClientPreference`. `AtClientPreference.hiveStoragePath` is
deprecated in this major, its successor being a bundle injected through a new static
factory on `AtClient` — which builds *and* wires, closing by construction the hole where a
client came back with its service getters throwing. Deprecating `AtClientManager` is the
direction of travel; where its `AtSignChangeListener` capability goes is deferred, because
that capability exists only to announce that a global current atSign changed.

**Surface (ruled 2026-09-05).** The owner of a claim is the client object, compared by
identity — not the instance key, which for a legacy client is the bare atSign and so cannot
tell two legacy clients of one atSign apart. Whether a release closes the storage is the
bundle's own `closedByClient` — false by default, true for the store a client builds for
itself (X6 put the flag on the bundle on 2026-09-06; the fix-forward of 2026-09-07 made the
client-built store such a bundle too, and this read "owned storage is closed on release;
injected storage is only detached, the client knowing which it has" until then). After
detach, only the same
principal may re-attach until `clear()` runs — the bundle remembers who held it last, so a
different enrollment cannot inherit records it cannot decrypt and pushes it cannot make.
A deliberate hand-over is `forgetPrincipal()`, which lifts the last-holder guard while keeping
every record;
`clear()` empties keystore and queue together and forgets the principal too, so a
half-cleared store is unrepresentable and getting past the guard never costs the records. The surface is in
[`design.md`](design.md#22-storage-bootstrap) §2.2.

**Cost, stated honestly.** `stop()` is the atSign-switch-away path, so releasing storage
there means switching back reopens a cold store and pulls again. That is accepted. It is
not free: a cold store is precisely the condition under which a local-first write followed
by a read routed to the atServer loses the race, which is how this was found. `start()`
does not rebuild what `stop()` nulls, so a stopped client must never be handed back. The
manager's same-atSign short-circuit already refuses one, and nothing else in production
reaches a cached client; X1 pins that guard before X4 changes `stop()`, since the guard is
what a released client's safety then rests on. (Amended 2026-09-05: first written as "two
paths hand back a stopped client" — one was already guarded, the other has no caller.)

> **Superseded 2026-11-13** with D-18's reversal: there is no remote-only bundle, so the four items below are not needed for the browser lane. `portalSession` runs an ordinary client on `InMemoryAtClientStorage`, and remote-only is the client's routing preference (`AtClientPreference.remoteLocalPref = RemoteLocalPref.remoteOnly`), not a storage. Sync still runs under that preference: a put or delete goes to the atServer unless its request options set `useRemoteAtServer = false` explicitly; only that keeps a write local, queued for sync, and sync is what carries it to the atServer. Item 3 was built for its own sake (D-25) and stands.

**Amended 2026-09-06 — the gateway must admit a remote-only bundle.** D-17 ships the
browser lane on a bundle that keeps no durable records, and D-18 makes that bundle the
*only* injection route rather than a second one alongside it. Four things this interface
must therefore permit. None is a change of direction; each is the difference between *"one
bundle owns the keystore and the queue"* and *"one bundle is the only way storage is
supplied"*, which is the property the browser lane needs.

1. **A no-op sync queue is legal.** A remote-only bundle has nothing to enqueue: its writes
   are already at the atServer when `put` returns. `syncQueue` should stay non-nullable —
   nullability pushes a `?` through every call site for one caller's benefit — but the
   contract must *say* that a queue which never enqueues and always reports empty satisfies
   it. Otherwise the first invariant written as "a write leaves the queue non-empty"
   silently outlaws the browser.
2. **A keystore that is not durable is legal.** `keyStore` is typed to `AtKeyValueStore`,
   which is already enough; what is missing is the statement that a **write-through**
   implementation, whose misses go to the atServer, satisfies it. The seam exists —
   `LocalSecondary` takes both halves as constructor parameters (`local_secondary.dart:110-111`)
   — only the contract is silent.
3. **No `isLocalStoreRequired` gate on the bundle path.** `at_client_impl.dart:824` throws
   when a keystore is injected while `preference.isLocalStoreRequired` is false. Under a
   bundle that question stops being meaningful: the bundle *is* the store, and whether it
   happens to be durable is its own business. **X4 must not carry this guard onto the
   factory it introduces.** *(Built 2026-10-08, D-25: storage passed is used whatever the
   flag says, at every entry point, and the guard on an injected keystore is gone.)*
4. **`clear()` and the principal guard must survive a store with no durable half.** Both
   stay meaningful — an in-memory cache is still principal-specific, and `AT0009` is still
   the failure being designed out — but neither may assume there are records on disk to
   empty, nor that `close()` has a file to close.

**And the three backends stay open.** D-17 fixes the browser *default*, not the capability:
the Hive, SQLite and `:memory:` bundles this decision ships remain injectable everywhere,
including in a browser that chooses to pay for one. Keeping `package:at_client/sqlite.dart`
a separate barrel is what makes that a consumer's choice rather than a payload tax.

### D-13 — Local storage is isolated per (atSign, enrollmentId), not per atSign (2026-09-05)

A client's local keystore and sync queue are keyed by the **enrollment**, not by the
atSign alone. Two enrollments of one atSign on one device get **separate** stores.

**Why.** An enrollment holds key material only for its granted namespaces; a scoped
enrollment and a differently-scoped one on the same atSign hold different secrets and see
different records. Sharing a store between them would hand one enrollment records and
pending writes belonging to another's scope — the very boundary
[D-12](#d-12--client-storage-is-one-injected-bundle-and-it-owns-the-sync-queue-2026-09-05)'s
claim exists to keep. Storage granularity must match the enrolled principal — the
`(atSign, enrollmentId)` pair the instance cache keys on — not the atSign. (This is a
different sense of "principal" from D-12's, which names the *claim holder* as the client
OBJECT by identity; here it is the *storage-identity* granularity. Two senses, one word —
qualify at each use.)

**The defect this names.** Today storage is keyed by the atSign alone, a survival of the
one-client-per-atSign era: the keystore box is `sha256(atSign)`, the sync-queue box is
`syncqueue_<sha256(atSign)>`, and `AtClientImpl` takes `preference.hiveStoragePath`
verbatim — nothing derives a per-enrollment storage path. Two enrollments handed the same
path therefore share one box; on the global Hive instance they are literally one store.
`HiveInstances.forPath(path)` isolates by *path*, but nothing makes two enrollments *use*
different paths, and the per-atSign "refuse the second client" guard built during X4
merely hid the collision rather than isolating the data.

**Resolved — the isolation key.** See
[D-14](#d-14--the-storage-isolation-design-2026-09-05). Neither route below was taken: both
changed production's on-disk layout for a case that does not occur in production (one
enrollment per atSign per process). Production keeps one storage path per atSign, and the
per-enrollment discriminator is *test-supplied* where a single process stands in for several
enrollments, with a per-location guard catching accidental sharing. The declined routes were a per-enrollment subdirectory
(`<hiveStoragePath>/<enrollmentId>`) and the enrollment in the box name
(`sha(atSign|enrollmentId)`, cross-repo).

**Consequences for X4.** The release semantics (`stop()` releases storage) are sound and
become *safe* once storage is per-enrollment: no sibling shares a client's box, so closing
on release cannot pull the store out from under another enrollment or an in-flight sync
round. The per-atSign guard comes out — it is the wrong shape, replaced by
[D-14](#d-14--the-storage-isolation-design-2026-09-05)'s per-location guard. PR #2208 (the
release half) was paused behind this ruling; its release code was kept, its guard reworked.

### D-14 — The storage-isolation design (2026-09-05)

Resolves [D-13](#d-13--local-storage-is-isolated-per-atsign-enrollmentid-not-per-atsign-2026-09-05)'s
open isolation key. Two facts ground it: `HiveInstances.forPath` (pinned upstream, #2776)
opens the keystore on a distinct instance per canonical path, and the spike's `AtSyncQueue`
opens the queue on `forPath` too — so two clients of one atSign at **different storage
paths** already get separate stores today. What D-13 named as the defect is only that
nothing makes two enrollments *use* different paths, and nothing catches it when they don't.

⚠️ **Two words, kept distinct throughout, because they are not the same thing.** A
**storage path** is where an impl's files sit — the value it is constructed with. A
**location** is the identity of the store those files hold: the path *plus* everything else
that decides which records resolve there, defined by the per-location guard below. One
path can hold two locations, which is why a directory-only key was wrong.

**1 — Production unchanged; the discriminator is test-supplied.** `at_client` never derives
a per-enrollment path. A production client hands one storage path per atSign, exactly as
today — no migration, no cross-repo change, no reliance on `enrollmentId` (which is null when
storage opens: `_init` builds the store before the id settles). Isolation per **enrolled
principal** (D-13's sense) holds in production because two enrollments of one atSign are two
OS processes with two storage directories, and
[D-12](#d-12--client-storage-is-one-injected-bundle-and-it-owns-the-sync-queue-2026-09-05)'s
claim already refuses a different **claim holder** (D-12's sense) inheriting a store.
`enrollmentId` is a *test-fixture* discriminator only — one test process standing in for
several. This is a third route, chosen over D-13's declined two (per-enrollment
subdirectory; enrollment in the box name), both of which changed production layout for a
case that does not occur in production.

**2 — Each impl decides its own location.** What an `AtClientStorage` is constructed with is
a storage path — `HiveAtClientStorage(storagePath)`, `SqliteAtClientStorage(dbPath)`,
`InMemoryAtClientStorage` (`:memory:`) — and the impl derives its location from that path
together with whatever else decides which records it resolves to (the per-location guard
below). Not derived from
`enrollmentId`, and not a neutral path *string* on `AtClient` — D-12 rejected that, since it
leaves `at_client` constructing the backend. To isolate, construct impls with distinct paths.

**3 — A per-location guard, enforced by the base.** Each impl reports a canonical `location`
identity; `AtClientStorageBase` keeps a static registry and refuses to open a second storage
at a location already open. The identity is the *store*, not merely where its files sit: the
Hive canonical dir **plus the atSign**, the SQLite db-file plus the atSign, and a
unique-per-instance token for in-memory (so two in-memory stores never falsely collide). Both
halves are needed — a box name derives from the atSign, so two atSigns under one directory are
two boxes that share nothing, and a directory-only key would refuse them. The e2e fixtures do
exactly that, sharing `test/hive/client` across atSigns. (First written here as "the Hive
canonical dir"; building it showed that key is too coarse, and the test *two atSigns sharing
one directory both open* now pins it.) This
is the correctly-shaped replacement for X4's per-**atSign** guard, which blocked legitimate
distinct-location multi-enrollment and did not generalise to SQLite. N clients of one atSign
at N distinct locations pass; two at one location throw, the error naming the location and
the last **claim holder** — which `principalOf` renders as `atSign|enrollmentId`, so it
carries the enrolled principal too.

**4 — `storage:` is injected on both doors.** An optional `storage:` parameter on the direct
factory (`buildAtClient`, as later ruled), threaded through `AtClientManager.setCurrentAtSign`
(since deprecated in favour of `Atsign.open` plus `AtClientManager.use`); omitting it builds the
default Hive impl from the preference's storage path (`preference.hiveStoragePath`,
deprecated per D-12).
Production omits it. The manager's `refuseChangedStoragePath` short-circuit check comes out —
the per-location guard subsumes it.

**5 — Multi-enrollment fixtures use direct `create`.** The manager is single-current —
`setCurrentAtSign` stops the previous client on any real switch — correct for production (one
enrollment per atSign) but unable to hold two live enrollments of one atSign. A fixture
simulating several builds each via direct `create` with its own injected located storage,
mirroring the reality that they are separate processes with separate managers.
`AtClientManager.use(client)` has since added the other half: it makes a caller-owned client
current without stopping the one it replaces.

**6 — Lifecycle.** A location is registered when its backend opens and released only when it
closes — never on detach, since a detached-but-open backend still occupies the location.
Storage closes on `stop()` when its bundle says so — `closedByClient`, true for the store a
client builds itself and false by default for one handed in (X4 ruled this by origin, owned
against injected; X6 moved it onto the bundle; the fix-forward of 2026-09-07 finished the
move). A borrowed bundle is only detached, so the *caller* owns the close (D-12) and can hand
one store to successive clients; a principal change hands a bundle over open whichever it
is, the incoming client closing it. A shared
**test helper** owns the whole per-enrollment lifecycle — it builds the located storage and
the client, tracks both, and in `tearDown` stops every client and closes every storage — so a
forgotten cleanup cannot leave a location registered and trip the next test's guard.

**Consequences.** X4a is **at_client-only, not cross-repo**: the isolating mechanism
(`forPath`) is merged upstream and already wired on the spike for both keystore and queue.
⚠️ It is **not** on trunk — trunk carries no `dependency_overrides` at all and resolves a
published `at_persistence_secondary_server` that predates it, so X4a must port the pin and the
queue's `forPath` there before a per-location guard means anything. Beyond that port X4a adds the
per-location guard, the `storage:` injection, the impl `location` report, and the fixture
rewrite behind the helper — and corrects the stale `hive_at_client_storage.dart` NOTE
(distinct paths *do* isolate; only same-location collides). X4a lands on #2208's branch, so
X4 and X4a ship as one PR: #2208 keeps its release code, e2e keystore initializer and fixture
fixes, and its per-atSign guard is replaced in place by the per-location one.

### D-15 — The transport is the third leg of the platform bundle, injected at the doors (2026-09-13)

How a client reaches its atServer is the application's to supply, the way its keys
store and its storage bundle already are. at_lookup declares `AtLookUpFactory`, a
function from what a connection is *for* (the atSign, the root domain, the
authenticator or null, an optional `SecondaryAddressFinder`, the client config) to an
`AtLookupMuxable`; `secureSocketLookUps({config, onConnect})` in `at_lookup_io.dart` is
the default over TLS on TCP and the one file in at_lookup's io barrel that names the
transport. Every entry point into at_client — `Atsign.open`, `activate`, `enroll`,
`resumeEnrollment`, `authenticatesAs`, `buildAtClient`, and `AtServiceFactory.atClient`
until at_client 4.0 removed it — takes `lookUps:` beside `keys:` and `storage:`; the client holds it, and its own
connection, sync's, the monitor's, the activation and enrollment handshakes and the
connection a retrofit re-derives on all come from it. The eight decisions behind the
shape (a function rather than a bundle object; the doors rather than the preference;
the existing `atLookUp:` instance parameters kept; the preference's TLS fields
deprecated; at_auth takes instances; the type and default live in at_lookup; the CLI's
proxy convention becomes the first non-default factory; built in the lifecycle PR) are
ruling 8 of [the client-lifecycle ledger](../client-lifecycle/decisions.md). It is
recorded here because it is T9, and because it closes [OQ-3](#5-open-questions) for the
transport.

**Why a function, and why at the doors.** The other two legs are objects because they
carry state; a transport carries none the factory cannot capture, so a function is the
whole of it, and the root domain stays a per-call argument from the preference or the
verb, so where the atDirectory is does not move. `AtClientPreference` was the wrong
home for the same reason it was the wrong home for storage: it is serialisable tuning,
and a transport is a live object. `AtServiceFactory` was the other candidate and takes
the factory rather than owning it, so the one override anyone ships keeps working.

**The seam rule.** Exactly one place in at_client names the TLS transport:
`defaultLookUps` in `lib/src/lifecycle/lookups.dart`, which builds the default from the
three deprecated preference fields and answers with the TLS defaults when no
preference is in reach. Every other file takes the factory it is handed; a service
that holds the client as its interface takes the factory through its `create()`, the
way it takes `connection`, rather than reading it off the impl; at_client's public
barrel re-exports `AtLookUpFactory` and `AtCommandExecutor` from at_lookup's main
barrel and only `secureSocketLookUps` from `_io`; and at_auth is handed instances,
never the type. The Hive default in `at_client_factory.dart` is the storage leg's
equivalent seam. A change that imports `at_lookup_io.dart` for the type alone is a
regression against the ratchet, and was one for a day: the leg first landed with seven
at_client files importing the io barrel, measured against the two the plan recorded,
and was brought back to one plus the barrel the same day.

**What it means for `at_client_web`.** A platform implementer is three objects handed
to the doors and no fork of at_client: a WebSocket-backed `AtLookupMuxable` behind an
`AtLookUpFactory`, a SQLite-wasm `AtClientStorage`, an IndexedDB-backed
`WrittenAtKeysIo`. Until T4 gives it an io-free `AtLookupImpl` to construct, the web
factory implements `AtLookupMuxable` itself; the factory returns the interface, so
nothing about the shape waits on T4.

> **Amended 2026-11-13** with D-18's reversal: the storage leg V1 hands the doors is `InMemoryAtClientStorage`, not a remote-only `AtClientStorage`. `portalSession` runs an ordinary client on `InMemoryAtClientStorage`, and remote-only is the client's routing preference (`AtClientPreference.remoteLocalPref = RemoteLocalPref.remoteOnly`), not a storage. Sync still runs under that preference: a put or delete goes to the atServer unless its request options set `useRemoteAtServer = false` explicitly; only that keeps a write local, queued for sync, and sync is what carries it to the atServer. The transport text is unchanged.

**Amended 2026-09-14 — which storage leg V1 hands the doors.** Under
[D-17](#d-17--v1-ships-remote-only-the-local-store-is-a-bundle-choice-not-a-removed-capability-2026-08-30-amended-2026-09-06)
and
[D-18](#d-18--remote-only-is-delivered-as-an-atclientstorage-implementation-not-by-making-localsecondary-nullable-2026-08-30-amended-2026-09-06),
the browser V1 default is a remote-only `AtClientStorage`. The SQLite-wasm one above is
the V2 default, and injectable before that once
[at_server#2754](https://github.com/atsign-foundation/at_server/issues/2754) gives SQLite a
web open path. The three-object shape is unchanged.

**What is still breaking, and what is additive.** The factory's parameter list is the
one new public shape a later widening would break, since every factory an application
wrote stops matching the typedef; it stays a bare function because what a web transport
needs is captured in the closure and nothing in this doc set asks for more per call.
Additive when wanted, and not owed now: an address-finder parameter at the doors (T7's
web finder; `buildAtClient` already takes one) and a platform-default registration so
the core stops building the Hive and TLS defaults itself. at_lookup's own major stays
where it was: T3 (`Socket getSocket()` on `AtConnection`), T4 (the three io-typed
factories `AtLookupTransport` bundles), T5 (`at_lookup_io.dart` absorbs the socket
util) and T8 (publish 4.0.0) — which is also why the factory type still reaches
`dart:io` transitively today, through the main barrel's export of
`secure_socket_util.dart`.

**Deprecated by this ruling.** `AtClientPreference.decryptPackets`, `tlsKeysSavePath`
and `pathToCerts`, read by the default factory until they go in 4.0; the replacement is
`secureSocketLookUps(config: SecureSocketConfig(...))` as `lookUps:`.

**Amended 2026-10-23 — at_lookup's major.** T3–T7 are done in at_lookup 4.0.0-rc1, and
only T8 (publish) remains. `AtLookupTransport` keeps its name and takes
`transportFactory:` in place of the socket factories; `secureSocketTransport(...)` and
`secureSocketLookUps(...)` keep their signatures, so the doors above are unchanged. T5
moved `secure_socket_util.dart` behind `at_lookup_io.dart`, so the factory type no longer
reaches `dart:io` through the main barrel; `wasm_shakedown` gates it. The web factory
no longer implements `AtLookupMuxable` itself: `webSocketLookUps()` in
`at_lookup_web.dart` builds an `AtLookupImpl` over a `WebSocketTransport`, and resolves
the atServer through the atDirectory's HTTPS face (OQ-7). The web default is that
**direct** path; `fixedAddressWebSocketLookUps` (one fixed atServer, no directory lookup) is
dev-only, because a proxy ends TLS and sees the authenticated session.

**Web back-pressure: bounded, then closed.** A browser WebSocket cannot pause, so the
TCP back-pressure the native transport relies on does not exist there.
`WebSocketTransport.inbound` is bounded in bytes (`maxInboundBytes`, default 10,240,000, the
listener's default `bufferCapacity`); on overflow the transport closes the connection with a warning log,
and recovery is reconnect + sync. The `AtTransport` contract and
`AtLookupMuxable.notifications` state the split: native, TCP back-pressure; web, bounded,
then closed. `flush()` waits for `bufferedAmount` to fall to the high-water mark, bounded by
`flushTimeout`.

---

### D-16 — The browser lane keeps enterprise identity possible (2026-09-13)

An enterprise that manages atSigns from its own identity provider (Microsoft Entra, Okta)
wants its directory to be the system of record: directory events provision, enroll,
disable and re-enable an atSign with no human in the loop.
[`enterprise-identity.md`](enterprise-identity.md) maps that lifecycle onto what `at_auth`
and the atServer expose, and names what is missing — an atSign-level disable on the
atServer, and unattended provisioning on the registrar. Its
[section 5](enterprise-identity.md#5-constraints-the-browser-lane-must-not-violate) lists
the constraints E1–E7 the browser lane must not violate while that work is outstanding,
among them redirect-based OIDC only and no new process-global state.

**Why.** Enterprise identity is an adoption blocker, not a program blocker: nothing in it
stops the browser lane shipping, but a browser lane that closed one of those doors would
stop an enterprise adopting it. None of the constraints requires the IdP integration to be
built.

---

### D-17 — V1 **ships** remote-only; the local store is a bundle choice, not a removed capability (2026-08-30, amended 2026-09-06)

> **Narrowed 2026-11-13** with D-18's reversal: the V1 session runs on `InMemoryAtClientStorage`, not a remote-only bundle. `portalSession` runs an ordinary client on `InMemoryAtClientStorage`, and remote-only is the client's routing preference (`AtClientPreference.remoteLocalPref = RemoteLocalPref.remoteOnly`), not a storage. Sync still runs under that preference: a put or delete goes to the atServer unless its request options set `useRemoteAtServer = false` explicitly; only that keeps a write local, queued for sync, and sync is what carries it to the atServer. Where the text below says "remote-only storage bundle" or "inject a different bundle", read "the remote-only routing preference" and "pass a different storage or preference". The payload and cost statements stand: no SQLite, VFS or Hive is shipped, and every `get` is a round-trip.

The first browser release ships a **remote-only storage bundle** as its default: no
SQLite, no VFS, no `sqlite3.wasm`, no Hive in the shipped browser payload. A local store
becomes the default in V2, as a speed optimisation.

> **Amended 2026-09-06.** This was first written as *"there is no local store in the
> browser"*, which over-claimed. D-12 makes client storage an injected bundle, so
> remote-only is **one implementation of that interface** — not a mode, and not a removed
> capability. SQLite (including the `:memory:` backend D-12 ships), Hive, and any other
> backend stay injectable through the same gateway, in the browser as anywhere else. What
> V1 fixes is the **default and the shipped payload**, not what a consumer may supply.
> Nothing here forecloses a browser app choosing a SQLite bundle; it just does not pay for
> one it did not ask for.

**Dependency, 2026-09-14.** A SQLite bundle in the browser — `:memory:` included — needs
`at_persistence_secondary_server` to open its database without `dart:ffi` and `dart:io`.
That is [at_server#2754](https://github.com/atsign-foundation/at_server/issues/2754), not started. Until it lands, "stays injectable" holds
for SQLite natively and not yet in a browser; the remote-only default is unaffected.

**Why this is the default.** The browser lane had two independently hard problems: a
durable local database and a secure key store. Defaulting to remote-only takes the first
off V1's critical path without closing it, and the survivor is already designed. The
default bundle also touches neither `Hive`'s global nor `sqlite3`'s open-override global,
the two pieces of process-global state we do not own.

**Bound.** The mode is not new or speculative: it is already exercised in
`at_contact/test/test_util.dart:7`, `at_client/test/samples/test_util.dart:11`, and
`put_request_test.dart:150`.

**Cost, stated plainly — and it is the *default's* cost, not the platform's:** every `get`
is a network round-trip. `AtCollection` and bulk reads become N round-trips. This must
appear in published consumer docs, or it will be met as a surprise. A consumer who cannot
accept it injects a different bundle, which is the point of D-12.

---

### D-18 — Remote-only is delivered as an **`AtClientStorage` implementation**, not by making `localSecondary` nullable (2026-08-30, amended 2026-09-06)

> **Reversed 2026-11-13.** The remote-only storage path is gone from [#2430](https://github.com/atsign-foundation/at_client_sdk/pull/2430). `AtClientStorage.none()`, `NoStorageAtClientStorage`, `RemoteWriteThroughKeyStore` and `NoopSyncQueueStore` were deleted, and `at_client` carries no web-only storage. `portalSession` opens an ordinary client on `InMemoryAtClientStorage` (`package:at_client/memory.dart`) routed to the atServer. The reasoning below is kept as the record of the position. The key-custody side of the lane is governed by K-16: the first release is PRF-only and onboarding moves to the passkey work.

`at_client` does not learn about a "no local store" mode. It receives a bundle whose
keystore is a write-through cache — misses and writes go to the atServer — and whose sync
queue is a no-op.

> **Amended 2026-09-06.** First written as *"an injected write-through `Secondary`"*,
> decided before D-12. D-12's bundle is now the injection gateway, so remote-only ships as
> a `RemoteOnlyAtClientStorage implements AtClientStorage` rather than as a second,
> parallel injection route. **One gateway, not two** — that is the whole substance of the
> amendment; the reasoning below is unchanged.

**Why not nullable `localSecondary`.** It would mean patching 11 `localSecondary!` sites
in `EncryptionService` and 9 `getLocalSecondary()!` sites in the legacy provider, then
keeping every future call site aware of the mode. The Null Object costs one class.

It also avoids a trap that the patch-the-call-sites approach walks straight into:
`CryptoRuntime._provider` (`crypto_runtime.dart:228-238`) routes every **unstamped** key to
`LegacyCryptoProvider`, and `defaultProviderId` is consulted on the **write** path only. A
client that merely registered a new remote-capable provider would write new data correctly
and **crash reading any pre-existing data**.

**Bound by source facts, re-measured 2026-09-06 against trunk `cd0327479` (after X1–X3);
line numbers re-pointed 2026-09-14 at trunk `559e15bc9`.**
`Secondary` is a one-method interface (`client/secondary.dart`) and both secondaries
implement it as peers; `LocalSecondary` takes its keystore as an injectable constructor
parameter typed to an interface and, **since X2/X3, an injectable `syncQueue` beside it**
(`local_secondary.dart:110-111`); and `AtClientImpl.create` already accepts
`localSecondaryKeyStore`. X2/X3 moved the sync-queue half of this from *"must never be
reached"* to *"is supplied"*, which is strictly better for this design.

**Three consequences that must be built, not assumed:**

1. **The no-op queue is supplied, not evaded.** Before X3 the plan was to keep the
   implementation away from `LocalSecondary`'s lazily-opened Hive queue
   (`_ensureSyncQueueOpen`, `local_secondary.dart:129`), leaning on
   `Secondary.executeVerb`'s `cameFromServer` flag to bypass enqueuing. With the bundle the
   queue is injected instead, so the lazy path is never entered at all. The `cameFromServer`
   route stays valid but is no longer load-bearing.
2. **The `isLocalStoreRequired` guard must not reach the bundle path.**
   `at_client_impl.dart:824` currently throws when a keystore is injected while
   `preference.isLocalStoreRequired` is false — exactly backwards for this design. Under a
   bundle the flag stops being the right question, so X4's factory must not inherit the
   guard. This is D-12's amendment item 3, stated from this side. *(Built 2026-10-08,
   D-25.)*
3. **`AtChops` must not be rebuilt from a store that never held the keys.** X4's
   measurement found 14 e2e tests dying with *"PKAM Keypair required for signing"* when a
   client was rebuilt on a reopened keystore. A remote-only bundle has no durable keystore
   at all, so key material must come from `AtKeysIo` and must never be inferred from
   storage. This is a constraint on the browser lane, not a defect in X4.

*(Note: `executeVerb`'s `sync:` parameter is already documented as ignored, so
`_saveSharedKey`'s `sync: true` is not a problem.)*

---

### D-19 — Dart runs on the **main thread** in V1 (2026-08-30)

Not a default — a decision, taken because it resolves four problems at once and costs
nothing while there is no VFS.

| Trap | Resolved because |
| --- | --- |
| `package:cryptography`'s WebCrypto gate is a literal `window` dereference | `window` exists on the main thread |
| `SimpleOpfsFileSystem` is dedicated-worker-only | no VFS in V1 |
| Cross-origin isolation (COOP/COEP) | no `SharedArrayBuffer` |
| `postMessage` marshalling to the JS facade | the facade calls Dart directly |

⚠️ **This does not make crypto acceleration free.** The default AES path uses Web Crypto
under both web targets when `crypto.subtle` exists in a secure context and the key is 16
or 32 bytes, and pure Dart otherwise. See
[`design.md`](design.md) §C1.

> **Amended 2026-11-02 (browser notifications).** The V1 monitor runs on the main thread of one **leader tab**. The leader is elected by a Web Lock named `at-monitor:<atSign>:<enrollmentId>` (the canonical atSign, K-18), and it forwards the raw `notification:` lines (still ciphertext) to the other tabs over a `BroadcastChannel` of the same name. Each tab decrypts on its own. Moving the monitor into a worker or SharedWorker is a **path to explore** in V2, not a commitment, because the whole AtClient and its keys would have to move into the worker too. Tracked in [#2439](https://github.com/atsign-foundation/at_client_sdk/issues/2439); rulings recorded [there](https://github.com/atsign-foundation/at_client_sdk/issues/2439#issuecomment-6659633840).
>
> **Handover (ruled 2026-11-05).** Every tab tracks the newest notification id and epoch it has seen. A tab that becomes leader starts its monitor from that point and dedupes by sender and notification id (D-24), so a leader change repeats no notification. Follower tabs run the forwarded lines through their own dedupe too, so a new leader's replay reaches none of them twice. It loses none once the since filter is inclusive ([at_server#2922](https://github.com/atsign-foundation/at_server/issues/2922)); until then one stamped in the same millisecond as the last seen can be lost, as D-24 says.

---

### D-20 — The JS/TS surface is **`Promise`-returning for every protocol operation**; no synchronous escape hatch (2026-08-30)

Even where remote-only plus an in-memory cache would permit a synchronous return.

**Why.** This is the single highest-value forward-compatibility rule in the programme. V2
moves storage into SQLite, and possibly into a Worker — both asynchronous. If any V1
operation is synchronous, V2 becomes a **breaking change to a published npm surface** for
every consumer. Async from day one makes V2 a purely internal refactor the host page never
observes.

**Bound.** No `getSync`-style API may ship, at any version, for any operation that could
later touch storage or the network.

---

### D-21 — Do not adopt a VFS requiring cross-origin isolation; and do not settle the VFS choice on a benchmark (2026-08-30)

Supersedes the conditional phrasing in earlier drafts. The VFS choice is **pick-two**:

| | crash consistency | multi-atSign | no cross-origin isolation |
| --- | --- | --- | --- |
| `IndexedDbFileSystem` | ❌ (`xSync` is a documented no-op, `vfs/indexed_db.dart:646-649`) | ✅ | ✅ |
| `SimpleOpfsFileSystem` | ✅ | ❌ — exactly two files, `/database` and `/database-journal` | ✅ |
| `WasmVfs` (async_opfs) | ✅ | ✅ | ❌ — SAB + `Atomics` ⇒ COOP+COEP |

**Bound.** `WasmVfs` is rejected: it is the only option that forces COOP `same-origin`.
Choosing it on latency would mean **a storage benchmark silently deciding the enterprise
identity integration** ([D-16](#d-16--the-browser-lane-keeps-enterprise-identity-possible-2026-09-13), E3) — the same failure shape OQ-5 was written to prevent, in a new form.

Escalate the remaining trade as a **product** decision before V2 needs it.

> **Amended 2026-10-13 by [D-26](#d-26--browser-sqlite-storage-is-simpleopfs-one-directory-per-atsign-enrollmentid-w4-resolved-2026-10-13).** The table above is partly wrong: SimpleOPFS *is* multi-atSign (one instance per directory), and IndexedDB's gap is un-flushed durability, not torn transactions. The pick-two framing no longer holds; the `WasmVfs` rejection does.

---

### D-22 — No new process-global state; one client per atSign, created explicitly (2026-08-30)

New code — the entire browser lane included — constructs its own `AtClientManager` and
never calls `getInstance()`.

**Why.** `AtClientManager.getInstance()` appears 22× in `at_client/lib` and across 34
files in 14 downstream packages, so the singleton must be **demoted over a major**, not
deleted. But the browser lane can simply not use it, which costs nothing and satisfies the
constraint immediately.

**Bound.** Storage and crypto take the atSign **explicitly**; nothing infers it from
ambient state. Under D-17 the per-atSign state is an in-memory map rather than a database,
so multi-tenancy can be *demonstrated* in V1 rather than promised — which is what the
enterprise concern actually requires. This resolves OQ-11 in the instance-based direction.

**Composes with [D-13](#d-13--local-storage-is-isolated-per-atsign-enrollmentid-not-per-atsign-2026-09-05).**
D-13 decides where a client's records live, per (atSign, enrollmentId); this ruling decides
that nothing finds the client holding them through ambient state. Neither narrows the other.

---

### D-23 — The JS facade is authored **once, in TypeScript**; the `.js` and `.d.ts` are both generated (2026-08-30)

`src/index.ts` is the single source of truth for the npm surface. `tsc` (or `tsup`/`rollup`)
emits `dist/index.js` for vanilla-JS consumers and `dist/index.d.ts` for TypeScript
consumers. **Neither output is hand-edited or hand-reviewed.**

**Why.** The previous specification in [`js-api.md`](js-api.md) §4/§8 called for a
hand-written `index.js` *and* a hand-written `index.d.ts`, with the `.d.ts` justified as
having "documentation value, not generated." That is two hand-maintained descriptions of
one surface: double the maintenance, and drift between the shipped behaviour and the
published types is a matter of when, not whether. Generating both from one file makes
misalignment structurally impossible rather than merely discouraged.

A vanilla-JavaScript consumer is unaffected — they execute `dist/index.js` and their editor
reads the `.d.ts` regardless of the authoring language.

**Bound.** The Dart-generated `at_client.js` is **strictly internal**: not a documented
entry point, and not exposed through `package.json`'s `exports`.

**One implementation trap, and it is this package's own.** The Node shim
(`globalThis.self = globalThis`) must execute **before** the compiled Dart bundle loads, and
ES module imports are hoisted above the importing module's body. A naive TypeScript port
therefore reintroduces the silent-hang failure the shim exists to prevent. Put the
assignment in a side-effect module imported first, and cover it with a **timeout-bounded**
test — a bare `await` cannot distinguish a hang from slowness.

This pairs with D-20: the async-only surface is what the generated `.d.ts` must express.

### D-24 — Where notification replay starts is a **policy**, not a side effect of storage (2026-09-15)

> **Amended 2026-11-13** with D-18's reversal: there is no browser storage bundle to set the replay policy. `portalSession` builds the preference when the caller passes none, and the client's storage is `InMemoryAtClientStorage`, so the watermark is still a `local:` key held in memory for the session. Where the preset lives is still open (2026-11-10 log row).

The client chooses where its monitor replays from, when its notification service starts:

| Policy | Replays from | Reads the checkpoint |
| --- | --- | --- |
| **connect** | the notification service's creation | no |
| **resume** | the last notification received (the checkpoint) | yes |
| **window(d)**, `d` defaulting to **1 hour** | `min(creation, max(checkpoint, now − d))`; `min(creation, now − d)` when there is no checkpoint, and a negative `d` is zero | when there is one |
| **full** | everything the atServer still holds | no |

**Defaults.** Native keeps **resume**, today's `fetchOfflineNotifications = true`. The
**browser lane sets `window(1h)`** when it builds the client's preferences; per D-17
the lane owns its own behaviour, so at_client's shared default does not move.

**Why a window on the web.** It is the one replay policy that is correct with no
checkpoint store: a reload replays a bounded hour rather than everything the server
holds. That turns OQ-13's silent unbounded replay into a stated, bounded one.

**Bound — four properties every policy keeps.**

- **A reconnect never re-applies the policy.** Within one service, every reconnect resumes
  from the later of the policy's start and the last notification received. The start is
  resolved once, so a long outage does not slide `now − d` past notifications nobody has
  seen.
- **connect is anchored at service creation, not at the monitor's connect.** A monitor
  started with no time is sent nothing from before `monitor:` went out, so anchoring later
  loses what arrived in between.
- **full is bounded by server retention.** The atServer's monitor handler drops expired
  notifications before replaying, so *full* is everything retained — not a durability
  promise.
- **The since filter is exclusive** *(superseded by the 2026-11-02 amendment below)*. The handler drops notifications at or before the time
  it is given, so resuming from a checkpoint does not re-deliver the checkpoint's own
  notification. This is not an off-by-one to correct.

**What it narrows.** OQ-13's IndexedDB checkpoint record is no longer a precondition for the
browser lane shipping notifications; it is required only for a browser client that opts
into **resume**.

**Implemented in [#2476](https://github.com/atsign-foundation/at_client_sdk/pull/2476).**
`AtClientPreference.notificationReplay` takes `NotificationReplay.connect()`, `resume()`
(the default), `window(d)` and `full()`; the deprecated `fetchOfflineNotifications` bool
maps to *connect* and *resume*. The start is resolved once per notification service, as
the bound above says, and a failed first read is retried on the next connect. A
`window(d)` start is never later than the service's creation time, so a short `d`, and a
negative `d` (treated as zero), replay from creation, and a longer one reaches back before
it. `at_client_cli` leaves the caller's policy alone and defaults to *resume* when it is
given no preference; the `dockerstats` example uses *connect*.

> **Amended 2026-11-02 (browser notifications, [#2439](https://github.com/atsign-foundation/at_client_sdk/issues/2439); [rulings](https://github.com/atsign-foundation/at_client_sdk/issues/2439#issuecomment-6659633840)).**
>
> - **The browser default is now *connect*, not *window(1h)*.** A browser preset is to set `fetchOfflineNotifications = false`, so it needs no at_client change. Ruled, but where the preset lives, at_client or at_client_web, is still open, so none is on trunk: the `AtClientPreference.browser()` first built in [#2451](https://github.com/atsign-foundation/at_client_sdk/pull/2451) was taken out before it merged. Without a checkpoint, *window(1h)* replays the same hour on every reload.
> - **A reconnect supervisor goes with it.** While the tab is open, the monitor never gives up. It retries once the cause of the disconnect is fixed:
>
>   | Cause | Retry when |
>   | --- | --- |
>   | Network down | the `online` event fires |
>   | atServer down or closed | after a capped, jittered backoff |
>   | Auth fails, or the enrollment is not yet approved or is revoked | on an explicit retry or an enrollment-status change, never in a hot loop |
>
>   The facade sees the state: `connecting`, `connected` or `waiting: <reason>`.
> - **The since filter becomes inclusive** (at_server [#2922](https://github.com/atsign-foundation/at_server/issues/2922), pending: `_MonitorFeed.replays` in `monitor_verb_handler.dart` changes `> sinceMillis` to `>= sinceMillis`). The exclusive filter loses a notification stamped in the same millisecond as the checkpoint, so the "not an off-by-one" note above is superseded. Once inclusive, resuming from a checkpoint re-delivers the checkpoint's own notification, and a leader handover re-delivers its predecessor's last one; the dedupe below drops both.
> - **Dedupe by sender and notification id is mandatory.** The key is the pair (from, id), the sender in canonical form, so one sender's ids never collide with another's. A bounded set keeps the latest 1024 pairs, first in first out, and stats notifications, which all carry the id `'-1'`, are never deduped. The stored watermark keeps the `[from, id]` pair of every notification delivered at its millisecond (`idsAtEpochMillis`, also capped at 1024), and the first read of the watermark seeds the set with them, so a restarted client drops the whole replayed millisecond too. A notification whose pair was already seen with a different key or timestamp is dropped as well, logged at `warning` and reported on `droppedEvents`. On trunk since [#2451](https://github.com/atsign-foundation/at_client_sdk/pull/2451) as `NotificationServiceImpl._isDuplicate`, and it ships in at_client 4.1.0. A client without it sees its last notification again on every reconnect once at_server#2922 ships, so #2922 waits until a release carrying the dedupe is in use; clients that never upgrade keep that repeat.

### D-25 — Client storage is the app's choice; at_client keeps a Hive default until 4.0 (2026-10-07)

An app chooses its local storage, and a platform package chooses a default for the apps
that don't. at_client offers each backend from its own barrel (`package:at_client/hive.dart`,
`sqlite.dart` and `memory.dart`, D-5 as amended), and its core holds none of them: outside
the backend directories only `lib/src/storage/default_storage.dart` names Hive, which it
opens for a client given no storage until 4.0. `test/storage/import_boundary_test.dart`
holds that line for Hive and for SQLite. at_client_flutter's default is Hive under the
app's support directory, where at_client_mobile's examples put `hiveStoragePath`, and
at_onboarding_cli already chooses its own.

> **Amended 2026-11-05 (`at_client` 4.0.0, published 2026-11-04).** The Hive default is gone: every factory takes a required `storage`, and `default_storage.dart` is not on trunk. at_client opens no store under `hiveStoragePath`; a caller keeping that store passes `HiveAtClientStorage(storagePath: …)`. The platform-package default above is unchanged.

Everything at_client creates lives on that storage. `AtSyncQueue` takes a `SyncQueueStore`
from the backend and opens nothing itself, and the Hive queue box moves into the Hive
backend with the 3.14 stray-queue recovery. The types a backend is written against stay
internal, so an app wanting a backend of its own raises a feature request.

Every client keeps local storage, even if only in memory. Storage passed is used whatever
`isLocalStoreRequired` says, which completes D-12's amendment item 3, and a client with the
flag false and no storage is refused. at_cli 3.1.1 builds exactly that client, but its
constraints (Dart below 3.0, at_commons 3.x) never resolve at_client 3.15.0, and at_tools has
since removed at_cli, which at_repl replaces (gkc, 2026-10-15).
`AtClientImpl.create(localSecondaryKeyStore:)` and `AtClient.persistenceBundle` are
deprecated; 4.0 removes them along with the default seam, `hiveStoragePath` and
`isLocalStoreRequired`, after which storage is required at every door.

The storage docs say one thing about what is on disk: end-to-end-encrypted values are
stored in local storage as ciphertext, never in the clear. What each backend does at rest
beyond that is left out of them, as it confused readers (gkc, 2026-10-09).

**Why.** Which store suits an app is a platform question (a Flutter app, a command-line
tool and a browser each want a different one), and a core that names one backend chooses
for all of them. Built in [#2327](https://github.com/atsign-foundation/at_client_sdk/pull/2327).

---

### D-26 — Browser SQLite storage is **SimpleOPFS, one directory per (atSign, enrollmentId)**; W4 resolved (2026-10-13)

Settles P1 on [at_server#2754](https://github.com/atsign-foundation/at_server/issues/2754) from a live lab, not a benchmark ([`vfs-lab-results.md`](vfs-lab-results.md)). It honours D-21's bound: nothing here is chosen on latency.

**Ruled**

- **W4.** `sqlite3.wasm` costs **+386 KB gz** (+363 KB br) over `remote_only` — a fixed per-app first-load cost. Accepted. D4 (raw IndexedDB) is not triggered; `design.md` §5's SQLite-wasm ruling stands.
- **P1.** The browser SQLite bundle uses `SimpleOpfsFileSystem`, one instance per (atSign, enrollmentId) via `loadFromStorage(<dir>, vfsName: <unique>)`, hosted in a dedicated worker.
- **Fallback.** `IndexedDbFileSystem` is acceptable only as an opt-in bundle where OPFS is unavailable, and **only with** (a) `await flush()` before acknowledging a write and (b) a Web Locks single-tab guard.

**Why — evidence, Chromium unless noted**

| Axis | `IndexedDbFileSystem` | `SimpleOpfsFileSystem` |
| --- | --- | --- |
| Renderer crash, 200 runs | atomic, but **200/200 lost acknowledged writes** (median 42 tx); 0 lost once flush is awaited | 200/200 clean |
| Two tabs, one database | **database unusable** | second tab refused, data intact |
| Multi-atSign | ✅ | ✅ (D-21 said ❌ — per-instance, not per-origin) |
| Two tabs, Firefox | `integrity_check` fails | second tab refused, data intact |
| Open at 100k rows | 178 ms (WebKit 349, Firefox 176), grows with size | 13 ms (WebKit 18, Firefox 23), flat |

**Corrects D-21's table.** (1) `SimpleOpfsFileSystem` *does* support multi-atSign: "exactly two files" is per instance. (2) `IndexedDbFileSystem`'s weakness is un-flushed durability and multi-tab corruption, not torn transactions. D-21's `WasmVfs` rejection is unchanged.

**Consequences**

- SQLite runs in a **dedicated worker**; Dart stays on the main thread per D-19 and talks to it across the `AtKeyStore` boundary. A worker hop measured 0.02–0.06 ms.
- The second tab must handle the open failure (UX: "already open in another tab"); that refusal is the single-writer lock.

**Scope limits (do not lean on this ruling beyond them).** Durability is characterised for renderer death only, not power loss or browser-process kill. Browser coverage is desktop Chromium, Firefox 157, WebKit and Safari 27.0.1; E2 is Chromium-only; mobile is out of scope. A bfcache-parked tab can keep the lock (seen on Firefox), so the app must release on `pagehide` and reacquire on `pageshow` (unbuilt). `sqlite3.wasm` compile time and memory are excluded.


### Browser at-keys custody — K-1..K-18

The browser lane holds the atSign's @keys behind a passkey, derived from a single WebAuthn PRF call: a **public pointer** (K-10) names the enrollment, and a **private per-enrollment document** (K-11) holds the sealed @keys. Derivation detail, rationale and the test vector live in [`atkeys-derivation.md`](atkeys-derivation.md); the flows and requirements R1–R7 in [`browser-onboarding.md`](browser-onboarding.md). This table is the binding ledger; those two docs must not restate a ruling differently. Server evidence below is at_server trunk `acd5a4ba` and is not verifiable from this repo (every at_server file and line citation in K-1..K-18 is sourced from at_server); `EVH` = `enroll_verb_handler.dart`, `EM` = `enrollment_manager.dart`, `AVH` = `abstract_verb_handler.dart`.

| ID | Ruling | Decided |
| --- | --- | --- |
| K-1 | **Constant PRF salt** `SHA-256("atsign:keys:lookup:v1")`, so `get()` needs no atSign and runs before one is known. (Recovery was typing-free until K-18; with the hint cleared the user now types the atSign once.) Departs from the architect's model (salt derived from the atSign) | 2026-10-15 |
| K-2 | **One PRF call, then HKDF; no stored salt.** A server-controlled salt as PRF input lets the server force the blob key to equal the lookup key it already knows | 2026-10-15 |
| K-3 | **atSign in both HKDF labels** (`at_auth/custody/record-id/v1\|<atSign>`, `at_auth/custody/kek/v1\|<atSign>`), canonical per at_commons `toAtsign()` | 2026-10-15 |
| K-4 | **AES-256-GCM, AAD = the record's clear header** (`v`, `alg`, `kdf`, `iv`; plus `typ` under K-10/K-11) | 2026-10-15 |
| K-5 | **Restored public keys must match the published ones before the restored keys are used** (rollback defence): the check runs **after PKAM** (the document is only readable then, K-11) and **before any encrypt or decrypt** with the restored @keys; a mismatch is a **hard fail**. Order: PKAM → `llookup:` the document → open with the kek → match against the published keys → only then use. **Limit:** the published keys come from the same atServer, so a compromised atServer that rolls back the document and the published keys together passes the check; K-5 defends **partial** rollback only. A stale-but-valid document whose public keys are unchanged also passes (acknowledged limit). Re-ruled 2026-10-27; the 2026-10-15 wording "before PKAM" is retired. **Amended 2026-11-19** (Gary, 2026-11-19, 'Approve R1 as written (Recommended)'): a login without saved hints whose onboarding's own delete of the CRAM secret answered and whose completion is still due publishes the document's key over the other, instead of failing. The onboarding records that its delete answered in its `completion-due.<enrollmentId>.a.__e` record, which no other enrollment can write from at_server p3.15.0. **Rejected:** the hard fail for every such login, which left the Atsign needing a new CRAM secret from its registrar, as it still does after an onboarding whose delete landed but whose answer was lost, or whose record of it could not be written ([v1 limitations](browser-onboarding.md#v1-limitations)); and an exception for any login while the completion is due, which would publish over a key another tool published after it activated with the same CRAM secret and deleted it. The record is read from the same atServer as the published keys, so the exception adds no case beyond the Limit above | 2026-10-15, re-ruled 2026-10-27, amended 2026-11-19 |
| K-6 | ~~One record per passkey at `public:_<lookupHex>.atkeysv@<atSign>`, TTL refreshed on open~~ **Superseded 2026-10-27 by K-10/K-11.** Survives: its unauthenticated read and existing verbs with no server change (now K-10). The `atkeysv` name survived until K-17 retired it. Retired: the TTL and its refresh on open. Resolved OQ-19 and browser-onboarding Q-2 | 2026-10-15 |
| K-7 | **`prf` is the passkey unlock kind; no `largeBlob`.** 4 of 4 tested rows return PRF; iOS Safari, Firefox, Windows Hello untested. The generated passphrase stays the recovery unlock (K-13 lets the user choose the passphrase of the no-PRF fallback) | 2026-09-25 |
| K-8 | ~~APKAM private key lives inside the blob~~ **superseded 2026-10-27 by K-11**: the document does not hold the APKAM private key. The primary-path key is now K-12's ML-DSA-65; the clause "signing algorithm = first of `SigningAlgoType.strongestFirst` the browser can sign and the atServer verifies" is kept for the fallbacks (K-13), whose signing algorithm is open (U-2) | 2026-10-13 |
| K-9 | **A per-write data key is rejected** — its only job is sharing one key across passkeys, the `unlocks[]` pattern K-6 removed and K-10/K-11 keep removed | 2026-10-15 |
| K-10 | **Enrollment pointer** `public:_<lookupHex>.<ns>@<atSign>` (K-3 lookup label; namespace per K-17, was `atkeysv`). Body = the K-4 codec sealing the `enrollmentId` under the kek, header `typ:"eid"` (in the AAD). **No TTL; written once at enroll**, by the enrollment holding `<ns>:rw` (K-17), **with no `ttr`** (or `ttr:0`): a foreign `plookup` then keeps no `cached:` copy, whereas any other `ttr` makes it cache one (`cache_manager.dart:202-216`). Read by unauthenticated `lookup:` on the atSign's own atServer. Hidden from every scan, `showhidden` included (`scan_verb_handler.dart:207-216`), and from the commit log (`hive_at_commit_log.dart:34-43`). Existing verbs, no server change | 2026-10-27 |
| K-11 | **Enrollment document** `atkeys.<enrollmentId>.a.__e@<atSign>`, private, K-4 codec, header `typ:"atkeys"`: the sealed @keys, **without the APKAM private key**. Read and written over PKAM by that enrollment only (AVH:333-335; other enrollments refused, AVH:299-303); opening it needs the kek, no private key. CRAM can read it (AVH:208-210) but not write it (`reserved_namespace.dart:68-93`). Not `_`-prefixed, so own-enrollment and CRAM scans list it. Revoke moves it to `.r.__e`, delete to `.d.__e`, unrevoke moves it back (EM:498-515, 661-691). Probed P9, 2026-10-20, at_server `7c7e91b3` | 2026-10-27 |
| K-12 | **The PKAM key is derived from the passkey — the primary path.** `authSeed = HKDF-SHA256(P, salt = ∅, info = "at_auth/custody/auth-seed/v1\|<atSign>")` (32 bytes) seeds the enrollment's ML-DSA-65 APKAM key, which is never stored. The same passkey tap that yields the kek yields the PKAM key, so **the passkey, with the atSign typed once (K-18), restores the session** after IndexedDB is cleared (R3). Fallbacks are ruled by **K-13**. Resolves the K-11 gap of a ruled flow with no ruled PKAM key | 2026-10-27 |
| K-13 | **K-12 fallbacks.** (a) **An authenticator without PRF:** the PKAM key is sealed under a **passphrase-derived** key and stored as a **server-held, public-readable record** (option S), fetched by lookup hash, so no PKAM is needed to read it (no bootstrap loop). The server blob has **no TTL**. The passphrase is **not required to be generated**: the user may choose it. A public blob can be attacked offline, so the passphrase's strength and the KDF cost bound the security; the entropy floor, Argon2id parameters and lookup-key derivation are **not ruled** (browser-onboarding Q-10). (b) **A lost or wiped passkey:** the passkey gone is the enrollment gone; there is **no recovery path**. The user enrolls fresh (OTP + approver) and an approver revokes the old enrollment. (b) is not a fallback. (c) **IndexedDB: c1 only**: it holds a hint (`credentialId`, `enrollmentId`; the atSign added 2026-11-05 by K-18, as it is public) and nothing secret. c2 (caching the derived key) is **rejected**: it would break K-12's "never stored". (d) **A second passkey is allowed as its own enrollment** (another device): PRF output differs per credential, so it derives a different PKAM key; it is not a backup of the first key. **At-rest key expiry: none**; the server blob has no TTL (consistent with K-10's TTL-less pointer). Revocation by an approver is the kill switch. U-2 (the fallback signing algorithm) stays open. Closes browser-onboarding Q-6 | 2026-10-28 |
| K-14 | **No document replica in IndexedDB.** IndexedDB holds the K-13 c1 hint only (`atSign`, `credentialId`, `enrollmentId`; the atSign added 2026-11-05 by K-18); every session without a live one opens from the server (pointer → PKAM → document, K-10/K-11). Closes the K-6 clarification's open replica question. | 2026-10-30 |
| K-15 | **The portal-cut passphrase envelope (R-5/R-6) is not a browser bootstrap.** APKAM enrollment (OTP → `enroll:request`, approver approves, bd `5vf.7`) is the only way a browser gets an enrollment; `tool/cut_keys.dart` (not on trunk; its PR #2272 is closed) stays a dev-only tool. Closes the remainder of browser-onboarding Q-3 | 2026-10-30 |
| K-16 | **K-13 a is deferred; the first release is PRF-only.** The no-PRF passphrase record waits on browser-onboarding Q-10 (entropy floor, Argon2id parameters, lookup key) and bd `2fk` (Argon2id under dart2wasm). A browser with **no WebAuthn** takes the same path as an authenticator without PRF (K-13 a with no credential) and is deferred with it. Until then, an authenticator without PRF, or a browser without WebAuthn, cannot enroll in the browser lane | 2026-10-30 |
| K-17 | **The pointer lives in a per-passkey namespace; `atkeysv` is retired.** Amends K-10. `ns = HKDF-SHA256(P, salt = ∅, info = "at_auth/custody/ns/v1\|<atSign>")`, 64 lowercase hex, from the same `P` as the lookup key and kek. The pointer is `public:_<lookupHex>.<ns>@<atSign>`, and the passkey's own enrollment, which CRAM onboarding creates, sends no namespace list and so is granted all namespaces (no `atkeysv:rw`). Any later enrollment is requested with the app's namespaces and holds no `<ns>:rw`, so it cannot overwrite or delete the pointer (closes bead `m0j`); the passkey's own enrollment and a CRAM connection still can. The namespace cannot be the `enrollmentId`: recovery reads the pointer to learn it. **Cost:** the approver sees an opaque hex namespace in the request. A revoked enrollment's pointer stays in place, as under K-10 (Revocation, Pointer row). Probed P8, 2026-10-16, at_server `310aa150`: `enroll:request` with `{<ns>: rw}` is approved and can update and delete; a `wavi:rw` enrollment cannot delete (`AT0009`); anonymous `lookup:` and a foreign `plookup:` read it | 2026-10-31 |
| K-18 | **The WebAuthn `user.id` is 64 random bytes**, generated at enrollment, per WebAuthn L3 §14.6.1; `user.name` carries the atSign. The atSign comes from the IndexedDB hint, which gains it (K-13 c1 and K-14 amended; the atSign is public), or, with the hint cleared, from the user, once. The `userHandle` is not mapped back. The passkey proves the atSign: a wrong one finds no pointer (K-10), so nothing opens. **Canonical atSign:** wherever the atSign is an input (the hint, K-3's HKDF labels, K-10's lookup, K-12's HKDF info, K-17's `at_auth/custody/ns/v1\|<atSign>`, D-19's lock and channel names) it is the output of at_commons' `toAtsign()` (lowercase, `@` included, dots removed after the `@`, so `@ali.ce` is `@alice`), as UTF-8 bytes. First ruled the same day as `SHA-256(atSign)`; §14.6.1 rules out an unsalted hash of a username, and since recovery asks for the atSign anyway, the hash would only have added an early check that the typed atSign matches. **Re-enrollment adds a passkey (2026-11-06).** WebAuthn overwrites a passkey only on an equal `user.id`, so enrolling the same atSign again on one authenticator or synced provider adds a passkey rather than replacing the first. The picker then lists every passkey under one `user.name`, including ones from a revoked enrollment (pointer found, PKAM refused: `AT0027`, or `AT0028` once an approver deletes it) and from a denied or abandoned one (no pointer); recovery (§3.3) offers another passkey or another atSign on both. `user.displayName` = `<enrollment time> · <deviceName>` tells them apart: the time is UTC to the minute (`2026-11-06 14:05Z`), since at_server refuses a duplicate deviceName only while the other enrollment is approved or pending, so a revoke and re-enroll on the same day keeps the deviceName. An authenticator may truncate `displayName` to 64 bytes (WebAuthn L3 §6.4.1), so the time leads and the deviceName is cut at a code point to fit; the atSign is left out, as `user.name` already shows it (ruled 2026-11-06 by srieteja; first ruled the same day with the atSign leading, then as `<deviceName> · <enrollment date>`). | 2026-11-05, amended 2026-11-06 |

**Open flow (K-10, K-11, K-12, K-18).** atSign from the hint, or typed once by the user → passkey tap → `P` → unauthenticated `lookup:` of the pointer → unseal `enrollmentId` → PKAM → `llookup:` of the document → open with the kek → restored public keys match the published ones, else hard fail (K-5) → only then use the @keys. A login without saved hints first reads the onboarding's `completion-due.<enrollmentId>.a.__e` record and finishes a completion that is due; it publishes the document's key over any other in place of the match only when the record says the onboarding's own delete of the CRAM secret answered ([`browser-onboarding.md` section 3.8](browser-onboarding.md#38-app-guidance-a-failed-or-cancelled-passkey-prompt)). The PKAM key is the passkey-derived ML-DSA-65 key (K-12), derived from the same `P`.

**Proposed, not ruled.**

| ID | Proposal | Status |
| --- | --- | --- |
| K-5 follow-up | Bind the `enrollmentId` and the record name into the document's AEAD AAD, so a valid `typ:"atkeys"` ciphertext cannot be moved from one enrollment's document name to another's under the same kek | Proposed 2026-10-27, follow-up to K-5 |
| — | Rotation = new passkey, so a new derived key, so a new enrollment + approval | Proposed 2026-10-20 |

**K-6 clarification (2026-10-18), retained under K-10/K-11 for the credential hint.** The credential hint lives in **IndexedDB, independent of the storage bundle** (D-12) and of D-26's SQLite. Custody must be readable before `enrollmentId` — and so the SQLite directory — is known; it must be needed in V1, which has no SQLite; and it must still open in a second tab that D-26's single-writer lock refuses. Loss of the hint is recoverable (the passkey and the atSign, typed once, restore it on the K-12 primary path, R3), so it needs no D-26-grade durability. On every successful open the client rewrites the hint and requests `navigator.storage.persist()` once; this lowers eviction odds and is not relied on. IndexedDB keeps no document replica (K-14).

**Revocation (ruled 2026-10-21; mechanism ruled 2026-10-27).** "Revocation is final" is an approver **policy**: the server lets CRAM and `__manage` holders reinstate a revoked enrollment with `enroll:unrevoke`.

| Point | Ruling |
| --- | --- |
| Revoked enrollment | stays revoked unless an approver reinstates it; its PKAM is refused with `AT0027` (`pkam_verb_handler.dart:253-256`) |
| Re-enroll after revoke | the approver **reinstates** the revoked enrollment with `enroll:unrevoke` (at_client `Enrollments.unrevoke`): same `enrollmentId`, same stored APKAM public key, original expiry kept. No server change. Policy note (not a new ruling): unrevoke reinstates the **stored** public key, so whoever holds the matching private key can PKAM again; after a lost or suspected-stolen device the approver must not unrevoke. Re-enrolling after a theft is not ruled |
| Unrevoke preconditions | target is revoked (EVH:1664-1666); caller is CRAM, or holds `__manage` plus all target namespaces (EVH:856-880); the original approver is still approved (EVH:930-946), unless that approver enrollment no longer exists (EVH:937-938). So after a cascade revoke, unrevoke of the cascaded enrollment is refused (`IllegalStateException`) while its approver stays revoked, and passes once the approver is deleted. An expired target fails with `AT0028` (EVH:683-687). `enroll:approve` refuses a revoked enrollment (EVH:1646-1648) |
| Revoke cascade | revoking an enrollment also revokes every enrollment it approved (EVH:717, 756-759); unrevoke reinstates the target only |
| Same-key new request | refused with `AT0032` while the revoked enrollment exists in any state (EVH:1721-1737, EM:765-781) — intended, not a defect. Approver `enroll:delete` then approval of a new request also works (fresh `enrollmentId`, fresh expiry) but is not the ruled path. A duplicate key is never accepted |
| Per-re-enroll seed salt | none |
| Revoked, passkey only | locked out by design |
| Pointer (K-10) | revoke leaves it in place (the revoker cannot derive its name); it keeps resolving, but PKAM as its `enrollmentId` fails until unrevoke |
| Document (K-11) | revoke makes it unreadable (`.r.__e`), unrevoke restores it, delete removes it (`.d.__e`) |

**R-a closed (2026-10-27):** unrevoke, as above. **R-b dissolved:** it asked whether a re-enrolling browser reuses the record's stored APKAM key or mints a fresh one; unrevoke reinstates the existing enrollment and its stored public key, and K-11 stores no private key.

**Build state.** PB-5 (#2267, #2271, #2272, #2338, #2341) predates K-1/K-2: it derives the PRF input from the atSign and keeps the `unlocks[]` server copy. Rework is bd `5vf.1`–`5vf.7` (record codec v2, the atSign from the hint or typed once (K-18; no `userHandle` mapping), `PasskeyRecordStore`, session flows, `unlocks[]` removal, APKAM browser-enrollment bootstrap), scheduled after the stack is reviewed; `5vf.4`/`5vf.5` are re-scoped to the K-10 pointer and K-11 document.

**Open against K — not ruled.** #2295's blob doc still uses the older salt/AAD/data-key choices and is superseded by K-1, K-4 and K-9 where they differ.

| Item | State |
| --- | --- |
| ~~Owner-binding guard: one `atkeysv:rw` enrollment can overwrite or delete another passkey's pointer~~ | Closed 2026-10-31 by K-17: only the passkey's own enrollment holds `<ns>:rw` (CRAM still can) |
| Passphrase fallback hardening (browser-onboarding Q-10): the passphrase entropy floor, the Argon2id parameters, and the derivation of the public record's lookup key (K-13) | Open; blocks K-13 a, deferred by K-16 |
| Signing algorithm on a fallback | K-8's kept clause (first of `strongestFirst`) stands; not fixed to `mldsa65` |
| K-5 follow-up: bind `enrollmentId` and record name into the AAD | Proposed |
| ~~Whether IndexedDB keeps a document replica beside the credential hint~~ | Closed 2026-10-30 by K-14: no replica |
| Whether header `v` changes with `typ` (stays 2?) | Open |
| Rotation: a new passkey, so a new derived key, so a new enrollment + approval; the old pointer is deleted | **No rotation for now (2026-10-31).** If revived: under K-17 the new enrollment cannot delete the old pointer, which sits in the old passkey's namespace. Was proposed. `enroll:update` can rekey an approved enrollment in place with proof of possession (EVH:948-1010), so new-enrollment rotation is a policy choice, not a server constraint |
| Gate IDs: X-K11..X-K14 here collide with the gate-(c) docs branch's X-K10..X-K22 | That branch renumbers when it rebases onto this one |
| Portal bootstrap under K-11: a portal cut has no enrollment to own a K-11 document, so "both bootstrap sources converge on the same pointer + document pair" ([`browser-onboarding.md`](browser-onboarding.md) §2) is unproven | Open |
| Pointer written "once at enroll": the write needs PKAM, so the enroll flow writes it after approval | Applied; to confirm |
| Applied because K-11 is ruled: revoke cascade not undone by unrevoke; CRAM reads but cannot write the document; scans hide the pointer and list the document | Applied; to confirm |
| at_client `Enrollments.unrevoke` cited by name ([`enterprise-identity.md`](enterprise-identity.md)) | Applied; to confirm |
| Reinterpretations: BO-5 "recorded in the blob" → "recorded with the enrollment (`signingAlgo`)"; X-K1, X-K3, X-K4 re-read for a hint-only IndexedDB | Applied; to confirm |

### D-27 — The JS collections adapter replaces the `AtEasy` facade; J1 and J1a shrink to it (2026-11-16)

**Accepted.** Accepted by: gkc, 2026-11-16, in the review of
[#2488](https://github.com/atsign-foundation/at_client_sdk/pull/2488); its row is in
[`docs/architecture/decisions.md`](../../architecture/decisions.md).

J1 (an `AtEasy` Layer B facade with namespace auto-qualification, `expiration`
defaulting, ordering and limits) and J1a (a `(name, type)` registry that enforces the tag
at `collection()` call time) are cut to a smaller piece: `JsCollectionsAdapter`
(`packages/at_client_web/lib/src/collections/js_collections_adapter.dart`), which only
translates plain values onto `AtCollection` and back and passes `type` straight through
as `writeTypeTag`. It is exported from no library under `lib/`.

- **Removed from scope:** the `AtEasy` types, namespace auto-qualification, `expiration`
  defaulting, ordering and limits, the `(name, type)` registry.
- **Kept:** `{id, owner}` addressing, add-only sharing, `where(path, op, value)` over
  `wherePath`, callback events, the collection error codes (`js-api.md` §6.1).
- **Existing mechanism not used:** the `AtEasy` facade proposed in #2481, because the
  upstream `writeTypeTag` makes the registry unnecessary and the rest is the facade's
  job, not a Layer B concern.
- **Consequence:** T6.9 holds on the Dart side only; the facade that exposes the adapter
  is still to be built.

**Status, 2026-11-24.** The facade that exposes the adapter is built: `BridgeCollection`
in `lib/src/js/bridge.dart` hands `JsCollectionsAdapter` to JS, so T6.9 holds end to end,
not on the Dart side only.

---

### D-28 — Concurrent writers are expected; each @keys write refuses a loss and stops (2026-11-16)

**Accepted, amended.** Accepted by: gkc, 2026-11-17: every write of the @keys document holds the enrollment's lock, a `ServerMutex` immutable record with a short ttl, from before it reads the document until it puts; a writer that finds it held waits and re-reads, and refuse-and-stop stays as the backstop. Its row is in [`docs/architecture/decisions.md`](../../architecture/decisions.md). The text below is the proposal as it was filed.

Concurrent writers are the expected case: synced devices share one enrollment, and two tabs can write at once. The behaviour stays refuse-and-stop. Each write of the @keys document re-reads the stored document, refuses any change that would drop stored material, and is read back; a mismatch fails loudly without overwriting, and after a refusal the key store accepts no more writes. Writes from one client run one at a time, so its own overlapping updates each keep the other's change. Material another session writes to the same enrollment is seen on the next update or reopen. Simultaneous writes from two sessions stay refuse-and-stop: neither is merged or retried. This narrows the lost-update window but does not close it; server CAS is required before V2.

- **Consequence:** after a refusal the key store accepts no more writes this session.
- **Existing mechanism not used:** a merge or retry; each retry is another blind overwrite.
- **Scope of "no retry":** it covers writes to an existing document. The passkey client's first write of an enrollment's document (`_putDocument`) is a create-only put: it retries a put or get that threw, each time on a fresh key store that re-checks for an existing document, and a document already holding these keys counts as written. Repeating it is safe, and a refusal (read-back mismatch, a candidate that drops stored material, a different document already there) is never retried.

### D-29 — The browser seals with a non-extractable WebCrypto key; no default sealer in at_auth (2026-11-16)

**Accepted.** Accepted by: gkc, 2026-11-20 ('Accept all nine (Recommended)'), with the text below corrected to the code. Its row is in [`docs/architecture/decisions.md`](../../architecture/decisions.md).

The browser seals the @keys document with a WebCrypto AES-GCM-256 key that it imports, rather than creates: HKDF derives 32 bytes from the passkey's PRF output under the `at_auth/custody/kek/v1` label, and the browser imports them `extractable: false`, for encrypt and decrypt only, then overwrites them with zeroes. The bytes pass through Dart memory before the import, and the copies HKDF makes while computing them stay there until they are garbage collected; once imported, the key is a handle the page cannot read back. `at_auth` has no default sealer; the browser's `PasskeyKeyDeriver` returns this one in the derivation it hands the vault.

### D-30 — A client closes its key store through `ClosableAtKeysIo` (2026-11-16)

**Rejected, replaced.** Ruled by: gkc, 2026-11-17: the client closes no key store; `PasskeySession` owns the passkey's vault and its key store and closes both once the client stops, and `ClosableAtKeysIo` is removed. A17 is unchanged. Its row is in [`docs/architecture/decisions.md`](../../architecture/decisions.md). The text below is the proposal as it was filed.

A key store hands its lifetime to the client by implementing `ClosableAtKeysIo` (`closedByClient` and `close()`), a separate interface that `AtKeysIo` does not carry, so a plain `AtKeysIo` implementation has no lifetime members. `AtClientImpl.stop()` closes a key store only when it is a `ClosableAtKeysIo` and `closedByClient` is true, after its connections, as a teardown step; a closing key store closes the vault. The passkey client's own `AtServerAtKeysIo` is the only flagged instance; the temporaries used to write and read back stay borrowed. Closing the vault zeroes the auth seed and closes the sealer. The seed is zeroed as soon as PKAM succeeds (an unfinished pending onboarding keeps it until its session opens), and `stop()` zeroes what it can. The key store holds the passkey-derived APKAM pair for the session, the private half as bytes zeroed when the store closes, and serves reads from memory with the pair filed; the stored @keys document never holds the APKAM private key or the enrollment's own public authentication key, and a write carrying other private authentication material is refused. The copy the authenticator holds is a Dart `String` and cannot be zeroed, nor can the @keys private keys. The in-memory APKAM key also exists as immutable `String` copies while it is encoded for a read, which cannot be wiped either. A write running when `stop()` closes the store finishes whole; one queued behind it is refused without an atServer call.

**Hardening (2026-11-18).** Behaviour only: a sealed record opens only for the atSign and record type it was sealed for (both are bound into its authentication data); an opened @keys document is refused when its flat APKAM public key is not the passkey-derived one, as well as when its encryption public key is not the published one; and the passkey entry points (onboard, open) accept only an atSign with one leading `@` and no other, and refuse a bare or doubled one as invalid.

### D-31 — A key store may keep a sealed @keys document on the atServer through an injected document store (2026-11-16)

**Accepted.** Accepted by: gkc, 2026-11-20 ('Accept all nine (Recommended)'), with invariant A8 amended to match. Its row is in [`docs/architecture/decisions.md`](../../architecture/decisions.md).

A key store may keep its keys on the atServer as a sealed @keys document, reaching it only through a document store the session injects, as `AtServerAtKeysIo` does: it takes the enrollment's lock, reads, writes and reads back the sealed document there, and seals and opens it through functions it is given. It still never connects: a key store that opens or holds its own connection, or that sends or receives keys unsealed, remains outside A8.

### D-32 — IndexedDB also holds one pending record per atSign until onboarding finishes (2026-11-17)

**Rejected, replaced.** Ruled by: gkc, 2026-11-18: onboarding writes the @keys document and pointer before it deletes the CRAM secret, and the browser keeps no pending record; K-14 stands. Its row is in [`docs/architecture/decisions.md`](../../architecture/decisions.md). The text below is the proposal as it was filed.

Per atSign, the browser keeps the hint plus at most one sealed pending onboarding record: a plaintext header (`credentialId`, `enrollmentId`, `encryptionPublicKey`) and the @keys without the APKAM private key, sealed by the passkey. The record is deleted when onboarding completes (the @keys document, pointer and hints are written and the client has opened), when it is dropped, or on discard (`discardPendingOnboarding`); a failed open keeps it and the retry resumes it with no new passkey or CRAM.

It is dropped automatically only when the atServer explicitly refuses PKAM for that record's enrollment: a bad signature always, and a denied, revoked or unknown or expired enrollment when the reply names that enrollment. A network error, timeout, closed socket, setup-lock timeout, or a server error or throttling reply never drops it and reaches the caller unchanged. `onboardNewAtSign` with a new CRAM tries the record first and, on such a refusal, drops it and continues with the new CRAM; a refusal during an explicit resume surfaces as `PasskeyLostException`.

**Why:** at rest the record is the same sealed ciphertext the atServer holds, sealed under a non-extractable WebCrypto key, and it exists only until onboarding completes. It lets an interrupted onboarding finish after the one-time CRAM is spent.

**If rejected:** an interrupted onboarding cannot be resumed and the user must re-enroll.

### D-33 — Once its pointer is written, a failed onboarding throws `PasskeyOnboardingIncompleteException` (2026-11-19)

**Accepted.** Accepted by: gkc, 2026-11-19 ('Approve both (Recommended)'), with the scenarios in [`features/at_client/passkey_onboarding.feature`](../../../features/at_client/passkey_onboarding.feature). Its row is in [`docs/architecture/decisions.md`](../../architecture/decisions.md).

`PasskeyCustody.onboard`, and so `onboardNewAtSign`, throws `PasskeyOnboardingIncompleteException` for an `Exception` that stops it once the new enrollment's pointer is written. The exception names the Atsign in canonical form, carries that `Exception` as its `cause` and is thrown with the cause's stack trace; its message never carries the cause's message. An `Error`, wherever it happens, and any failure before the pointer is written, are thrown as they are. After this exception the app logs in with the passkey (`open`, `passkeyLogin`), which finishes the onboarding unless its enrollment has been revoked since or the login refuses another published encryption public key; after a failure thrown as it is, the app tries that login first when it cannot tell whether the pointer was written, and otherwise runs the onboarding again with the same CRAM secret while that secret is live.

**Why:** once the pointer is written, a login without saved hints finishes the onboarding whatever its completion reached, unless its enrollment has been revoked since: it reads the completion-due record, deletes the CRAM secret (one already gone counts as deleted), revokes the other enrollments and publishes the document's key. A failed delete of the CRAM secret is the one step the app could not otherwise place: a delete whose reply was lost has deleted the secret, one that failed first has not, and the atServer answers a spent secret as it answers a wrong one, so running the onboarding again after a lost reply is refused at activation and leaves a passkey nothing uses. Putting the line at the pointer gives both cases the one answer that is right for both. Failures before the pointer keep the types apps already catch (`PrfUnavailableException`, `SetupLockTimeoutException`, a failed passkey prompt, `IndexedDbException`, the atServer's refusal of the CRAM secret). An `Error` is a defect in the library or the platform, not a state the library reasoned about, so it is not presented as an onboarding to finish.

- **Wrap only after the CRAM secret's delete succeeds:** rejected. A failure of that delete stays ambiguous, since the code cannot tell a lost reply from a delete the atServer never applied; it moves the ambiguity rather than removing it.
- **Wrap the failures before the pointer instead:** rejected. Every typed failure apps catch today would move inside a wrapper, and a type the app does not handle would default to the wrong next call.
- **One wrapper for every failure, with a field naming the next call:** rejected. The field is computed at the same line, so it gives the app nothing this design does not, and every existing typed catch on `onboard` stops matching.
- **No new type; the app always logs in first:** rejected. It costs a passkey prompt after every failure, including those where there is nothing to find (no passkey PRF, a lock timeout, a cancelled registration), and telling "no pointer" from "no credential" would rest on the wording of a reason string.
- **Wrap an `Error` too:** rejected. It would tell the app that a login finishes a state the library did not reason about.
- **Not covered:** when the CRAM secret is gone, a second onboarding with the same secret is refused at activation, before its pointer, and that failure is thrown as it is. When the first threw `PasskeyOnboardingIncompleteException` because its delete of the CRAM secret failed before the atServer applied it, the secret is still live, so the second activates and revokes the first's enrollment. A login with the first's passkey then throws `PasskeyLostException`. A re-run is promised only while the CRAM secret is live.

---

## 2. Measured findings

All measured on **Dart SDK 3.12.0 (stable)**, Linux x64, 2026-08-13. These are
toolchain behaviours, not specification guarantees — re-measure on SDK upgrade. Method
and output in [`acceptance.md`](acceptance.md) §1.

### 2.1 dart2wasm accepts `dart:io` and `dart:isolate`

| Library        | `dart compile wasm` |
| -------------- | ------------------- |
| `dart:io`      | compiles, exit 0    |
| `dart:isolate` | compiles, exit 0    |
| `dart:ffi`     | rejected            |
| `dart:html`    | rejected            |
| `dart:js`      | rejected            |
| `dart:mirrors` | rejected            |

### 2.2 The `dart:io` stub throws on first use

The module from §2.1 was executed under Node 24.18.0 and threw
`Unsupported operation: _Namespace` at the first `File.existsSync()`. The failure mode
is exactly **compiles clean, throws at runtime**.

### 2.3 A runtime gate is available today without a browser

`dart test -p node -c dart2wasm` runs green, including an assertion that
`dart.library.io` is false. This was the reason T2 could be specified as a gate rather
than as an aspiration. The "zero-infrastructure CI addition" this section originally
claimed did not survive contact with a hosted runner — see §2.7.

`dart test -p chrome -c dart2wasm` compiles the module correctly but was **not observed
executing** — no Chrome binary in the development environment. T3 must be validated on
its first CI run.

### 2.4 dart2js is blind to `dart:io` too, and permits more besides

Same probes, run through `dart compile js`:

| Library           | dart2js      | dart2wasm |
| ----------------- | ------------ | --------- |
| `dart:io`         | compiles     | compiles  |
| `dart:isolate`    | compiles     | compiles  |
| `dart:html`       | **compiles** | rejected  |
| `dart:js`         | **compiles** | rejected  |
| `dart:js_interop` | compiles     | compiles  |
| `dart:ffi`        | rejected     | rejected  |
| `dart:mirrors`    | rejected     | rejected  |

dart2js emits the same `_Namespace` throwing stub for `dart:io`. So **no Dart web
compiler gates `dart:io`** — switching targets buys no protection, and D-6 holds
regardless of D-7.

### 2.5 The JS/TS language boundary

Measured with `@JSExport` + `createJSInteropWrapper`, called from Node 24.18.0. Full
tables in [`js-api.md`](js-api.md) §1. The load-bearing results:

- **Nothing converts automatically** — `Future`, `Stream`, `List<T>`, `Uint8List` and
  custom classes all cross as opaque Dart handles.
- **An unconverted `Future` completing with an error killed the Node process** — no
  rejection, no catch. This is why [`acceptance.md`](acceptance.md) T6 gates on it.
- **Hand-adapted signatures work**: `JSPromise<JSString>` and friends yield real strings,
  a real `Uint8Array`, a real `Array`, and catchable rejections.
- **JavaScript objects can satisfy Dart interfaces** — a JS `{read, write}` was used
  behind a Dart `abstract interface class`. This is what lets TypeScript supply platform
  implementations, and is why Node needs no Dart package of its own.
- **dart2js on Node hangs silently without `globalThis.self = globalThis`** — Node has
  neither `self` nor `MutationObserver`, so Dart's microtask scheduler never runs and
  every Promise stays pending. No error is raised.

### 2.6 The collections API's write/read asymmetry (2026-08-18)

Measured against `packages/at_client/lib/src/collections/collections.dart` at HEAD. Drives
D-10/D-11 and `js-api.md` §5. **✓** = re-grepped at plan time; two line numbers reported by
initial exploration disagreed (`wherePath` at both `:3486` and `:4486`) — `:3486` is
confirmed correct and is the only one recorded below.

| # | Finding | Consequence |
| --- | --- | --- |
| F1 | Omitting **both** `fromJson` and `typeTag` is supported — `AtClient.collection()`'s pairing check (`:581-596`) fires only on an XOR. Precedent: `example/bin/collections_primitives.dart:18-27` uses `AtCollection<Map>` with neither. | Untyped binding is *possible*. D-11 declines it in favour of a declared-tag design — see F3. |
| F2 | **Read path is string-keyed.** `_rehydrate` (`:3033-3062`) looks up `_factoriesByTag[type]` from the tag on the stored envelope. Unknown tag → one `_logger.warning` + raw cast, **no throw**. | Reads degrade gracefully; a JS collection can read data written by a typed Dart peer. `CItem.type` (`:4726`) is the discriminator. |
| F3 | **Write path is `Type`-keyed.** `_resolveType` (`:2960` ✓) does `_factoriesByType[obj.runtimeType]`; anything unregistered stamps `'n/a'`. | **The finding D-11 is built on.** An untyped JS binding cannot write a meaningful type tag — a JS and Dart client cannot share a collection as equals without an additive change. |
| F4 | The `Predicate` AST is introspectable but **not serializable** — no `toJson`/`fromJson`, `CmpPredicate._` is private (`:4261`), `PathField.extract` is a live Dart closure (`path` is metadata only, `:4151-4155`). | A path-based query DSL must be built in Layer B (pure Dart), not bound directly — JS gets `.where(path, op, value)`, never the AST. |
| F5 | `PredicateOp` has 13 members (`:4204-4218` ✓); `like`/`inSet`/`between`/`contains`/`startsWith` throw `UnimplementedError` (`:4305-4307` ✓). | Must never appear in the `.d.ts` as working — `js-api.md` §9. |
| F6 | `Atsign` is `extension type Atsign._(String)` — **erased to `String` at runtime** (`at_commons-5.9.0/lib/atsign.dart:6`). `toAtsign()` normalises (lowercase, prepend `@`, strip right-side dots) and throws `InvalidAtSignException`. | No JS wrapper type needed, but normalisation must route through Dart or keys mismatch silently. |
| F7 | **No `dispose()` on `AtCollection`.** Fields at `:439`/`:447` say "Held so a future `dispose()` can cancel cleanly"; `availableEvents`' scheduler runs for the collection's lifetime (`:2786-2788`). | The facade must rely on the `(namespace, eventSource)` cache (`at_client_impl.dart:256`) rather than constructing per JS object — bounds, does not eliminate, a subscription leak. |
| F8 | `CEvent` is deliberately **not sealed** (`:5077`) — new subtypes ship in minors. | The JS discriminated union needs a default/unknown branch, permanently. |
| F9 | Collections code has zero direct `dart:io`, but requires `AtClient`, and `at_client_spec.dart:1` imports `dart:io`. | Not a new blocker — exactly what Phases 1–5 exist to remove. |
| F10 | `orderBy` (`:3496` ✓) and `thenBy` (`:3521` ✓) take `Comparable Function(CItem<T>)` closures. **No path-based ordering variant exists upstream.** | Any `orderByPath` in the facade is a Layer B invention that must be labelled as such, not attributed to upstream. |
| F11 | `SubSpec` is `const`-constructible but its only opener is `_openOnForTest` (`collections_test_hooks.dart:168`, `@visibleForTesting`, **not exported** from the barrel). | `watchWithTree` is unbindable today — `js-api.md` §9 excludes it, blocked on an upstream export rather than a design choice. |
| F12 | `CItem.toJson()` emits `{'type', 'obj'}` and the caller `jsonEncode`s it (`:4809`, `:1088` ✓); `jsonEncode` invokes `toJson()` on a non-primitive payload. | Confirms the carrier-class shim (D-11's fallback route) is mechanically viable, bounded by a fixed ceiling of concurrent tags per isolate. |

**Stability, both readings recorded.** `AtCollection`'s class doc (`:58-62`) declares
*"Status: stable"* and names its compatibility mechanisms (`interface class` modifier,
`final` event subclasses, pre-allocated enum slack); there is no `@experimental`. Against
that: the API is roughly four months old (born `df1272374`, 2026-04-27), took a breaking
change 2 days after introduction (`fb4c96587`, mandatory `typeTag`), reworked
`EventSource` semantics since, shipped 7 correctness fixes in 3.15.0-rc1, and has
**zero functional/e2e coverage** — all 209 tests in `packages/at_client/test/` are
mocktail unit tests against `MockAtClient`; nothing in `tests/at_functional_test/` or
`tests/at_end2end_test/` references it. `js-api.md` §10 marks the JS-side collections
surface unstable/0.x on this basis — attributed to the gap in *this project's* boundary
validation, not to a dispute of upstream's stability contract.

### 2.7 T2 runs locally and cannot run on a hosted runner (2026-08-27)

Measured while wiring Phase 0's CI jobs.

**The blocker.** On GitHub's `ubuntu-latest`, every `dart test -p node -c dart2wasm`
suite fails to load before any test body executes: the CJS bootstrap calls `instantiate`
from the ESM `.mjs` init file and receives `undefined`. The identical command passes on
Dart 3.12 + Node 24 locally. Neither version is pinned in
`.github/workflows/at_libraries.yaml`, so a failure in CI would be reporting a toolchain
mismatch rather than anything about this codebase — which is why T2 is absent from CI
rather than present and allowed-to-fail. An allowed-to-fail job that has never once passed
teaches a reader to ignore it.

**Two mechanics for whoever pins the pair.** `dart2wasm` emits one wasm module per test
*file*, so `--concurrency=1` is the wrong lever — it serialises the compilations that
dominate the wall clock without reducing the module count. And `Uri.base` throws under
dart2wasm on Node; code reachable from a suite cannot read it.

**What this does not say.** Nothing about whether our code is correct under WasmGC. The
suites that ran locally are evidence for the paths they touch; the gap between that and
CI is a scheduling fact, not a finding.

---

## 3. Superseded positions

| Position in `plan.md`                                                                                   | Status                                                                                              |
| ------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| "No `dart:io`. The compiler hard-errors if any *reachable* code transitively imports it." (§1)          | **False on Dart 3.12** — §2.1. Superseded by D-6.                                                   |
| "Isolates are experimental under dart2wasm" (§1)                                                        | Incomplete — `dart:isolate` compiles without complaint, so the compiler gives no signal either way. |
| "Use **conditional imports** … plus the injection seams" (§4, packaging strategy)                       | Superseded by D-1.                                                                                  |
| "One set of core packages … platform differences live behind conditional imports" (Goal 2)              | Superseded by D-1 / D-5. The packages stay single-sourced; the mechanism changes.                   |
| "No regression on native. Every conditional seam keeps the existing native path byte-for-byte" (Goal 3) | Narrowed by D-3 to a behavioural commitment.                                                        |
| Gates A1/A2 (`dart compile wasm`) as the leading acceptance criteria                                    | Demoted to T1 by D-6.                                                                               |
| Tasks I4–I8 (the `at_auth` sweep)                                                                       | Removed — owned by the PQ program's S-5/S-6.                                                        |

The predecessor `plan.md` is deleted rather than left in place, because its §1
constraint table and its A1/A2 gates are actively misleading. It remains in git history at
`d3e7dcdd5`, the commit that added it. The material worth keeping — the persistence
analysis, the `sqlite3` compile validation, the storage-backend comparison, the B-series
browser gates — is carried into [`design.md`](design.md) and
[`acceptance.md`](acceptance.md).

The file was still present until 2026-08-27, despite this section having asserted its
deletion since 2026-08-13, and the `33a062a61` named here as the recovery point is the
trunk commit the plan was *written against* — it never held the file.

### Positions from *this* doc set that have since been withdrawn

| Position                                                                                       | Status                                                                                                                         |
| ---------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| T0.2's **two-way** ratchet — a loosened baseline fails and demands an edit                     | Shipped **one-way**. A fix passes with no edit here; only tightening ever requires one. [`acceptance.md`](acceptance.md) T0.2. |
| T0.3's ban on `if (dart.library.` in a neutral `lib/`                                          | Withdrawn — D-1's amendment above: both branches of a conditional must be walked. Its cause is gone; not re-ruled.             |
| R5 — add the `dart test -p node -c dart2wasm` matrix dimension, allowed-to-fail                | Withdrawn. The hosted runner cannot load a suite at all; waits on a pinned Dart/Node pair. §2.7.                               |
| R1's plan to lift `packages/at_auth/test/wasm/dep_tree_test.dart` into a shared *test* utility | Shipped as a standalone CLI, `tools/wasm_shakedown`, run as its own CI job rather than as a per-package test.                  |
| The `public:_atkeys.<app>@<atSign>` server copy with an `unlocks[]` array and a merge-on-heal (PB-5 H/J, live-tested in L step 0a) | Superseded 2026-10-13/15 by K-6: one record per passkey, nothing shared, nothing merged. The code is not yet reworked (see K build state). |
| PRF input derived from the atSign (`prfEvalInput(atSign)`) | Superseded by K-1: the salt is constant. |
| K-6's per-passkey public record holding the @keys, with a TTL refreshed on open; K-8's APKAM private key inside that record | Superseded 2026-10-27 by K-10 (TTL-less pointer to the `enrollmentId`) and K-11 (private per-enrollment document, no APKAM private key). |

**Resolved.** A prior merge-time follow-up here tracked four references to
`docs/projects/wasm/plan.md` on the `at_client_sdk-atauth-wasm` branch. None reached trunk:
`at_auth_web.dart` and `test/wasm/` were never landed, at_auth 4.0.0-rc1 shipped
`at_auth_io.dart` and `wasm_barrel_test.dart` instead, and no reference to the deleted
`plan.md` survives anywhere outside this directory.

---

## 4. Corrections to the predecessor doc

**`at_server_status`'s `dart:io` import is used, not unused.** `plan.md` §3.5 and task
I13 described it as an unused import and a one-line delete. In fact
`packages/at_server_status/lib/src/model/at_status.dart` uses `HttpStatus.found`,
`notFound`, `serviceUnavailable`, `internalServerError` and `ok` across eight call
sites in `_rootHttpStatus()` and `_serverHttpStatus()`. Deleting the import does not
compile. The fix is integer literals or a local constant class. The claim was wrong
when written — the file is unchanged since `33a062a61`.

Related and unlisted when written: `at_server_status` was on the client path via
`at_auth`, whose `at_auth_impl.dart` carried a second native default,
`atServerStatus ??= AtStatusImpl(...)`. `at_auth` 4.0.0-rc2 drops both the dependency and
the default; the check it served is `at_lookup`'s `checkAtSignServer`, over an injected
lookup.

**`at_client_flutter` is not a platform implementer.** It implements exactly one
abstraction — `KeychainAtKeysIo extends WrittenAtKeysIo`
(`keychain_io_impl.dart:10`). All preference and path wiring lives in *app* code under
`example/` and `examples/`. It is a consumer.

**Inventory otherwise verified accurate** at HEAD `20f7f4da5`: the 21 `dart:io` files
across the six client-path packages (7/6/3/3/1/1), the 14 in excluded CLI packages, the
8 `dart:ffi` files all in at_chops, the single `dart:isolate` file, zero
`dart:html`/`dart:js`, and zero conditional imports in the main tree.

**Version staleness:** at_chops is 3.5.0 and at_lookup 3.6.1, both bumped since the doc
was written. Neither affects the analysis.

---

## 5. Open questions

**OQ-1 — Does `at_auth` ship a conditional default or a removed one? RESOLVED
2026-08-27: both, on different axes.** at_auth 4.0.0-rc1 shipped the *removed* default
where the question was originally asked — `FileAtKeysIo` is gone from `at_auth.dart`, and
the filesystem, raw-socket and `dart:io` HTTP code moved to `at_auth_io.dart`. It also
shipped one *conditional* default the prototype did not have: the reachability probe in
`probe_default.dart`. Neither the prototype's `src/io/defaults_stub.dart` nor
`at_auth_web.dart` exists on trunk.

So the inconsistency this question raised was settled on 2026-08-27, and not by either of
the two answers it offered: the conditional stood on the narrow ground that both of its
branches were real, and it cost T0.3 its ban. **4.0.0-rc2 makes the answer *removed* on
both axes** (2026-09-14): the probe and its conditional are gone, and `at_auth` checks an
atServer over the lookup its caller hands it. The record is against D-1 above.

**OQ-2 — Do the `_io` barrels ship in the same major as the interface change, or one
release ahead?** Shipping the barrel first lets consumers migrate their imports before
the default disappears, turning one hard break into two soft steps. Shipping together
is one release instead of two. Decide per package at execution time.

**OQ-3 — Where do platform capabilities hang: `AtClientPreference` or
`AtServiceFactory`?** `AtServiceFactory` (`at_client_manager.dart:265`) is the closer
analogue and already has real overrides; `AtClientPreference` is what callers already
touch and already carries `CryptoConfig` as precedent. See
[`design.md`](design.md) §4. **Resolved for storage by D-12, and for the transport on
2026-09-13** — a bundle and an `AtLookUpFactory`, both injected as named parameters on
`buildAtClient` and the `Atsign` verbs (not a static on `AtClient`, and not a preference
field). Open for the remaining capabilities.

**OQ-4 — File transfer: change the API, or extract the component?** Either
`uploadFile`/`downloadFile`/`reuploadFiles` move to `(bytes, name)` or a stream
abstraction, or file transfer becomes a separate optional native-only `AtFileTransfer`.
The second is smaller; the first is the better API. See [`design.md`](design.md) §2.8.

**OQ-5 — Which VFS?** **Resolved by D-26:** `SimpleOpfsFileSystem` in a dedicated web
worker, one directory per (atSign, enrollmentId). `IndexedDbFileSystem` is an opt-in fallback
only with flush-before-ack and a single-tab guard.

**OQ-6 — What is the acceptable WASM payload budget?** Compiled `.wasm` +
JS glue; `sqlite3.wasm` only for a consumer who injects a SQLite bundle (D-17). **Resolved by D-26 (W4):** +386 KB gz, fixed per app, accepted; D4 (raw IndexedDB) is not triggered —
[`design.md`](design.md) §5, gate X2.

**OQ-7 — Directory lookup from a browser.** `root.atsign.org:64` is a raw TLS socket.
The `proxy:` convention and the injectable `SecondaryAddressFinder` unblock
development, but a production browser client needs a WebSocket- or HTTPS-reachable
directory endpoint. Whose work is that, and does it belong in this project?
**Resolved 2026-10-23 by at_lookup 4.0.0.** The atDirectory already has an HTTPS face
(`GET /@alice` → `host:port`, `404` for an unknown atSign), and an atServer upgrades
`/ws` on its own TLS port. `webSocketLookUps()` uses both: `HttpsSecondaryAddressFinder`
(`package:web` `fetch`) for the lookup, `wss://` straight to the atServer for the
session. This is also the browser replacement for `root.atsign.org:64`.

**Production state (checked 2026-11-05).** The direct path works in production: a browser → CLI chat ran on two production atSigns on 2026-11-03 ([`at-talk-demo.md`](at-talk-demo.md)).

| Item | State |
| --- | --- |
| CORS on the atDirectory's HTTPS face | `https://root.atsign.org:64/@<atSign>` answers `200` with `Access-Control-Allow-Origin: *` (at_root_server 2.3.0, [at_server#2894](https://github.com/atsign-foundation/at_server/pull/2894)). Still open: an allowlist of origins in place of `*`, [at_server#2921](https://github.com/atsign-foundation/at_server/issues/2921). Only the finder's `fetch` needs CORS; WebSocket opens are not subject to it |
| Port | `:443` does not answer; the HTTPS face is on `:64`. `webSocketLookUps()` defaults `directoryPort` to 443 (`at_lookup_web.dart:49`), so a caller passes 64 |

**OQ-8 — How far does the `AtConnection` break reach outside this repo?** In-repo
callers are enumerated in [`design.md`](design.md) §2.1. External `implements
AtConnection` users are unknown.

**OQ-9 — Does `package:hive` compile as a dead stub under dart2wasm?** Hive 2.x's
internal conditional imports *should* resolve to the no-op `stub` backend when both
`dart.library.html` and `dart.library.io` are false. It gates whether dropping the
direct `hive` dependency is required or merely tidy. Note that §2.1 makes this less
comfortable than it sounds: a stub that compiles is exactly what does not prove safety.

**OQ-10 — Does `package:hive`'s stub resolve under *dart2js*?** OQ-9 asks this for
dart2wasm, where `dart.library.html` is false. Under dart2js it is **true**, so Hive may
resolve to its real IndexedDB backend rather than the no-op stub — a different outcome,
and possibly a working one. Re-ask against D-7's target before acting on OQ-9.

The JS/TS-surface questions (**JS-1..JS-8** — `cryptography`'s path under dart2js,
whether `AtCollection` is exposed (JS-2, **resolved** 2026-08-18 — see D-10), whether to
ship a dart2wasm build too, whether `at_client_web` keeps both jobs, who owns the npm
release, throw-vs-return-tuple for the error surface, upstream `writeTypeTag` vs. a
carrier-class shim for write-compatibility (JS-7), and the `AtClientManager` singleton
blocking multi-instance JS clients (JS-8)) live in [`js-api.md`](js-api.md) §11.

**Answered.** *Does `package:sqlite3`'s web entry point compile under dart2wasm?*
**Yes** — Dart 3.11.3, `sqlite3` 2.9.4, with a negative control that failed as
required. [`design.md`](design.md) §0.2. Runtime behaviour remains unproven and is
covered by T3.1 and X1. Note D-7 makes this the *less* critical of the two paths:
`package:sqlite3`'s web support was originally built for dart2js.

---

### Status changes, 2026-08-30

| Question | Now |
| --- | --- |
| **OQ-5** — which VFS | **Resolved by D-26** (2026-10-13): `SimpleOpfsFileSystem`, one directory per (atSign, enrollmentId), dedicated worker. `WasmVfs` stays rejected (D-21). The V1 default bundle still needs no VFS (D-17); this applies to a consumer injecting a SQLite bundle |
| **OQ-11** — instance-based `AtClientManager` | **Resolved by D-22** in the instance-based direction. The browser lane constructs its own manager; `getInstance()` is demoted over a major rather than deleted |
| **OQ-12** — process-global factory registry | **Resolved by D-22** — instance-per-client |
| **Argon2id / WebCrypto** | **Settled statically** — `cryptography` 2.9.0 has no Argon2id override and Argon2id is absent from the WebCrypto spec, so it always resolves to `DartArgon2id`. The deferred Argon2id UX work stands. See [`design.md`](design.md) §C1 |

### OQ-13 — Where does the monitor resume checkpoint live in remote-only? **RESOLVED 2026-09-15 by D-24**

`notification_service_impl.dart:434` (`_migrateLegacyLastReceivedNotificationKeys`) reads
`lastReceivedNotificationAtKey` from `getLocalSecondary()!.keyStore!`. Under D-18 (reversed
2026-11-13; the browser client now holds that key in `InMemoryAtClientStorage` for the session)
that call **silently succeeded and returned nothing** after every reload, replaying all notifications
with no error — a correctness bug rather than a crash, which is worse.

Options: accept the replay (in-memory), or give it a small IndexedDB record beside the key
envelope. **Recommend the latter**; it reuses the browser-storage layer the key store
already builds. Must be decided before the browser lane ships notifications.

**Resolution.** Neither option as posed: replay becomes a policy (D-24). The browser bundle
defaults to *window(1h)*, which bounds the replay with no checkpoint store at all. The
IndexedDB record stands, but only for a browser client that opts into *resume*.

> **Corrected 2026-11-02, revised 2026-11-05** (the 11-02 text said `exists` still throws; #2430 implements it; [rulings](https://github.com/atsign-foundation/at_client_sdk/issues/2439#issuecomment-6659633840)). The premise above is wrong. The method is `notification_service_impl.dart:428`, and the read never silently succeeds. As first built, `RemoteWriteThroughKeyStore.exists` **threw** `UnsupportedError`, the watermark read failed, and the monitor reconnected with no epoch, so a reconnect **lost the gap** (seen live: [`at-talk-demo.md`](at-talk-demo.md), `at_client_sdk-336`). In [#2430](https://github.com/atsign-foundation/at_client_sdk/pull/2430) `exists` is `get`-or-`KeyNotFoundException`, and the watermark is a `local:` key held in memory, so reconnects within a session resume from it and a page reload starts from the new session's creation time. The failure is a lost gap, not an unbounded replay. (Since 2026-11-13 `RemoteWriteThroughKeyStore` is gone: the client runs on `InMemoryAtClientStorage`, whose `exists` is the stock one, and the watermark behaviour above is unchanged.) The browser default is now *connect* with a reconnect supervisor (D-24, amended 2026-11-02).

### OQ-14 — Do the registrar asks land?

Unattended enterprise provisioning needs a machine-to-machine credential and a
deprovisioning endpoint from the **registrar**, which is another team. Interactive web
activation is unaffected and works today. Tracked in
[`enterprise-identity.md`](enterprise-identity.md); lead time is the risk.

### OQ-15 — What is the payload budget, and who owns it?

Open in every lineage; owner assigned in none. D-17 keeps `sqlite3.wasm` (~1 MB+) out of
the **default** V1 payload, which relieves the pressure but does not answer the question —
and a consumer who injects a SQLite bundle pays it back in full. Escalate rather than
invent a number.

### OQ-16 — Is dart2js or dart2wasm the primary JS/TS target?

D-7 rules dart2js the target for the JS/TS artifact and D-23 puts one TypeScript facade over it; dart2wasm is built and gated in CI (PB-3 stage6, PB-5 J) but advisory. The open part is product sign-off on that call, as against a Flutter Web `--wasm` build. Proposed in the PB-6 plan: dart2js primary, dart2wasm advisory. Not blocking V1 compile gates, which run both.

### OQ-19 — Do prf unlocks accumulate on the server copy? **RESOLVED 2026-10-15 by K-6**

Live test L step 0a found every new passkey appended an unlock to one shared public record, that nothing pruned dead ones, and that a stale device merged them back. Replaced by one PRF-keyed record per passkey with a refreshed TTL ([`browser-onboarding.md`](browser-onboarding.md)); since 2026-10-27 by K-10/K-11: one PRF-named pointer per passkey, without TTL, and one private document per enrollment. The implementation is still to do (K build state).

---

## 6. Decision log

| Date       | Entry                                                                                                                                                                                               |
| ---------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 2026-08-03 | Predecessor `plan.md` written against `33a062a61` by gkc. `package:sqlite3` web compile validated.                                                                                                  |
| 2026-08-12 | `at_client_sdk-atauth-wasm` worktree prototypes the at_auth barrel split and the dependency-tree walk; its `dep_tree_test.dart` header records that dart2wasm does not reject `dart:io`.            |
| 2026-08-13 | Measured and confirmed the dart2wasm library-acceptance matrix (§2.1), the runtime throw (§2.2), and the browser-free test gate (§2.3).                                                             |
| 2026-08-13 | **D-1..D-6 ruled.** Injection over conditional imports; no throwing stubs; breaking majors accepted; `at_client_web` the only new package; `_io` barrels for native; structural gate primary.       |
| 2026-08-13 | Doc set split five ways on the `docs/projects/pq` convention; `plan.md` deleted.                                                                                                                    |
| 2026-08-13 | Corrected the `at_server_status` "unused import" claim and the `at_client_flutter` "platform implementer" framing (§4).                                                                             |
| 2026-08-13 | Ceded `at_auth` to the PQ program's S-5/S-6; tasks I4–I8 removed from this backlog.                                                                                                                 |
| 2026-08-13 | Measured the JS/TS language boundary (§2.5) and the dart2js library matrix (§2.4); confirmed no Dart web compiler gates `dart:io`.                                                                  |
| 2026-08-13 | **D-7..D-9 ruled.** dart2js is the JS/TS compile target; the facade lives in `at_client_web` with D-4 unamended; keys cross as strings and events as callbacks. `js-api.md` added as the sixth doc. |
| 2026-08-18 | Added JS-6 (throw vs. return-tuple, supabase-js precedent) to `js-api.md` §11. |
| 2026-09-05 | **D-12 ruled.** Client storage becomes one injected bundle owning the keystore and the sync queue; S3 and §2.3's separate queue interface are superseded. `hiveStoragePath` deprecated; `stop()` releases storage. OQ-3 resolved for storage. |
| 2026-09-05 | **D-13 ruled.** Local storage is isolated per (atSign, enrollmentId), not per atSign — a scoped enrollment's data must not share a store with another scope. Names the atSign-only box-key defect; the isolation key (per-enrollment path vs box name) resolved in D-14. PR #2208 paused. |
| 2026-09-05 | **D-14 ruled.** The storage-isolation design resolves D-13's key: production stays atSign-keyed, the location is test-supplied and lives on the storage impls, a base-enforced per-location guard replaces X4's per-atSign one, `storage:` injects on `create` and the manager, and multi-enrollment fixtures use direct `create` with a lifecycle-owning test helper. X4a is at_client-only, not cross-repo. |
| 2026-08-18 | `plans/wasm/api-designing.md` written: the three-layer Dart facade split (Layer A/B/C) and the Axis A/B/C reference-SDK survey. `plans/wasm/key-storage.md` written, depending on the split. |
| 2026-08-18 | Measured the collections API's write/read asymmetry (§2.6, F1–F12) against `packages/at_client/lib/src/collections/collections.dart`. |
| 2026-08-18 | **D-9 amended, D-10 and D-11 ruled.** Collections (`AtCollection<T>`) become the sole JS/TS data plane; the flat key/value plane from the original §5.2 is removed, not deprecated in place. The Dart gear is typed via a declared `typeTag`; app types are never compiled into `at_client_web`. Write-compatibility with typed Dart peers is left open pending an upstream `writeTypeTag` or a bounded carrier-class shim (JS-7). `js-api.md` §5–§11 rewritten to match; `plans/wasm/api-designing.md` §2.3/§2.4/§2.6 rewritten for the collections-shaped Layer B. JS-2 resolved; JS-8 (the `AtClientManager` singleton blocking multi-instance clients) recorded. |
| 2026-08-24 | **Phase 0 landed** ([#2149](https://github.com/atsign-foundation/at_client_sdk/pull/2149)). The dependency-tree walk ships as `tools/wasm_shakedown` — a standalone CLI with its own test suite, not a per-package test as R1 specified — wired into `.github/workflows/at_libraries.yaml` as a hard gate. `at_chops` gated first. |
| 2026-08-25 | at_auth 4.0.0-rc1 ([#2179](https://github.com/atsign-foundation/at_client_sdk/pull/2179)), the PQ program's S-5: the `at_auth_io.dart` barrel split, `FileAtKeysIo` default dropped, registrar onto `package:http`. Ships one conditional export (`probe_default.dart`). |
| 2026-08-27 | **Phase 0 matured** ([#2183](https://github.com/atsign-foundation/at_client_sdk/pull/2183)). Gate config extracted to `.github/wasm_gates.yaml`; `controls` made mandatory; `at_auth` gated. **T0.2's two-way ratchet withdrawn** for one-way baselines, **T0.3's no-conditionals ban withdrawn** and restated as a both-branches-walked requirement (D-1 amended, OQ-1 resolved), **R5 withdrawn** — T2 cannot run on a hosted runner (§2.7). T0.4 remains unimplemented. |
| 2026-08-27 | Phase 1 in review as a three-PR stack: [#2162](https://github.com/atsign-foundation/at_client_sdk/pull/2162) (S4–S6) ready, [#2163](https://github.com/atsign-foundation/at_client_sdk/pull/2163) (S1, S2) and [#2164](https://github.com/atsign-foundation/at_client_sdk/pull/2164) (S3) draft. `plan.md` deleted, as §3 had asserted since 2026-08-13. |
| 2026-08-30 | D-20 ruled: the JS facade is authored once in TypeScript; `.js` and `.d.ts` are both generated. Corrects `js-api.md` §4/§8, which specified hand-writing both. |
| 2026-08-30 | D-13..D-19 ruled: remote-only V1; injected write-through `Secondary`; Dart on the main thread; async-only JS surface; redirect-only OIDC; no cross-origin-isolated VFS; no new process globals. `design.md`'s `cryptography`/`better_cryptography` claims corrected. OQ-5/11/12 closed or constrained; OQ-13..15 opened. |
| 2026-09-06 | **Reconciled with D-12.** The browser lane's rulings, first written 2026-08-30 as D-12..D-19, **renumber to D-13..D-20** — D-12 was taken by the storage bundle, which is the older claim on trunk. **D-13 amended:** V1 *ships* remote-only; it is a default and a payload budget, not a removed capability — the Hive, SQLite and `:memory:` bundles stay injectable. **D-14 amended:** remote-only is delivered as an `AtClientStorage` implementation (write-through keystore, no-op sync queue), not as a second injection route beside X4's factory — one gateway, not two. **D-12 amended** with the four things its interface must permit for that to hold. D-14's source facts re-measured against trunk `cd0327479`; X2/X3 made `LocalSecondary`'s sync queue injectable, which this design now uses instead of avoiding. Committed docs no longer cite the untracked working-notes directory. |
| 2026-09-13 | **The transport becomes the third leg of the platform bundle** (T9 done; OQ-3 resolved for the transport). at_lookup gains `AtLookUpFactory` and `secureSocketLookUps` (`at_lookup_io.dart`), plus an `onConnect` hook run once per new connection; at_client's entry points take `lookUps:` and carry it to the client's, sync's and monitor's connections; `AtClientPreference.decryptPackets`, `tlsKeysSavePath` and `pathToCerts` deprecated, read only by `defaultLookUps` until 4.0. Built on `gkc-client-lifecycle`. |
| 2026-09-13 | **D-16 ruled.** The browser lane must not foreclose enterprise identity. `enterprise-identity.md` added: the IdP lifecycle mapping, the atServer and registrar gaps, and the constraints E1–E7. |
| 2026-09-14 | **at_auth 4.0.0-rc2 builds no connection of its own.** Its lookup fallbacks, `atServerStatus ??=` and the reachability probes go; callers hand it an `AtLookupMuxable`, and its atServer check is at_lookup's neutral `checkAtSignServer`. The `probe_default.dart` conditional export goes with them, so D-1's one exception is gone; T0.3's ban is not re-ruled. `at_auth.dart` then reaches `dart:io` only through `at_lookup.dart` and `at_logger.dart`. |
| 2026-09-14 | **The browser-lane rulings restored.** Merge `b995e9cd7` (2026-09-13) resolved a D-13/D-14 number collision by taking trunk's side, and dropped the 2026-08-30 and 2026-09-06 rulings above from `decisions.md`, `roadmap.md`, `implementation-plan.md`, `acceptance.md`, `design.md` and `js-api.md`. Re-filed under the next free numbers: D-13 → **D-17** (V1 ships remote-only), D-14 → **D-18** (remote-only is an `AtClientStorage`), D-15 → **D-19** (main thread), D-16 → **D-20** (`Promise`-only), D-18 → **D-21** (VFS), D-19 → **D-22** (one client per atSign), D-20 → **D-23** (TypeScript-authored facade). Redirect-only OIDC (D-17 of 2026-09-06) is not re-filed: D-16's E3 already rules it. The rows above keep the numbers they were written with. Added in restoring: D-17 names its dependency on [at_server#2754](https://github.com/atsign-foundation/at_server/issues/2754); OQ-5 and OQ-6 restated against D-17/D-21; D-22 composes with D-13; the source lines D-12's amendment, D-18 and OQ-13 cite re-pointed at trunk `559e15bc9`; D-15 amended so `at_client_web`'s V1 storage leg is remote-only, SQLite-wasm V2. |
| 2026-09-15 | **D-24 ruled; OQ-13 resolved.** Notification replay is a policy — connect, resume, window (default 1h) or full — resolved once per notification service, with every reconnect resuming from the last notification received. Native keeps resume; the browser bundle defaults to `window(1h)`, so the IndexedDB checkpoint is needed only to opt into resume. `acceptance.md` X-R4 split into X-R4a–d, one per policy, and X-R4e for reconnects. OQ-13's source line re-pointed at trunk `688486e44`. |
| 2026-09-25 | **K-7 ruled.** OQ-P1 spike (#2269): PRF returns 32 bytes on 4 of 4 rows; `prf` is the unlock kind, `largeBlob` dropped. |
| 2026-10-07 | **D-25 ruled; D-5 amended.** Client storage is the app's choice, each backend from its own barrel, with a Hive default in one core file until 4.0; every client keeps local storage, and one with `isLocalStoreRequired` false and no storage is refused; the bare-keystore route and `persistenceBundle` are deprecated; each backend says what it protects at rest. D-12's amendment item 3 and D-18's consequence 2 built. Built in [#2327](https://github.com/atsign-foundation/at_client_sdk/pull/2327). |
| 2026-10-09 | **D-25 amended.** The storage docs no longer say what each backend protects at rest, which confused readers; they say only that end-to-end-encrypted values are stored in local storage as ciphertext, never in the clear (gkc). |
| 2026-10-13 | **D-26 ruled; W4 resolved.** Live lab ([`vfs-lab-results.md`](vfs-lab-results.md)): `sqlite3.wasm` +386 KB gz accepted; P1 = `SimpleOpfsFileSystem`, one directory per (atSign, enrollmentId), in a dedicated worker. D-21's table amended (SimpleOPFS is multi-atSign; IndexedDB loses unflushed writes and corrupts under two tabs). Chromium, Firefox 157, WebKit and Safari 27.0.1 agree on E3/E4; Chromium, Firefox and Safari agree on E7. Scope limits in D-26. |
| 2026-10-13 | **K-8 ruled; OQ-19 raised.** Live test L step 0a showed the shared `unlocks[]` copy leaks device count and accumulates dead entries; [`browser-onboarding.md`](browser-onboarding.md) proposes one record per passkey. PCAM private key moves inside the blob. |
| 2026-10-15 | **K-1..K-6, K-9 ruled** ([`atkeys-derivation.md`](atkeys-derivation.md)): constant salt, one PRF call then HKDF, atSign in labels, AAD = clear header, public-key match before PKAM, no per-write data key; record grammar probed on trunk with no server change. OQ-19 resolved. Departs from the architect's model on K-1 and K-2. |
| 2026-10-18 | Wasm doc set brought current: K-ledger, OQ-16/OQ-19, superseded `unlocks[]`/atSign-salt positions, roadmap and implementation-plan status, PB-3 stages merged into [`pb3-storage-bundle.md`](superseded/pb3-storage-bundle.md). |
| 2026-10-18 | **Dart package named `at_client_wasm`.** Amends D-4; the npm facade stays `@atsign/at-client-web`. Closes the W1 name question in `implementation-plan.md` §5b. |
| 2026-10-21 | **Revocation is final.** A revoked enrollment's PKAM stays refused; re-enroll after revoke needs explicit approver action; same-key re-enroll refused with `AT0032` is intended; no per-re-enroll seed salt; revoked with only the passkey is locked out by design. Mechanism (reinstate vs duplicate key) open. K-1..K-9 unchanged. |
| 2026-10-27 | **K-10, K-11 ruled; K-6, K-8 superseded; R-a closed; R-b dissolved.** K-10: TTL-less public pointer `public:_<lookupHex>.atkeysv@<atSign>` sealing the `enrollmentId` (`typ:"eid"`), written once at enroll, hidden from every scan, read unauthenticated. K-11: private document `atkeys.<eid>.a.__e@<atSign>`, read over PKAM by that enrollment only, no private key needed to open; CRAM reads but cannot write it; revoke, delete and unrevoke move it. K-6 survives as K-10's name and read grammar; K-8's signing-algorithm choice survives. Re-enroll after revoke = approver `enroll:unrevoke` (same `enrollmentId`, same public key, original expiry; no server change). "Revocation is final" restated as approver policy. Evidence: at_server trunk `acd5a4ba`. K-5 and K-12 were ruled later the same day (rows below); the K-12 fallbacks and rotation stay open. |
| 2026-10-27 | **K-5 re-ruled.** The public-key match runs after PKAM and before the restored @keys are used for any encrypt or decrypt; mismatch is a hard fail. Replaces "before PKAM", which K-11 made unmeetable; K-5′ is retired into K-5. Limit stated in the ruling: a compromised atServer can roll back the document and the published keys together, so K-5 defends partial rollback only; a stale-but-valid document with unchanged public keys also passes. Binding `enrollmentId` and record name into the AAD stays a proposed follow-up. |
| 2026-10-27 | **K-12 ruled (passkey-derived PKAM key).** The PKAM key is derived from the passkey and is the primary path: `HKDF(P, "at_auth/custody/auth-seed/v1\|<atSign>")` seeds ML-DSA-65, never stored. With it the passkey alone restores the session (R3), and the K-11 ledger has a ruled PKAM key. Fallbacks (no-PRF authenticator, lost or wiped passkey, IndexedDB-held key, second passkey) and rotation stay open, not ruled. |
| 2026-10-23 | **D-15 amended; OQ-7 resolved.** at_lookup 4.0.0 closes T3–T7 (T8, publish, remains): `webSocketLookUps()` is an `AtLookupImpl` over a `WebSocketTransport`, resolving through the atDirectory's HTTPS face and connecting `wss://` to the atServer directly; the fixed-address factory is dev-only. Web back-pressure is bounded, then closed. Open dependencies: at_root_server 2.3.0 (CORS) deployed to `root.atsign.org`, and the prod `:443` listener. Recorded here 2026-10-28. |
| 2026-10-28 | **K-13 ruled: K-12 fallbacks.** (a) No-PRF authenticator: the PKAM key sealed under a passphrase-derived key, stored as a server-held public-readable record (option S) fetched by lookup hash, so no PKAM is needed to read it; no TTL; the user may choose the passphrase (not generated-only). (b) Lost or wiped passkey: no recovery path; enroll fresh (OTP + approver), approver revokes the old enrollment. (c) IndexedDB holds the hint only (c1); caching the derived key (c2) rejected. (d) A second passkey is its own enrollment, not a backup. No at-rest expiry; revocation is the kill switch. Opens Q-10 (passphrase entropy floor, Argon2id parameters, lookup-key derivation). U-2 stays open. Closes browser-onboarding Q-6. |
| 2026-10-28 | **PB-0 reservation dropped.** No D-numbers are held for PB-0's unfiled rulings (the portal-requirements routing, R-5); they take the next free numbers when filed. The old reservation of D-26..D-28 also collided with D-26 (SimpleOPFS). |
| 2026-10-30 | **K-14..K-16 ruled.** K-14: no document replica; IndexedDB holds the hint only (closes the open replica question). K-15: the portal-cut envelope (R-5/R-6) is not a browser bootstrap; APKAM enrollment (`5vf.7`) is the only one, `cut_keys` stays dev-only (closes the Q-3 remainder). K-16: K-13 a deferred behind Q-10 and `2fk`, first release PRF-only; no-WebAuthn takes the no-PRF path and is deferred with it. |
| 2026-10-31 | **K-17 ruled; K-10 amended.** The pointer moves from `atkeysv` to a per-passkey namespace `ns = HKDF(P, "at_auth/custody/ns/v1\|<atSign>")`; enrollments request `<ns>:rw` instead of `atkeysv:rw`. Closes bead `m0j` (cross-enrollment overwrite) except for CRAM. Cost: the approver sees an opaque namespace. |
| 2026-11-02 | **Browser notifications ruled; D-19 and D-24 amended; OQ-13 corrected** ([#2439](https://github.com/atsign-foundation/at_client_sdk/issues/2439), [rulings](https://github.com/atsign-foundation/at_client_sdk/issues/2439#issuecomment-6659633840)). V1 is Tier 1 only. The monitor runs in a leader tab elected by a Web Lock, and a `BroadcastChannel` carries the ciphertext lines to the other tabs. A worker monitor is a path to explore. The browser default replay is *connect*, with a reconnect supervisor. The atServer's since filter becomes inclusive ([at_server#2922](https://github.com/atsign-foundation/at_server/issues/2922)), and dedupe by notification id becomes mandatory. Directory CORS is [at_server#2921](https://github.com/atsign-foundation/at_server/issues/2921). Deferred to V2: Tier 2 tickle push, the worker monitor and Chrome Android OS notifications. OS notifications are opt-in. (ruled by srieteja) |
| 2026-11-05 | Doc set brought current: #2214 closed, superseded by [#2415](https://github.com/atsign-foundation/at_client_sdk/pull/2415) (4.0.0 package set; #2399's transport reached trunk through it). The remote-only classes and `at_client_wasm` are in [#2430](https://github.com/atsign-foundation/at_client_sdk/pull/2430), with CI in [#2431](https://github.com/atsign-foundation/at_client_sdk/pull/2431) and tracking in [#2437](https://github.com/atsign-foundation/at_client_sdk/issues/2437). Every wasm-gated barrel now has 0 blocked packages. OQ-13's correction revised: `exists` is implemented in #2430, and the watermark is an in-memory `local:` key, so a reload, not a reconnect, loses the gap. From the #2428 review: **K-18** (`user.id` = 64 random bytes; the hint gains the atSign; canonical atSign = `toAtsign()`; first ruled as `SHA-256(atSign)` the same day); D-19's `BroadcastChannel` keyed like its lock, with last-seen handover; D-24's browser preset marked not on trunk (then built in #2451, which took it out before merging; see 2026-11-10); D-25 amended for 4.0.0's required `storage`; OQ-7's production state (CORS `*` on `:64`, direct path ran 2026-11-03); the 2026-11-02 rulings recorded on [#2439](https://github.com/atsign-foundation/at_client_sdk/issues/2439#issuecomment-6659633840). (ruled by srieteja) |
| 2026-11-06 | From the #2428 review: **K-18 amended**: a random `user.id` makes re-enrollment add a passkey; `user.displayName` = `<enrollment time> · <deviceName>`, the time UTC to the minute and the deviceName cut to fit 64 bytes (the atSign is in `user.name`; a same-day revoke and re-enroll keeps the deviceName); recovery offers another passkey or atSign on no pointer and on a refused PKAM (`AT0027` or `AT0028`). D-24's inclusive-filter amendment carries #2451's detail (the server change, handover replay, `_isDuplicate`) so #2451 no longer edits this file. Later: the dedupe is seeded from every id the stored watermark keeps at its millisecond, at_server#2922 waits for a release carrying it, follower tabs dedupe forwarded lines, and K-18's canonical atSign also covers K-3 and K-17. (ruled by srieteja) |
| 2026-11-10 | D-24 brought current once [#2451](https://github.com/atsign-foundation/at_client_sdk/pull/2451) merged: the dedupe is on trunk, keyed by the pair (from, id) with the sender canonical, and the watermark stores `[from, id]` pairs capped at 1024. D-19's handover dedupes by the same pair. The browser preset was taken out of #2451 before it merged, and where browser presets live is still open. |
| 2026-11-11 | D-24's policy is implemented in [#2476](https://github.com/atsign-foundation/at_client_sdk/pull/2476): `AtClientPreference.notificationReplay` takes `connect`, `resume` (the default), `window(d)` and `full`, and `fetchOfflineNotifications` is deprecated. The start resolves once per notification service and a failed read is retried on the next connect; a window start is never later than service creation and a negative duration is zero. A live test covers `full` sending `monitor:0` to an atServer. (implemented by srieteja) |
| 2026-11-13 | **D-18 reversed** (review of [#2430](https://github.com/atsign-foundation/at_client_sdk/pull/2430)). The remote-only storage path is deleted; the client runs on `InMemoryAtClientStorage`. Key custody follows K-16. [`pb3-storage-bundle.md`](superseded/pb3-storage-bundle.md) moved to `superseded/`. D-12, D-15, D-17 and D-24 annotated and `acceptance.md` X-R1..X-R3 amended to match: remote-only is the routing preference, and sync still runs, since only an explicit `useRemoteAtServer = false` keeps a write local. |
| 2026-11-16 | **D-27 proposed** (review of [#2488](https://github.com/atsign-foundation/at_client_sdk/pull/2488)). The JS collections adapter replaces the `AtEasy` facade and J1/J1a shrink to it; not accepted until it has a row in `docs/architecture/decisions.md`. D-11's 2026-11-14 note is restored as written and a 2026-11-16 status added; T6.9 is expected-red again. |
| 2026-11-16 | **D-27 accepted** by gkc in the review of [#2488](https://github.com/atsign-foundation/at_client_sdk/pull/2488); its row is added to `docs/architecture/decisions.md`. |
| 2026-11-16 | **D-28..D-31 proposed**: concurrent writers expected with refuse-and-stop in V1, the non-extractable WebCrypto sealer, the client closing its key store through `ClosableAtKeysIo`, and a sealed @keys document read through an injected document store. Not accepted until gkc rules and each has a row in `docs/architecture/decisions.md`. |
| 2026-11-17 | **D-32 proposed**: per atSign, IndexedDB holds the hint plus at most one sealed pending onboarding record, deleted on completion, drop or discard. Not accepted until gkc rules and it has a row in `docs/architecture/decisions.md`. |
| 2026-11-19 | **K-5 amended** (Gary, 2026-11-19, 'Approve R1 as written (Recommended)'). A login without saved hints whose onboarding's own delete of the CRAM secret answered and whose completion is still due publishes the document's key over the other instead of failing; the onboarding records that its delete answered in its `completion-due.<enrollmentId>.a.__e` record. Rejected: the hard fail for every such login, which left the Atsign needing a new CRAM secret from its registrar, and an exception for any login while the completion is due, which would publish over a key another tool published after it activated with the same CRAM secret and deleted it. The 2026-10-27 rows above keep the wording they were ruled with. |
| 2026-11-19 | **D-33 accepted** (gkc, 2026-11-19, 'Approve both (Recommended)'): once its pointer is written, a failed onboarding throws `PasskeyOnboardingIncompleteException` for an `Exception`; an `Error` and any earlier failure are thrown as they are. Its row is in `docs/architecture/decisions.md`. |
| 2026-11-20 | **Dart package renamed `at_client_web`**, the name D-4 gave it; amends the 2026-10-18 amendment. The browser's saved names move with it (gkc, 2026-11-20, 'Rename them now (Recommended)'): the IndexedDB database and its stores, the PRF-miss `localStorage` key and the setup Web Lock prefix, with no migration. A browser that ran an earlier build keeps its old data unused. The npm facade name is unchanged. |
| 2026-11-20 | **D-31 accepted** (gkc, 2026-11-20, 'Accept all nine (Recommended)'): a key store may keep a sealed @keys document on the atServer, locking, reading, writing and reading it back only through a document store the session injects, as `AtServerAtKeysIo` does; one that opens or holds its own connection, or sends or receives keys unsealed, stays outside A8. Invariant A8 amended to match. Its row is D-33 in `docs/architecture/decisions.md`. |
| 2026-11-20 | **D-29 accepted** (gkc, 2026-11-20, 'Accept all nine (Recommended)'), its text corrected to the code: the browser imports the 32 bytes HKDF derives under the seal-key label as a non-extractable AES-GCM key for encrypt and decrypt only, rather than creating a key, and the bytes pass through Dart memory first. Its row is D-34 in `docs/architecture/decisions.md`. |
| 2026-11-20 | **Passkey HKDF labels kept as built** (gkc, 2026-11-20, 'Accept all nine (Recommended)'): the record id, pointer namespace, seal key and auth seed are derived with HKDF-SHA256, an empty salt and the info `<label>\|<canonical atSign>`, under the labels `at_auth/custody/<name>/v1`. Only builds that never reached trunk or a release derived with the earlier `atkeys-*` labels, so nothing moves. The 2026-10-31 row above and the key-sources profile are corrected to these labels, and the profile's `salt = userHandle` to the empty salt. Rejected: a `userHandle` salt, which no derivation call can obtain and which adds nothing the atSign in the info and the per-passkey PRF output do not already give. |
| 2026-11-20 | **Passkey formats promised from the first stable release** (gkc, 2026-11-20, 'Accept all nine (Recommended)'): the passkey libraries of at_auth and at_client and the browser package carry no `@experimental` marker. From the first stable release of each, these are a compatibility promise, and a change needs a compatibility path: the HKDF labels; the sealed-record layout (`v: 2`, `alg`, `kdf`, `typ`, `iv`, `ct`, with the record's atSign and type in its authentication data); and the atServer record names (the `atkeys.<enrollmentId>.a.__e` document, the `_<lookupHex>.<ns>` pointer, the `atkeys-lock.<enrollmentId>.a.__e` lock and the `completion-due.<enrollmentId>.a.__e` record). Rejected: `@experimental`, which would license changing exactly these, and a changed label or name strands every Atsign onboarded with a passkey. |
| 2026-11-24 | **Layer renames (D-45) were withdrawn on 2026-11-24, before merging.** Every trunk type name and file path stays as it was, except `CollectionErrorCodes`, and except the five exception classes that moved into `lib/src/exceptions.dart` (`JsCollectionsError` is no longer declared in `js_collections_adapter.dart`), with `JsCollectionsError` and `JsUnreadable` changing shape to carry `CollectionFailure kind`. The path D-27 cites (`lib/src/collections/js_collections_adapter.dart`) still exists. |
