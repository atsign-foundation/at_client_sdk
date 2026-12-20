# js-api.md — Consuming `AtClient` from JavaScript and TypeScript

**Status:** design doc (proposed). Lives in `docs/projects/wasm/`.
**Purpose:** how a JavaScript or TypeScript application consumes the browser-capable
`AtClient` — the compile target, the API surface, what the language boundary forces on
that surface, and what is deliberately excluded.
**Lane:** this doc owns *the non-Dart consumer story*. For the neutrality thesis see
[`roadmap.md`](roadmap.md); for the internal seams see [`design.md`](design.md); for
sequencing see [`implementation-plan.md`](implementation-plan.md); for the gates see
[`acceptance.md`](acceptance.md); for the rulings see [`decisions.md`](decisions.md).
**Measured against:** Dart SDK 3.12.0 (stable), Node 24.18.0, 2026-08-13.
**Revised 2026-08-18:** §5 rewritten end-to-end — the flat key/value plane is removed
(D-10) and `AtCollection<T>` (`packages/at_client/lib/src/collections/collections.dart`)
is the sole JS/TS data plane (D-9 amended, D-11 added). §6, §8, §9, §10 and §11 updated to
match; see `decisions.md` §2.6 for the measured findings this rewrite is based on and
the Layer A/B/C design note §2.3–§2.4 for the Dart-side (Layer B/C) shape.

## Table of contents

- [0. Why this doc exists](#0-why-this-doc-exists)
- [1. The measured boundary](#1-the-measured-boundary)
- [2. Compile target: dart2js](#2-compile-target-dart2js)
- [3. What choosing dart2js changes upstream](#3-what-choosing-dart2js-changes-upstream)
- [4. Where the facade lives](#4-where-the-facade-lives)
- [5. The TypeScript surface](#5-the-typescript-surface)
- [5a. The npm API (alpha)](#5a-the-npm-api-alpha)
- [6. Error mapping](#6-error-mapping)
- [7. TypeScript-supplied implementations, and Node](#7-typescript-supplied-implementations-and-node)
- [8. npm packaging](#8-npm-packaging)
- [9. Deliberately excluded](#9-deliberately-excluded)
- [10. Risks](#10-risks)
- [11. Open questions](#11-open-questions)

---

## 0. Why this doc exists

The rest of this project makes `at_client` implementation-neutral so it runs in a
browser. Every other doc assumes the *consumer* is a Dart program: `at_client_web` is
"platform glue, playing the role `at_client_flutter` plays for mobile — app authors
depend on this."

That leaves the obvious next question unanswered. A React app, a Node service, or a
TypeScript MCP server cannot depend on a pub package. This doc specifies what they
depend on instead.

**Consumer profiles**, and what actually differs between them:

| Consumer                                | Transport                     | Storage                                                        | Notes                                                                                                 |
| --------------------------------------- | ----------------------------- | -------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------- |
| Browser SPA (React/Vue/Svelte, bundled) | `WebSocket`                   | IndexedDB / SQLite-wasm, Dart-side                             | The primary target.                                                                                   |
| Node service                            | `WebSocket` (Node 22+ global) | **Must be supplied from TypeScript** — Node has no `indexedDB` | Also needs the loader shim in [§7](#7-typescript-supplied-implementations-and-node).                  |
| TypeScript AI agent / MCP server        | as Node                       | as Node                                                        | Wants the flattest possible surface; favours [§5](#5-the-typescript-surface) over the collection API. |

Storage is the only real fork. Transport, connectivity and crypto are identical across
all three.

---

## 1. The measured boundary

Everything in this section was measured directly, not taken from documentation. It is
the reason the surface in [§5](#5-the-typescript-surface) looks the way it does.

### 1.1 Almost nothing converts automatically

A member carrying a member-level `@JSExport()` on a class and installed with
`createJSInteropWrapper` is exposed as an own property on a plain JS object; only the
annotated members cross. A class-level `@JSExport()` exposes every concrete instance
member instead, private ones included. What those members *return* is the problem:

| Dart return type        | What JavaScript receives                                    |
| ----------------------- | ----------------------------------------------------------- |
| `String`, `int`, `bool` | Correct JS primitive                                        |
| `Future<T>`             | **Opaque Dart handle** — not a thenable; `await` is a no-op |
| `Stream<T>`             | **Opaque Dart handle**                                      |
| `List<T>`               | **Opaque Dart handle**                                      |
| `Uint8List`             | **Opaque Dart handle**                                      |
| Custom Dart class       | **Opaque Dart handle**                                      |

### 1.2 The failure mode is a process kill, not a type error

An unconverted `Future` that completes with an *error* does not reject. It surfaced as an
uncaught exception that **terminated the Node process**.

This is the same defect class the neutrality programme exists to eliminate — compiles
clean, dies at runtime — reappearing one layer up. It is why
[`acceptance.md`](acceptance.md) T6 gates on it explicitly.

### 1.3 Hand-adapted signatures work correctly

Rewriting each method to return `JSPromise<JSString>`, `JSPromise<JSUint8Array>`,
`JSPromise<JSArray<JSString>>` and so on produces exactly what a JS caller expects: real
strings, a real `Uint8Array`, a real `Array`, real `null`, and catchable rejections.

`Future<T>.toJS` requires **`T extends JSAny?`**, so `Future<String>` and
`Future<List<String>>` have no `.toJS` — each must be mapped first. **Every async method
carries this tax.** It is the single largest cost in the facade, and it cannot be
generated from the existing Dart API.

### 1.4 `Stream` has no bridge

There is no `Stream.toJS`, no `JSAsyncIterable`, and no community package supplying one.
`dart:js_interop` gained `JSIterable`/`JSIterator` in Dart 3.12, but the CHANGELOG
describes them as modelling the **synchronous** iteration protocol only.

The working translation is a callback subscription returning an unsubscribe function —
measured delivering events and cancelling cleanly:

```dart
JSFunction subscribe(JSFunction onEvent) { … return (() => sub.cancel()).toJS; }
```

### 1.5 JavaScript can implement a Dart interface

A plain JS object with `async read(k)` / `async write(k, v)` was adapted behind a Dart
`abstract interface class` and used by Dart code, which awaited into JavaScript
correctly.

**This is the most consequential finding in this doc.** The injection seams
[`design.md`](design.md) is already building — `AtTransport`, the storage factory,
`AtKeysIo` — can be satisfied *from TypeScript*. It is what lets one artifact serve both
the browser and Node ([§7](#7-typescript-supplied-implementations-and-node)).

---

## 2. Compile target: dart2js

**Ruling: the JS/TS artifact is built with `dart compile js`.** Recorded in
[`decisions.md`](decisions.md) D-7.

The facade source is **identical** for both compilers — same `dart:js_interop`, same
`@JSExport`, same `.toJS`. So this is a packaging decision, not a design one, and it is
reversible at any time for zero source cost.

Measured by compiling the same facade both ways:

|                              | **dart2js**                                                                             | dart2wasm                                                                                |
| ---------------------------- | --------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| Output                       | **1 file**, 77 KB (**24.5 KB gz**)                                                      | 4 files: 52.7 KB `.wasm` + 13.4 KB `.mjs` + `.wasm.map` + 79 B `.support.js` (~25 KB gz) |
| Loading                      | `require` / `<script>`; runs `main()` on load                                           | fetch → `compile` → `instantiate` → `invoke`                                             |
| Bundlers                     | **trivial — it is just JavaScript**                                                     | manual `.wasm` asset handling, per bundler                                               |
| Browsers                     | **universal**                                                                           | Chrome 119+ / Firefox 120+ / Safari 18.2+                                                |
| CSP                          | ⚠️ **not "nothing special"** — see §8a                                                   | requires `script-src 'wasm-unsafe-eval'`                                                 |
| Node                         | works; needs the shim in [§7](#7-typescript-supplied-implementations-and-node)          | works unmodified                                                                         |
| `is` / `as` on interop types | **correct**                                                                             | **broken** — all interop types share one `externref` representation                      |
| Promises                     | **real native `Promise`**                                                               | `JSPromise` (also awaitable)                                                             |
| Arrays                       | carry a harmless `Symbol($ti)`; `Array.isArray`, spread and `JSON.stringify` all behave | clean                                                                                    |

**Size parity is the headline.** dart2wasm's advantage does not materialise at this
scale — 24.5 KB vs ~25 KB gzipped. Dart's own performance claim is qualified to *"large
applications using deferred loading"*, which a library is not. Every other row favours
dart2js for something other people bundle.

Precedent: **Sass** — the most-consumed Dart library on npm — ships dart2js, recently
enough for it to be a deliberate choice rather than legacy.

Under dart2js the facade behaved identically to dart2wasm across the whole probe: real
`Promise`s, a real `Uint8Array`, `Array.isArray` true, catchable rejections carrying the
same message, working subscribe/unsubscribe, process survives.

---

## 3. What choosing dart2js changes upstream

dart2js relaxes constraints that the rest of this doc set treats as absolute. Recording
that here rather than letting it erode silently.

**Measured library-acceptance matrix:**

| Library           | dart2js      | dart2wasm |
| ----------------- | ------------ | --------- |
| `dart:io`         | compiles     | compiles  |
| `dart:isolate`    | compiles     | compiles  |
| `dart:html`       | **compiles** | rejected  |
| `dart:js`         | **compiles** | rejected  |
| `dart:js_interop` | compiles     | compiles  |
| `dart:ffi`        | rejected     | rejected  |
| `dart:mirrors`    | rejected     | rejected  |

1. **The compile gate gets weaker still.** Under dart2js, T1 catches only `dart:ffi`
   (and `dart:mirrors`, which this codebase does not use). [`decisions.md`](decisions.md)
   D-6 already ranks the structural T0 gate above the compiler; dart2js makes that ruling
   *more* load-bearing, not less.
2. **"No `dart:html` / `dart:js`" becomes self-imposed.** Under dart2wasm it was
   compiler-enforced. Under dart2js it is a policy kept in order to leave dart2wasm open
   — so it moves into [`acceptance.md`](acceptance.md) T0.1 as an explicit rule.
3. **The Web Crypto path is reachable under both web targets, for `cryptography`.**
   `cryptography` uses `dart:js_interop` and a **runtime** `window.isSecureContext`
   probe, so its branch is selected under *both* web targets and the compiler does not
   decide it. It backs the **default AES path**, and no at_chops dependency requires
   `dart:html`. So under dart2js and dart2wasm alike, AES-CTR with a 16- or 32-byte key
   is Web Crypto-backed in a secure context and pure Dart otherwise.
   Argon2id is **not** affected either way: `cryptography` 2.9.0 has no Argon2id override
   and Argon2id is absent from the WebCrypto spec, so the deferred Argon2id work stands.
   See [`design.md`](design.md) §C1 and [§11](#11-open-questions).
4. **Storage gets safer, not riskier.** `package:sqlite3`'s web support was originally
   built for dart2js — `common.dart` documents interfaces implemented by "the `dart:ffi`
   and the `dart:js` WASM version". The validated dart2wasm compile was the *less*
   proven of the two paths.

**Nothing here weakens the neutrality work.** `dart:io` compiles and then throws under
**both** compilers — dart2js emits the same `_Namespace` stub. The neutrality programme
is required either way, and T0 is compiler-independent. *The neutrality work is the
product; the compiler is a packaging decision.*

---

## 4. Where the facade lives

**Inside `at_client_web`.** No new Dart package;
[`decisions.md`](decisions.md) D-4 stands.

1. **The npm package is not a Dart package.** It is a build artifact — the compiled Dart
   `.js` engine plus a wrapper **authored once in TypeScript**, from which both the
   shipped `.js` and the `.d.ts` are generated (§8, D-23). Publishing to npm implies no
   pub package.
2. **The facade is an entry point, not a library.** `dart compile js` compiles a
   *program*. The facade only exists because a `main()` calls `createJSInteropWrapper`
   and installs the result. Packages ship entry points routinely without being split.
3. **Dart consumers do not pay for it.** The facade is reachable only from that entry
   point's `main()`, so it tree-shakes out of any Dart application that imports
   `at_client_web` as a library.
4. **JS objects built from item data have a null prototype.** Item `data`, `sharedWith`
   entries and every other value read from an item reach JavaScript only through the
   facade's conversion, which creates each object with `Object.create(null)` (or an
   equivalent). Keys such as `__proto__` or `constructor` are then plain properties.

```
packages/at_client_web/
  lib/at_client_web.dart         # Dart-facing platform impls — unchanged by this doc
  lib/src/js/                   # the @JSExport facade, marshalling, error mapping
  lib/src/collections/          # js_collections_adapter.dart: Dart-side translation onto
                                #   AtCollection, unexported, VM-tested (§5.5)
  web/at_client_bridge_entry.dart  # main() that installs __atsignAtClientWeb ← dart compile js
```

**What the alpha ships.** The bridge entry is `web/at_client_bridge_entry.dart`, compiled by
the release build to `build/at_client_web.js`. It installs one global,
`__atsignAtClientWeb`, whose only member is `create`; the session and collection objects
it returns are `@JSExport` wrappers in `lib/src/js/bridge.dart`. The TypeScript wrapper —
the `src/` + `dist/` tree in [§8](#8-npm-packaging) — now lives in the `at_js` repository
as `packages/at_client_web` (`@atsign/at_client_web`), to be published only under the
`alpha` dist-tag. See [§5a](#5a-the-npm-api-alpha).

**Bridge releases.** A release is started by hand: run the workflow
`at_client_web_bridge_release.yaml` (`workflow_dispatch`, with a `target` input defaulting
to `dart2js`) from `trunk`. It resolves the workspace's dependencies at dispatch time
(`dart pub get` in `packages/at_client_web`) and attaches the declared target's files to a
prerelease of this repository: `at_client_web.js` and `at_client_web.js.sha256` under
`at_client_web-bridge-<version>` for `dart2js`, or `at_client_web.wasm` and `at_client_web.mjs`
under `at_client_web-bridge-wasm-<version>` for `dart2wasm` (advisory, OQ-16). The `<version>` is the
`version:` in `packages/at_client_web/pubspec.yaml`: bump it, and make its heading the first one in
the package `CHANGELOG.md`, before dispatch; a re-dispatch of a version already released fails. The
release notes and `targetCommitish` name the commit. Both targets also attach
`bridge-manifest.json`. One `SHA256SUMS` covers the target's compiled files plus the manifest —
the dart2js `.sha256` sidecar is a copy of the js digest and is not hashed itself — and each
published file plus `SHA256SUMS` carries a build provenance attestation. The bundle is built
in a read-only job; a separate job verifies it, attests it and creates the prerelease; and a
final job adds an SLSA provenance file (`multiple.intoto.jsonl`) for the release's files. The
npm package pins one tag and verifies its files against `SHA256SUMS`.

**The bridge manifest.** `packages/at_client_web/bridge-manifest.json` lists every exported
bridge method (`surface`), the closed `errorCodes` and `collectionErrorCodes`, and a
`schemaVersion` (1). `tool/manifest.dart` generates it from Dart constants
(`bridgeSurface`, `atErrorCodes`, `collectionErrorCodes`); the file is committed, and
`test/js/manifest_test.dart` fails when it differs from the generator's output or when
`bridgeSurface` disagrees with the `@JSExport` classes. The bytes do not depend on the compile
target. The release build compares the manifest it builds with the committed one. Additive
changes keep `schemaVersion` 1; a rename or removal is a bridge-contract major.

The build resolves dependencies at dispatch time: `dart pub get` runs in
`packages/at_client_web`, and no dependency lock is committed. The release uses the Dart
stable channel (`dart-channel: stable`), as the package's CI does, through the shared setup
action, which installs Flutter first and the Dart SDK last; setup-dart prepends its
directory to PATH, so Flutter's bundled dart cannot shadow it. The release notes record the
Dart SDK version and the resolved `pubspec.lock`'s sha256, so a published bundle stays
traceable.

```mermaid
flowchart LR
  A["dispatch from trunk: target dart2js or dart2wasm"] --> B{"pubspec version valid, first CHANGELOG heading is that version, tag and release not yet published?"}
  B -- no --> N["fail: error names the cause, nothing published"]
  B -- yes --> C["build: contents read"]
  C --> C1["tool/build.sh --target, then its manifest bytes compared with the committed bridge-manifest.json"]
  C1 --> D["one artifact"]
  D --> E["release: contents, id-token, attestations write"]
  E --> E1["tag from the package version, asset list from the target; the commit stays in the notes, --target and the attestation"]
  E1 --> F{"bundle and SHA256SUMS exactly the expected set, manifest included?"}
  F -- no --> X["fail: nothing published"]
  F -- yes --> G["sha256sum --strict, attest"]
  G --> H["publish prerelease: bundle, bridge-manifest.json, SHA256SUMS"]
  H --> I["provenance job: SLSA provenance for the release's files"]
```

**Recorded wrinkle:** `at_client_web` then does two jobs, and its name says "web" while
also serving Node. Now that the JS surface exposes the collection API via `BridgeCollection`
and `JsCollectionsAdapter` ([§5.5](#55-the-dart-side-collections-adapter)), splitting is
still straightforward — the facade is self-contained under `lib/src/js/`.

---

## 5. The TypeScript surface

**Revised 2026-08-18 — D-9 amended, D-10 and D-11 added.** The flat key/value plane
(§5.2 as originally written: `put`/`get`/`delete`/`exists`/`getKeys`/`getMeta`/`putMeta`)
is **removed**, not deprecated in place. `AtCollection<T>`
(`packages/at_client/lib/src/collections/collections.dart`, 5,306 lines, exported clean at
`at_client.dart:28`) is the **sole** JS/TS data plane. The older `at_collection/` tree
(`AtCollectionModel`, `AtJsonCollectionModel`, factories) was removed in at_client 4.0
in favour of it, and was never bound — see [§9](#9-deliberately-excluded).

> **Status.** §5.2 to §5.5 describe the full design. The alpha is to ship the subset in
> [§5a](#5a-the-npm-api-alpha); where they differ, §5a is what the package does.

### 5.0 Binding rule: every protocol operation returns a `Promise`

**No synchronous escape hatch may ship, for any operation that could later touch storage or
the network.** No `getSync`, no synchronous getter that reads data.

```ts
// NEVER
const value = client.getSync('key.atsign');

// ALWAYS
const value = await client.get('key.atsign');
```

**Why this is a rule and not a style preference.** The first browser release is remote-only
with an in-memory cache ([`decisions.md`](decisions.md) D-17), and Dart runs on the main
thread (D-19). Some operations *could* therefore return synchronously today. If any of them
does, the V2 storage upgrade — SQLite, possibly in a Worker, both asynchronous — becomes a
**breaking change to a published npm surface** for every consumer that adopted the
synchronous form.

Holding the surface async from day one makes V2 a purely internal refactor that the host
page never observes. It costs nothing now and cannot be retrofitted later.

Recorded as D-20.

---

### 5.1 Why no raw key plane is exposed at all

The original §5.1 argued `AtKey`/`AtValue` never materialise because `AtKey` has no JSON
codec and `fromString()` is lossy on metadata. That argument still holds, but it is no
longer the operative one: **there is no raw key plane on either side of the boundary to
materialise them into.** Collections are JSON end-to-end — `CItem<T>` persists as
`jsonEncode({'type': tag, 'obj': payload})` — so a JS consumer never constructs or parses
a wire-format key string at all. Every key, in the wire sense, is an implementation detail
inside `AtCollection`.

### 5.2 The two gears, and why the Dart side must be typed

The JS and Dart gears mesh at exactly one point: the wire `typeTag`, a plain `String`.
Everything else that would make an instantiation "typed" in the Dart sense — the generic
`T`, the `fromJson` closure, `PathField.extract` — is a Dart-only mechanism with no JS
counterpart.

**Read compatibility is unconditional.** `_rehydrate` (`collections.dart:3033-3062`) looks
up the factory by the tag stored *on the envelope*, not by the collection's Dart `T`. An
unregistered tag logs one warning and falls back to a raw cast — it does not throw. So a
JS collection reading data written by a typed Dart peer degrades gracefully to a plain
object, and `CItem.type` (`:4726`) surfaces the tag as a discriminator.

**Write compatibility is wired via `writeTypeTag`.** Previously `_resolveType` (`:2960-2965`) stamped the write tag from `obj.runtimeType` — a reified Dart `Type` with no JS equivalent — leaving every JS-written record stamped `type: 'n/a'`.

| Route | Mechanism |
| --- | --- |
| **A — upstream `writeTypeTag`** (shipped) | An additive, non-breaking override on `AtCollection` that lets a caller supply the write-side tag directly, bypassing the `Type`-keyed lookup. |
| **B — carrier-class shim** (fallback) | The facade pre-declares N Dart wrapper classes, each holding a `Map` with `toJson()`, and binds a declared tag to each via `registerFactory`. Verified mechanically viable: `CItem.toJson()` (`:4803-4816`) emits `{'type', 'obj'}` and the caller `jsonEncode`s it (`:1088`), which invokes `toJson()` on a non-primitive payload. Bounded by a fixed ceiling of concurrent tags per isolate. |

**Status, 2026-11-14.** Route A is implemented upstream in at_client 4.1.0 (unreleased):
`AtClient.collection` and `AtCollection.subCollection` take an optional
`writeTypeTag`, and `_resolveType` falls back to it before `n/a` when no factory is
registered for the item's type. The same change adds a per-client reopen check: a
namespace reopened on the same client so that a new item would be stamped with another
tag throws `ArgumentError`. The Dart-side adapter
(§5.5) passes `type` straight through as `writeTypeTag`, so records it writes carry the
declared tag (T6.9). JS consumers get this once the `@JSExport` facade exposes the
adapter; until then the gap above holds for them.

**Status, 2026-11-24.** The §5.5 adapter passes `writeTypeTag` and `BridgeCollection`
exposes the adapter to JS, so JS writes carry the declared tag.

**Status, 2026-12-09.** at_client 4.4.0 owns the bound on a written item type tag: it
refuses a `typeTag` or `writeTypeTag` over 128 characters or holding a CR, LF, U+2028 or
U+2029, with an `ArgumentError` when the collection is built. The bridge does not repeat
that bound: it checks only that `type` is a non-empty string and passes it through,
rejecting `invalid_argument` naming `type` for a non-string or blank one. The adapter
words at_client's `ArgumentError` naming `writeTypeTag` as the type-bound message and one
naming `typeTag` (the reopen refusal) as "collection is already open with a different
type".

### 5.3 The surface

Facade method names below are the ergonomic (Layer B) names, not upstream's — see the
mapping table in §5.4. `defineCollection`/`collection` auto-qualifies the namespace against
the client's configured namespace and defaults `expiration`; neither is required upstream
behaviour (`at_client_spec.dart:692-699`, `:735-742`), both are facade decisions.

```ts
const at = await AtClient.create({
  atSign: '@alice',
  namespace: 'wavi',
  keys: atKeysJson,            // bytes/JSON — never a file path
  rootDomain: 'root.atsign.org:64',
  storage?: KeyStore,          // TS-supplied backend; required on Node (§7)
});

// the sole data plane
const todos = await at.collection<Todo>('todos', {
  type: 'Todo',                // the wire typeTag — mandatory (TS erases T); at_client bounds it to 128 chars, no line break
  expiration: 7 * 24 * 3600_000,  // ms; defaulted if omitted
  eventSource: 'data',         // 'data' | 'notifs' | 'both', default 'data'
});

const item = await todos.create({ title: 'ship wasm' }, { sharedWith: ['@bob'] });
item.id; item.owner; item.type; item.data; item.sharedWith;     // never `item.obj`

await todos.update(item.id, { title: 'ship wasm', done: true });
await todos.share(item.id, ['@bob', '@carol']);
await todos.remove(item.id, { cascade: true });

const overdue = await todos.where('done', '==', false)
  .orderByPath('due')            // facade invention — no upstream path-based ordering
  .limit(20)
  .get();

const off = todos.watch(e => { /* discriminated union on e.type; default branch
                                    required — CEvent is not sealed upstream */ });

// notification (not a collection concern)
await at.notify('@bob:note.wavi@alice', 'hi');
await at.notificationStatus(id);

// sync — collections read a LOCAL synced store; without this the surface is silently stale
await at.waitUntilCaughtUp();
await at.isInSync();

// lifecycle
await at.close();
```

**Four ergonomic fixes, all facade-side, benchmarked against Firestore/supabase-js/stripe-node
— none require an upstream change:**

| # | Leak if left as a literal transliteration | Fix shown above |
| --- | --- | --- |
| 1 | `item.obj.title` — the Dart envelope escaping into JS | renamed to `item.data` |
| 2 | `wherePath({path:['obj','done'], op:'eq', value:false})` — the AST spelled out longhand, re-leaking `obj` | `.where('done', '==', false)` — facade builds the AST |
| 3 | `defaultExpiration` required, with no hint what to pass | defaulted; override via `expiration` |
| 4 | fully-qualified reversed namespace (`'todos.myapp.wavi'`) when the client already knows the app namespace | auto-qualified; raw form still accepted as an override |

**Two caveats that no amount of facade polish removes, and must ship in the same
paragraph as the code above, not buried in §10:**

- **Queries run client-side over the local synced store.** Server-side filtering is
  architecturally impossible under end-to-end encryption — the server never sees
  plaintext to filter on — and upstream's own design assessment states it is not on the
  roadmap. A consumer arriving from a server-filtered SDK (Firestore, supabase) will
  expect pagination and remote filtering; on a large collection this is a memory and
  latency cliff, not a missing convenience method.
- **No `dispose()` exists upstream** (`collections.dart:439`/`:447`; the
  `availableEvents` scheduler runs for the collection's lifetime, `:2786-2788`). The
  facade relies on `AtClient.collection`'s `(namespace, eventSource)` cache
  (`at_client_impl.dart:256`) rather than constructing per JS object, which bounds but
  does not eliminate the leak — an SPA that changes routes still accumulates
  subscriptions per distinct collection it has ever opened.

### 5.4 Mapping table — Dart to JS/TS

| Dart | JS/TS | Note |
| --- | --- | --- |
| `AtCollection<T>` | `Collection<T>` handle from `at.collection()` | one instantiation per declared `(name, type)`; `T` is TS-side only |
| `CItem<T>` | `{ id, owner, type, data, sharedWith, createdAt, expiresAt, availableAt }` | `type` is the wire tag; `data` replaces `obj` (§5.3's fixes) |
| `CItem.ancestors` → `List<({Atsign owner, String id})>` | `{owner, id}[]` | Dart record — no natural JS shape, flattened |
| `Duration defaultExpiration` (positional, required upstream) | `expiration?: number` (ms), defaulted by the facade | positional-required upstream; optional in the facade |
| `EventSource` | `'data' \| 'notifs' \| 'both'` | default `'data'` in the facade (upstream defaults `'both'`, which double-fires) |
| `CEvent` + 7 subclasses (`CItemUpdated`, `CItemDeleted`, `CItemAvailable`, `CItemExpiringSoon`, `CSubItemUpdated`, `CSubItemDeleted`, `CReadReceipt`) | discriminated union on `type` | **not sealed upstream** — the encoder and every consumer switch need a default branch |
| `Atsign` (`extension type Atsign._(String)`, erased at runtime) | `string` | `toAtsign()` normalises (lowercase, prepend `@`, strip right-side dots) and validates — route through Dart, never replicate in JS |
| `Predicate` AST (`PathField`, `CmpPredicate`, `AndPredicate`, `OrPredicate`, `NotPredicate`) | `.where(path, op, value)` chain | not serializable upstream (private `CmpPredicate._`, closure `PathField.extract`) — the facade builds the AST from primitives, JS never sees it |
| `PredicateOp` (13 members; `like`/`inSet`/`between`/`contains`/`startsWith` throw `UnimplementedError`) | 8 working ops only | the 5 reserved ops must never appear as functional in the `.d.ts` — see [§9](#9-deliberately-excluded) |
| `CollectionOpException` / `OpResult` / `OpSuccess` / `OpFailure` | folded into the `AtError` throw model | [§6](#6-error-mapping) rules throw; a second result-union model must not leak onto the boundary |
| `subCollection` / `getDescendant` | in scope, same declared-tag mechanism as the root | verify the `fromJson`/`typeTag` XOR check behaves identically to `AtClient.collection`'s (measured only for the root) |
| `watchWithTree` / `SubSpec` | **excluded** | `SubSpec` has no exported opener (`collections_test_hooks.dart:168`, `@visibleForTesting`, not in the barrel) — blocked on an upstream export, not a design choice |

### 5.5 The Dart-side collections adapter

`packages/at_client_web/lib/src/collections/js_collections_adapter.dart` is the layer the
JS bridge calls. No library directly under `lib/` exports it. It is plain Dart with no
interop imports, so it runs under `dart test` on the VM, and `web/at_client_web_entry.dart`
reaches every operation so both dart2js and dart2wasm compile it.

It **translates**, across a typed seam: it takes `ItemAddress`
(`({String id, Atsign owner})`), `WhereClause`
(`({String path, PredicateOp op, Object? value})`) and `Atsign` values, calls
`AtCollection`, and returns `CItem<Map<String, dynamic>>`, `ItemListing`
(`({items, unreadable})`) or `CEvent`s, rejecting with a `JsCollectionsError`. What it
adds is per-item write ordering (`ItemLocks`, one lock map shared by every adapter of a
session, so a write to one `(namespace, id, owner)` runs after the writes before it) and
the checks a write needs (owner, closed state, the type tag on `update`, and
unreadable-record handling). It builds no JS object shapes or messages: the bridge
(`lib/src/js/bridge.dart`) turns those typed values into the JS objects and error codes
callers see. In particular it does **not** do the facade conveniences in §5.3:
namespace auto-qualification, defaulting `expiration` or `eventSource`, `orderByPath` and
`limit`, a type filter, or a `(name, type)` registry. Where §5.3 shows them, that layer
does not exist yet.

| Operation | `AtCollection` call | Rule |
| --- | --- | --- |
| `open(client, namespace, type, expirationMs, eventSource?)` | `AtClient.collection(namespace, Duration(ms), eventSource, writeTypeTag: type)` | namespace verbatim; an omitted `eventSource` leaves upstream's default; a non-string or blank `type` is `invalid_argument` naming `type`, raised by the bridge before the adapter runs. These are `COLLECTION_INVALID_ARGUMENT`: the `type` `binary` (at_client's tag for byte items, which no JS value is), a `type` past at_client's 128-character, no-line-break bound (the type message; at_client owns that bound), a non-positive `expirationMs`, and a reopen of an open collection with another `type` or `expirationMs` than it was opened with |
| `create(data, {id, sharedWith})` | `create` | a given `id` must match the item-id rule below; a given `id` is looked up first, and a lookup that fails, at the atServer or in local storage, rejects `COLLECTION_FAILED` and writes nothing |
| `get({id, owner})` | `getOrNull(id, owner)` | items are addressed by id **and** owner; null when absent; an unreadable item rejects `COLLECTION_ITEM_UNREADABLE` |
| `list()` | `getItemsAsStream()` with a per-item error handler | resolves `{items, unreadable}` (below); upstream order; never re-sorted |
| `query([{path, op, value}])` | `getItemsAsStream()` with a per-item error handler, then each clause's `Predicate` applied to the readable items | clauses AND together; resolves `{items, unreadable}`; upstream order |
| `update({id, owner}, data)` | re-read `get`, then `update(draft, unshareWithOthers: false)` | the draft keeps the re-read `sharedWith`, `expiresAt`, `availableAt` |
| `share({id, owner}, atSigns)` | re-read `get`, then `updateSharedWith(item, reread ∪ atSigns, unshareWithOthers: false)` | add-only; never `update` with a stale `sharedWith` |
| `remove({id, owner}, {cascade})` | re-read `get`, then `delete`; an own item that cannot be read is kept and rejects `COLLECTION_ITEM_UNREADABLE` (a stored value that cannot be decoded, a read the atServer refuses), and a read that fails in transit rejects `COLLECTION_FAILED` | an unreadable item of another atSign rejects `COLLECTION_ITEM_NOT_OWNER` |
| `watch(onEvent, {onError}) → cancel` | `watch().listen` | callbacks (D-9); `cancel()` returns a Future that completes once the subscription is cancelled |

**Item ids.** AtCollection checks every id. It folds the id to lower case, and the call
rejects with `COLLECTION_INVALID_ARGUMENT` before any write when the id is empty or contains
`.`, `:`, `@`, whitespace or a control character. `create` and `update` also refuse an id
starting with `_`, and a new item's id must match `^[a-z0-9][a-z0-9_-]{0,63}$`. When
`create` is given no id, `AtCollection` generates one.

**Item data.** `data` for `create` and `update` must be a plain object (no arrays or non-plain built-in objects such as `Date`, `Map`, `Set`, `RegExp`, or typed arrays), at most 64 levels deep and free of cycles; otherwise the call rejects with code `invalid_argument`, naming `data`. Arrays nested inside `data` are valid. Optional object parameters such as `opts` also require plain objects, and bridge reads inspect own properties only. `CItem` data returned to JS nests at most 64 levels, the data object being the first. An item nested deeper (another client can write one) is reported as unreadable with `COLLECTION_ITEM_TOO_DEEP`: `list` and `query` add an `unreadable` entry and return every other item; `get` and `share` of it reject with that code (carrying `id` and `owner`), and `share` writes nothing; `update` replaces its data and resolves; `remove` deletes it and resolves.

**List and query results.** `list()` and `query()` resolve to
`{items, unreadable}`. `items` holds every readable item, in upstream order.
`unreadable` holds one `{id, owner, code}` per record this device cannot read, where `code`
is `COLLECTION_ITEM_UNREADABLE` or `COLLECTION_ITEM_TOO_DEEP`; an unreadable record does not fail the call. A record whose key
names no Atsign is left out of both, and a warning names its key. `get()` of an unreadable item
still rejects with `COLLECTION_ITEM_UNREADABLE`, and `get()` of an over-deep item rejects with `COLLECTION_ITEM_TOO_DEEP`. A read that fails in transit, as a timeout or an unreachable atServer does, rejects the call with `COLLECTION_FAILED` and is not reported as unreadable.

**Concurrency and limits.**

- Concurrent `update`, `share`, `remove`, and explicit-`id` `create` calls on the same
  `(namespace, id, owner)` run sequentially, across every collection handle the session opens
  (they share one lock map), so overlapping local writes do not overwrite one another. Across separate devices or clients, last-writer-wins with a
  pre-write re-read applies.
- Opening a collection whose `eventSource` is `'notifs'` or `'both'` (default) starts
  notification listening on the session's `notificationService`.
- Closing the session cancels active collection watches and rejects subsequent collection
  calls or `watch` registrations with `closed`. A call whose arguments the bridge refuses is
  answered with that refusal, also on a closed session; the `closed` error is reported for a
  call that reaches the session.

A write to an item whose owner is not the client's atSign rejects with `COLLECTION_ITEM_NOT_OWNER` before
any `AtCollection` call.

A `where` path is dotted (`'meta.prio'`) and reads `['obj', ...segments]`; a missing step
reads as null. `==`/`!=` map to `eq`/`neq`, `isNull`/`isNotNull` to the nullable field, and
`<`/`<=`/`>`/`>=` to `isNotNull.and(lt|lte|gt|gte)` with a number or string value. The five
reserved `PredicateOp`s are not accepted.

The adapter yields at_client's `CEvent` subclasses: `CItemUpdated`, `CItemDeleted`
(`wasExpired`), `CItemAvailable` (`availableAt`), `CItemExpiringSoon` (`expiresAt`,
`leadTime`), `CReadReceipt` (`from`, `readAt`), `CSubItemUpdated`/`CSubItemDeleted`
(`ancestry`), and any other subclass it does not know. The bridge maps each to
`{type, id, owner, ...}`, with `type` one of `updated`, `deleted` (`wasExpired`),
`available` (`availableAt`), `expiringSoon` (`expiresAt`, `leadTimeMs`), `readReceipt`
(`from`, `readAt`), `subItemUpdated`/`subItemDeleted` (`ancestry`), and `unknown` for a
subtype the bridge does not know (T6.8). Neither the adapter nor the bridge reads an item
for an event, so an unreadable item's event still arrives with its id and owner. The `id`,
`owner` and `from` of an event, and the `id`, `subName` and `owner` of each ancestry
entry, are peer-chosen: each arrives on one line, at most the 128-character message
bound long (an ancestry entry without an owner keeps a `null` owner). Times are
milliseconds since the epoch.

---

## 5a. The npm API (alpha)

Planned first release: `@atsign/at_client_web@0.1.0-alpha.1`, dist-tag `alpha`, in
[atsign-foundation/at_js](https://github.com/atsign-foundation/at_js) (`packages/at_client_web`).
Browser only.

```ts
// a keys-file session
const client = await AtClient.create({
  atSign: '@alice',
  namespace: 'wavi',      // required; the one grant name
  keys: atKeys,           // .atKeys JSON, string or parsed object
  rootDomain: 'root.example.org:9002',  // optional, passed through unchanged
});

// a passkey session; keys is not read
const client = await AtClient.create({
  atSign: '@alice',
  namespace: 'wavi',      // required; the one grant name
  passkey: true,
  rpId: 'example.org',    // required with passkey: the relying party id
  rpName: 'Wavi',         // required with passkey: its display name
  rootDomain: 'root.example.org:9002',  // optional, passed through unchanged
});
```

**Create options.** `create` takes `atSign` and `namespace` in both forms, `keys` for a
keys-file session, and `passkey: true` with `rpId` and `rpName` (both non-empty strings) for
a passkey session. A missing or mistyped option, a `passkey` that is not a boolean, or an
empty `rpId` or `rpName`, rejects with `invalid_argument` naming the option and never its
value.

| Area | In the alpha |
| --- | --- |
| Session | `create` opens a keys-file session (`portalSession`) or, with `passkey: true`, a passkey session (`passkeyLogin`); `close` stops the client and every subscription, with no time bound of its own beyond the client's `stop()`, and a close whose stop failed is final: every later `close` rejects with that same failure; an open uses the network default (30 s) as the budget of its first connect and its authentication when the client is opened, and a passkey sign-in authenticates once before the client is opened, under the per-operation timeouts; JS `create` takes no option to change the budget, while a Dart `portalSession` caller can set a preference `networkTimeout` instead, capped at 60 s, which also becomes the process-wide default for later opens; secure context required |
| Collections | `collection<T>(name, { type, eventSource, expiration })` returns `Collection<T>` with `create`, `get`, `list`, `query`, `update`, `share`, `remove`, `watch`. `query` takes a `{ path, op, value }[]`; there is no fluent builder, `orderByPath` or `limit` |
| `watch` | `AsyncIterable<JsEvent<T>>`; `updated` carries `type`, `id`, `owner` only; an unrecognised kind arrives as `unknown`; a stream error rejects one `next()` and the stream continues (`overflow` if buffered events exceed the queue limit) |
| Notifications | `notify`, `subscribe(regex?)` returns an `AsyncIterable<AtNotification>`; each notification carries `id`, `from`, `key`, `value`, `epochMillis`, `operation` and `keyParts` (`name`, `namespace`, `sharedWith`, `sharedBy`, `isPublic`, `isCached`: the key parsed once, `name` and `namespace` in lower case, `sharedBy` the canonical owner, an absent `namespace` or `sharedWith` `null`); a notification whose key holds a whitespace, control or bidirectional formatting character, or is over 248 characters (255 with a `cached:` prefix), is dropped; a stream error rejects one `next()` (`overflow` if buffered events exceed the queue limit); a delivered send's echo is dropped, including one that arrives before the send reports its id (an undelivered send's id is forgotten, so its late echo is delivered) |
| Pairing | `otp`, `pendingEnrollments`, `approve`, `deny`, only on a session whose enrollment holds `__manage` rw |
| Status | `status` and `onStatus(cb) => off` |
| Session atSign | `atSign()` returns the session's atSign in `@name` form, lower case and without dots, whatever spelling `create` was given; a read, it answers on a closed session too |
| Notify key | `notify(key, value)` takes the atKey as text, for example `@bob:note.wavi@alice`: the recipient, the key with its namespace, and the owner. The session parses it once with `AtKey.fromString` and checks it with `AtKeyValidators`; the text carries its own namespace, so the session's is not applied. `public:`, `cached:public:` and `cached:` text rejects with `bad_key`, as does a recipient not written with `@`, text the parsers refuse or a key that is not a string. A failed `notify` rejects `notify_failed`, `offline` or `timeout` |
| Not in the alpha | `storage`, `waitUntilCaughtUp`, `isInSync`, `notificationStatus`, `retry`, onboarding and enrollment of new browsers |

**Status shape.** `ConnectionStatus` is one of `'connecting'`, `'connected'`,
`'waiting:network'`, `'waiting:server'`, `'waiting:auth'`. `status` is the latest state;
`onStatus` reports each change and returns the function that stops it. The state is
classified when the connection changes; a browser online/offline event re-classifies the
current connection state, and a status is emitted only when it changes.
The client reconnects by itself and exposes no retry.

**Errors.** Every call rejects with an `AtError` carrying `code`; collection failures add
`id`, `owner`, `kind` and `failures` when known. Codes are the session codes of
[§6.2](#62-session-error-codes-alpha) plus the `COLLECTION_*` codes of §6.1.

**Keys.** The plaintext `.atKeys` JSON, or the flat shape `AtKeys.fromJson` accepts, opens a
session. Documents whose key fields are self-encrypted are not decrypted in the browser.
With `passkey: true`, `create` opens the passkey the browser holds for the atSign instead,
and `keys` is not read. On the keys path, `create` parses the document into one in-memory
`AtKeys` copy, in plaintext, and the bridge session owns it through the client's key store
(`SessionKeysIo`) for the life of the session. The key store takes no writes, so no copy
goes to IndexedDB or any other storage. `close` stops the client but does not clear or zero
the copy: it stays in memory until nothing references the closed session and the page
reclaims it. The caller's own string or object is the caller's to discard; the bridge reads it
once and does not zero it.

**Lost notifications.** A notification sent while the tab is closed or reloading is never
delivered to it.

---

## 6. Error mapping

**Mandatory, not optional.**

A Dart exception crossing a converted `Future` produces a rejection whose message is:

```
Dart exception thrown from converted Future. Use the properties 'error' to fetch
the boxed error and 'stack' to recover the stack trace.
```

The real exception is reachable only as a `JSBoxedDartObject` on `e.error` — opaque to
JavaScript, unboxable only by Dart in the same runtime. The Dart API docs carry a
maintainer TODO acknowledging this is *"pretty much useless to the user."*

Against at_commons' exception hierarchy (`packages/at_commons/lib/src/exception/`, ~50
classes), the facade must catch on the Dart side and rethrow a JS-shaped error:

```ts
class AtError extends Error {
  readonly code: string;      // stable; collection codes are listed in §6.1
  readonly kind: string;      // e.g. 'AtKeyNotFoundException'
  readonly retriable: boolean;
}
```

Codes must be stable across releases — they are the only thing a TypeScript consumer can
branch on. Never surface the boxed handle.

In the alpha, a rejection is a plain object `{code, message}`; a collection failure adds `id`,
`owner`, `kind` and `failures` where it has them. `retriable` is part of the full design above,
not the alpha.

**Collections introduce a second result shape upstream, and it folds into this one.**
`AtCollection`'s batch write paths (`delete(cascade: true)`, sub-collection sweeps) can
partially fail, and upstream represents that as `CollectionOpException` carrying a
`List<OpResult>` of `OpSuccess`/`OpFailure` values (`collections.dart:5010-5052`) rather
than throwing a single exception. **This must not become a second error-handling model on
the boundary.** The facade catches `CollectionOpException`, and rethrows a single
`AtError` whose `code` identifies it as a partial-failure case and whose `cause` (or an
equivalent structured field) carries the mapped `OpFailure.reason` entries. A JS consumer
sees one `AtError` shape regardless of whether the underlying failure was a single
exception or a batch of `OpFailure`s — never a tuple, never a second thrown type.

### 6.1 Collection error codes

Every collections adapter operation (§5.5) returns a Future that rejects with one
`JsCollectionsError` (Dart, `exceptions.dart`), or with at_client's `StoppedException` from a
call in flight when the client stops (the bridge maps it to `closed`). `JsCollectionsError` carries no error code. Its fields are
`kind` (a `CollectionFailure`), `message`, `id?`, `owner?`, `causeType?`, `failures`, and the
detail fields `refusal?`, `subject?`, `collectionOwner?`, `foundType?` and `expectedType?`. The
bridge (`error_codes.dart`) chooses the code from `kind` and turns the exception into an `AtError`
with that `COLLECTION_*` code. `id` and `owner` name the item when known. `causeType` names the
underlying error from a fixed set (`AtKeyNotFoundException`, `InvalidAtSignException`,
`CItemReadException`, `CollectionOpException` (a partial failure), `AtClientException`,
`AtException`, `StateError`, `ArgumentError`, `TimeoutException`, `FormatException`), or is
`Unknown`; it is never read from the runtime
type, which dart2js minifies. `failures` lists one `{op, recipient, kind}` per failed key-level
write of a partial failure. A watch reports stream errors to `onError` in the
same shape. The codes are a registry of their own, not the at_commons `AT00xx` codes: those
name the atServer and client failures of key operations, and none of them says "the item is
owned by another atSign" or "some of the key writes landed". Codes that describe one item are
`COLLECTION_ITEM_*`; the rest are `COLLECTION_*`. `COLLECTION_NOT_FOUND` would read as a missing
collection, which is why the item codes carry `ITEM`. On the Dart side `JsCollectionsError` is an `AtException`, so callers that catch
`AtException` also catch it; the JS shape is unchanged.

| Code | Raised for | Upstream source |
| --- | --- | --- |
| `COLLECTION_INVALID_ARGUMENT` | unknown `eventSource` or operator, non-positive `expirationMs`, a type at_client refuses past its bound (over 128 characters or holding a CR, LF, U+2028 or U+2029; the type message), the `type` `binary`, a reopen of an open collection with another `type` (the reopen message) or another `expirationMs`, a blank path segment, an ordering operator without a number or string value, an `==` or `!=` whose value is an object or an array, an invalid recipient atSign, an invalid collection `name`, or an item id AtCollection refuses | `JsCollectionsError` of kind `invalidArgument`, raised by the bridge (an unknown operator, an invalid recipient atSign) or the adapter (the rest) (malformed JS shapes such as non-object `data`, non-array `where`/`atSigns`, non-integer `expiration`, or non-plain `opts`, a blank `type`, a `where` comparison clause whose `value` is missing or `undefined`, and an invalid `address.owner`, reject at the bridge boundary as `invalid_argument` naming the parameter) |
| `COLLECTION_ITEM_NOT_FOUND` | no item at `{id, owner}` for update, share or remove | `AtKeyNotFoundException`; `StateError` from `update`/`updateSharedWith` |
| `COLLECTION_ITEM_NOT_OWNER` | update, share or remove of an item another atSign owns | adapter check, mirroring upstream's `ArgumentError` |
| `COLLECTION_ITEM_ALREADY_EXISTS` | create with an id that exists | `StateError` from `create` with an id |
| `COLLECTION_ITEM_HAS_SUB_ITEMS` | remove without cascade of an item with self-owned sub-items | `StateError` from `delete` |
| `COLLECTION_ITEM_UNREADABLE` | a record this device cannot decode, or a read the atServer refuses: rejects `get` and arrives on the watch stream; `list` and `query` report it as an `unreadable` entry instead of failing, or leave it out with a warning naming its key when the key names no Atsign | `CItemReadException`. The message names the id and, when the key names one, the owner, not the cause |
| `COLLECTION_ITEM_TOO_DEEP` | an item whose data nests deeper than 64 levels: rejects `get` and `share` of it (`share` writes nothing); `update` replaces its data and `remove` deletes it, both resolving; `list` and `query` report it as an `unreadable` entry with this code instead of failing | The message names no data; id and owner are set where known |
| `COLLECTION_ITEM_WRONG_TYPE` | update of an item whose stored type tag is another type's. An untagged (`n/a`) item is adopted. Share and remove work on an item of any type | adapter check on the item as just re-read |
| `COLLECTION_TYPE_MISMATCH` | an ordering where-clause (`<`, `<=`, `>`, `>=`) meets a value of another type at its path (for example `<` between a number and a string) | `TypeError` (VM, dart2wasm) or `ArgumentError` from `compareTo` (dart2js) during the query |
| `COLLECTION_PARTIAL_FAILURE` | some key-level writes failed; `failures` holds `{op, recipient, kind}` for each | `CollectionOpException` |
| `COLLECTION_FAILED` | anything else, including a read, or the existence check of a `create` with an id, at the atServer or in local storage, that fails; `kind` names it | |

Schema errors get a `COLLECTION_*` code from §6.1 when the persisted collection record and its schema validation
land. Until then no adapter operation validates data against a schema.

### 6.2 Session error codes (alpha)

`errorCodeOf` (`error_codes.dart`) maps every error the bridge rejects with to one code. A
`COLLECTION_*` code comes from `JsCollectionsError` (§6.1); the other codes are:

| Code | Raised when |
|---|---|
| `pkam_refused` | `AtOpenRefusedException`, `AtCredentialRefusedException`, `PkamRefusedException`, `UnAuthenticatedException`, an `AtLookUpException` whose error code is `AT0401` (a lookup reply that refuses authentication; every other lookup code stays `internal`) or a `PasskeyLostException` whose cause is a `PkamRefusedException`: the atServer refuses the open or the credential (a revoked or unauthenticated credential, an unapproved or expired enrollment), or there is no atServer for the atSign |
| `offline` | `PortalSessionOfflineException`: the open did not come online and was not classed as a refusal; or `NotifyFailedException` on `notify`: the atServer could not be reached |
| `timeout` | `NotifyFailedException` on `notify`, with no outcome in time: the atServer or the atDirectory did not answer, or the notification was still queued when the wait ended; `SetupLockTimeoutException` (the setup lock was not granted) |
| `storage_failed` | `IndexedDbException` (the message names the browser error, such as `QuotaExceededError`, cut to one line within the 128-character message bound, and never a value) or `AtServerAtKeysWriteException`: IndexedDB or keystore failure |
| `already_open` | `AlreadyOpenSessionError` (a second `create` for an atSign as an enrollment that already has a live client in this process; another enrollment of the atSign opens beside it) or `AtStorageInUseException` (a store another client holds open): nothing was opened |
| `onboarding_incomplete` | `AtEnrollmentPendingException`: the keys hold only a pending enrollment, with no credential to authenticate with; `PasskeyOnboardingIncompleteException` or `MissingAtKeysDocumentException`: the passkey onboarding has to be finished by logging in with the passkey |
| `enrollment_conveyance_failed` | `EnrollmentConveyanceException`: the server-side `enroll:approve` succeeded and the enrollment is live on the atServer, but key conveyance failed |
| `enrollment_denied` | `AtEnrollmentException` or `AtInvalidEnrollmentException`: `approve` or `deny` names an enrollment id that is not pending, the atServer refuses the verb, or the enrolment failed locally (an approval that landed and then lost its record, a missing key package, remaining approved enrollments). The code means the enrolment did not complete, not only that the atServer said no |
| `enrollment_in_flight` | `EnrollmentInFlightException`: `approve` or `deny` names an enrollment id that already has a decision in flight; nothing is sent for the second call |
| `closed` | `SessionClosedException`, or at_client's `StoppedException` from a call already in flight when the session closed: a call on a session or its collection after `close`; the message is `the session is closed` |
| `invalid_argument` | `InvalidArgumentException`: a caller mistake, such as a malformed argument shape, an invalid namespace or regex, an invalid `address.owner`, a non-string or blank collection `type`, a `where` comparison clause (`==`, `!=`, `<`, `<=`, `>`, `>=`) whose `value` is missing or `undefined` (naming `value`; a `value` that is neither a number nor a string for an ordering operator is `COLLECTION_INVALID_ARGUMENT`), or a missing or mistyped `create` option such as `passkey`, `rpId` or `rpName`; the message names the parameter and never its value, at most 128 characters on one line |
| `unsupported` | `UnsupportedKeyMaterialException` (keys with ML-DSA-65 signing or namespace key material); `ManageAccessRequiredException` (a pairing call on a session without `__manage`); `UnsupportedOperationException` (`create` on a page that is not a secure context); `PrfUnavailableException` (this browser or authenticator has no passkey PRF); `UnsupportedPasskeyRecordException`; or an `UnsupportedError`, mapped by its type alone: its text is never read or shown, and the message is always `the operation is not supported here` (the passkey setup lock raises one on a browser without `navigator.locks`) |
| `bad_key` | `InvalidKeyException` (a key cannot do what was asked, such as notify key text with `public:`, `cached:`, no recipient or one not written with `@`, a mismatched owner, or text the parsers refuse, or `keys` text that is not JSON or not a JSON object), `AtNoCredentialException` (the message is `keys hold no usable credential`) or another `AtKeysUnusableException` (the keys cannot be used), `AtKeys*` validation, parse, format, source or overwrite failures, an atKey/signing/encryption failure, a passkey that cannot be used (`PasskeyRecordAuthenticationException`, `PublicKeyMismatchException`, `PasskeyCeremonyException`), `AtAuthenticationException` or `InvalidAtSignException` |
| `notify_failed` | `NotifyFailedException` on `notify`: sending the notification failed; no at_client text reaches JS |
| `internal` | any other error, including a `PasskeyLostException` whose cause is not a `PkamRefusedException` (a cancelled prompt, no enrollment pointer, a corrupt pointer), or `overflow` from the npm wrapper's bounded stream queues; the message is the fixed text `internal error` |

When `create()` gets several bad inputs, the first error reported follows this order: type checks and key decoding, then options validation. For a passkey session `rpId` and `rpName` take the place of `keys` in that order.

---

## 7. TypeScript-supplied implementations, and Node

Because JavaScript objects can satisfy Dart interfaces
([§1.5](#15-javascript-can-implement-a-dart-interface)), the facade accepts
implementations from the consumer:

```ts
interface KeyStore {
  read(key: string): Promise<string | null>;
  write(key: string, value: string): Promise<void>;
  remove(key: string): Promise<void>;
  keys(): Promise<string[]>;
}
```

The browser default is supplied Dart-side by `at_client_web`. **Node has no `indexedDB`
and no `localStorage`**, so a Node consumer supplies its own — filesystem-backed, in a
dozen lines of TypeScript — and no Dart `at_client_node` package is needed.

What Node 24 *does* provide, and therefore needs no substitute: `WebSocket`,
`crypto.subtle`, `fetch`, `navigator`.

### The Node loader shim

Node defines neither `self` nor `MutationObserver`. dart2js schedules its microtasks off
those, so without them **every Promise silently never settles** — no error, no rejection,
no timeout. Just a hang.

```js
globalThis.self = globalThis;   // must run BEFORE the compiled bundle loads
```

This belongs in the npm package's loader and must never be the consumer's problem. It is
also precisely the silent-failure class this programme exists to remove, which is why
[`acceptance.md`](acceptance.md) T6 requires **timeout-bounded** assertions rather than a
bare `await`.

---

## 8. npm packaging

> **Corrected 2026-08-30 (D-23).** An earlier version of this section specified a
> hand-written `index.js` *and* a hand-written `index.d.ts`. That is two hand-maintained
> descriptions of one surface, and they will drift. **Author the wrapper once, in
> TypeScript; generate both outputs from it.**

The tree below describes the npm package `packages/at_client_web` in the
[at_js](https://github.com/atsign-foundation/at_js) repository, not this one: the Dart
bundle (`at_client.js`) is built here and shipped inside that package.

```
src/                  # hand-written — the only facade source
  shim.ts             # Node globals; MUST be imported before the engine (see below)
  index.ts            # imports the internal engine, wraps it in a real ES class,
                      #   enforces the Promise-only surface (§5.0), maps errors

dist/                 # GENERATED by tsc — never hand-edited, never reviewed for style
  index.js            # what a vanilla-JS consumer executes
  index.d.ts          # what gives TS consumers autocomplete
  index.js.map

at_client.js          # dart compile js output — internal engine, not a public entry point
at_client.js.map
package.json          # GENERATED by build tooling, not hand-committed — see below
```

**Why this and not hand-written JS:**

- **The behaviour and the types cannot misalign**, because they are emitted from the same
  file. Drift is not managed, it is impossible.
- **One bug surface.** Changing how the facade talks to the Dart engine is one edit.
- **Vanilla-JS consumers are unaffected.** They import `dist/index.js` and neither know nor
  care that it was authored in TypeScript — while their editor quietly reads the `.d.ts`
  and gives them autocomplete anyway.

The Dart-generated `at_client.js` stays **strictly internal**: it is not a documented entry
point, and `package.json`'s `exports` must not expose it.

⚠️ **One trap, created by this package's own Node shim.** §7 requires
`globalThis.self = globalThis` to run **before** the compiled Dart bundle loads. ES module
imports are hoisted and evaluated before the importing module's body, so the obvious
TypeScript is silently wrong:

```ts
// BROKEN — the import is evaluated first; every Promise then hangs, with no error
globalThis.self = globalThis;
import './at_client.js';
```

Put the assignment in its own module and import it first, since imports evaluate in order:

```ts
// index.ts
import './shim.js';        // side-effect module — sets globalThis.self
import './at_client.js';   // now safe
```

A dynamic `await import('./at_client.js')` after the assignment also works. **Whichever is
chosen, it needs a timeout-bounded test** — the failure mode is a silent hang, not an
error, which is exactly the class of bug this programme exists to remove.

Notes:

- **The exported object is installed on the global scope** by `main()`, and `index.js`
  re-exports from there. There is no official Dart mechanism for exporting a module
  surface — the Dart team states the "sharing" step is unsolved — so this convention is
  the supported path, and is what Sass does at scale.
- **Ship the source map.** dart2js output is minified; without `.js.map` a consumer
  stack trace is unreadable.
- **No bundler configuration is required**, which is the main practical dividend of
  [§2](#2-compile-target-dart2js). A dart2wasm build would need per-bundler `.wasm` asset
  handling, a CSP allowance, and an `application/wasm` MIME type from the host.
- **`package.json` should be generated, not hand-committed — corrected against verified
  dart-sass practice (2026-08-17).** dart-sass's root `package.json` holds only
  `devDependencies`; the published manifest is produced by build tooling
  (`pkg/sass-parser/package.json` uses `"exports": {"types": "./dist/types/index.d.ts",
  "default": "./dist/lib/index.js"}` — the same shape already shown above). Generating it
  removes a class of drift between the published `exports` map and the actual build
  output.
- **`index.js` restores what `@JSExport` cannot give you.** [§10](#10-risks) records that
  `@JSExport` exports **instance members only** — no constructor, no statics, no
  prototype chain, so `new`, `instanceof` and inheritance do not work on the raw compiled
  facade object. Rather than accept that in the public API, `index.js` wraps the raw
  export in a real ES class with a private constructor and a static async factory — the
  same internal-core / hand-authored-public-API split `automerge-wasm`/`automerge-js`
  uses:

  ```ts
  // index.d.ts
  export declare class AtClient {
    private constructor();                 // `new AtClient()` is a TS compile error
    static create(opts: AtClientOptions): Promise<AtClient>;
    collection<T>(name: string, opts: CollectionOptions): Promise<Collection<T>>;
    close(): Promise<void>;
  }
  ```

  ```js
  // index.js
  class AtClient {
    static async create(opts) { return new AtClient(await rawFacade.create(opts)); }
    collection(name, opts) { return this.#raw.collection(name, opts); }
    #raw;
  }
  ```

  This is where a `@JSExport`-produced object becomes a real, `instanceof`-checkable,
  autocomplete-friendly class — the compiled facade cannot do this on its own, and no
  amount of Layer B design (see the Layer A/B/C design note) fixes it, because the
  limitation is in `@JSExport` itself.
- **The `.d.ts` stays hand-written.** Sass keeps its `.d.ts` in a *separate repo*
  (`sass/sass` → `js-api-doc/index.d.ts`), framed explicitly as user-facing documentation
  rather than generated types. The Layer A/B/C design note §2.6 (re-costed 2026-08-18
  for Layer B's generics) recommends **drift detection** — a CI diff of generated-vs-committed
  — over full generation, for the same reason: a hand-authored `.d.ts` carries
  documentation value generated output loses. See [§11](#11-open-questions) JS-5.

---

## 8a. The deployment contract

**What the host must provide.** This section exists because the three browser concerns —
serving the build, storing keys, and integrating an identity provider — all meet here, and
no earlier document owned it.

### 8a.1 Hard requirements

| # | Requirement | Consequence if omitted |
| --- | --- | --- |
| 1 | **A secure context** — HTTPS, or `localhost` | `crypto.subtle` is **absent, not degraded**. The non-extractable key-wrapping key cannot be generated at all, so the browser key store fails outright |
| 2 | `script-src 'wasm-unsafe-eval'` | Required for **any** Dart web build. See 8a.2 — the "dart2js needs nothing" row above is wrong |
| 3 | `application/wasm` MIME on `.wasm` responses | Streaming instantiation fails |
| 4 | `worker-src blob:` | Needed if any part of the stack moves off the main thread |

**Requirement 1 is functional, not hygiene.** A spike served over plain http measures a
configuration that cannot ship: it would report the key-storage design as broken and every
accelerable crypto primitive as pure Dart. **Serve the host page over HTTPS or localhost
from the first commit.**

Absence of `crypto.subtle` must **fail loudly** and must never silently degrade to
plaintext storage.

### 8a.2 Why "dart2js needs nothing" was wrong

The compile-target table above credits dart2js with requiring no CSP allowance. That holds
for the *Dart bundle* alone, and only while nothing else in the stack is WebAssembly.

It stops holding the moment a local store returns: SQLite-wasm is fetched from a URL at
runtime, ~1 MB+, **regardless of which Dart compiler produced the bundle**. The serving
requirement is therefore **compiler-independent** — which is precisely what the dart2js
framing hid.

Under D-17 the default V1 payload carries no such asset, which is a real payload win. It
becomes the default in V2 — and a consumer who injects a SQLite bundle before then takes on
the serving requirement with it.
**Whoever owns the deployment contract must own that asset: its origin, its MIME type, and
whether the npm package ships it.**

### 8a.3 Explicitly *not* required

| Header | Status |
| --- | --- |
| `COOP: same-origin` / `COEP: require-corp` | **Not required, and deliberately avoided.** Only a `SharedArrayBuffer`-based VFS would need them, and D-21 rejects that option. Cross-origin isolation severs `window.opener`, which would break popup OIDC flows |

### 8a.4 Keep asset locations configurable

Do not hard-code same-origin paths for the `.wasm` bundle or any runtime-fetched asset.
CDN and sub-path deployments are normal, and under any future `COEP: require-corp` a
cross-origin asset additionally needs CORP/CORS headers from the CDN.

### 8a.5 Release ownership

The `.d.ts` and npm release path has no CI, no versioning convention, and no named owner.
Serving is not only headers — it is a release pipeline. This blocks any non-`0.x` publish.

---

## 9. Deliberately excluded

| Excluded                                                                                               | Why                                                                                                                                                                              |
| ------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **The flat key/value plane** — `put`, `get`, `putBinary`, `getBinary`, `delete`, `exists`, `getKeys`, `getMeta`, `putMeta` | **Removed 2026-08-18 (D-10), not merely unbound.** `AtCollection<T>` is the sole JS data plane; a JS consumer cannot address a raw protocol key. |
| File transfer — `uploadFile`, `downloadFile`, `reuploadFiles`, `shareFiles`, `stream`, `sendStreamAck` | Removed in at_client 4.0; file transfer belongs in the app. Blocked on [`design.md`](design.md) §2.8 regardless.                                                                 |
| `AtClient.notify`, `notifyChange`, `notifyAll`, `startMonitor`                                         | Removed in at_client 4.0. `NotificationService` replaces them.                                                                                                                    |
| `AtKey` / `AtValue` as objects                                                                         | No JSON codec; `fromString` is lossy — and moot besides, since no raw key plane is exposed. [§5.1](#51-why-no-raw-key-plane-is-exposed-at-all).                                  |
| The legacy `at_collection/` tree — `AtCollectionModel`, `AtCollectionModelFactory`, `KeyMaker`, `ObjectLifeCycleOptions`, `AtJsonCollectionModel` | Removed in at_client 4.0. Its registry keyed on a lowercased class-name string (`T.toString().toLowerCase()`) — exactly the minifier-unsafe pattern the current API's mandatory `typeTag` exists to fix.                                                                          |
| `watchWithTree` / `SubSpec` | `SubSpec` has no exported opener — its only constructor path, `_openOnForTest`, is `@visibleForTesting` in `collections_test_hooks.dart` and not exported from the barrel. Blocked on an upstream export. |
| `Query.fetch()` | Removed in at_client 4.0. Bind `get()`. |
| `PredicateOp.like` / `.inSet` / `.between` / `.contains` / `.startsWith` | Reserved but unimplemented — `evaluate()` throws `UnimplementedError` (`collections.dart:4305-4307`). Only the 8 working ops (`eq`, `neq`, `lt`, `lte`, `gt`, `gte`, `isNull`, `isNotNull`) appear in the `.where()` type. |
| `LocalSecondary` / `RemoteSecondary`                                                                   | Raw protocol escape hatches; implementation detail.                                                                                                                              |
| `CryptoProvider`                                                                                       | Requires implementing a Dart abstract class. A JS-supplied provider is possible in principle ([§1.5](#15-javascript-can-implement-a-dart-interface)) but is not in this surface. |
| The `EncryptionService` getter                                                                         | A Dart-only handle with no meaningful JS representation. The `AtPersistenceBundle` and `AtChops` getters are removed in at_client 4.0.                                           |
| `ConnectivityListener`                                                                                 | Removed in at_client 4.0, and platform-probing.                                                                                                                                  |
| `AtKey` leaking via `OpResult.atKey`                                                                    | The one place a raw `AtKey` survives inside upstream's collection result type. Folded away by [§6](#6-error-mapping)'s `AtError` mapping — never surfaced to JS. |

---

## 10. Risks

- **`@JSExport` is officially framed for mocking.** Its only prose documentation is "How
  to mock JavaScript interop objects", and the `js_interop` owner describes it that way.
  It exports **instance members only** — no constructors, no statics, no prototype chain.
  Confirmed by probe: methods land as own properties and the prototype is empty. So
  `new`, `instanceof` and inheritance do not work JS-side. The facade must therefore be
  factory-constructed (`AtClient.create(...)`), which [§5.3](#53-the-surface) already is.
- **No official module-export mechanism exists.** Mitigated by the global-install
  convention ([§8](#8-npm-packaging)). Choosing dart2js also sidesteps
  `@pragma('wasm:export')`, which is dart2wasm-only *and* marked internal-use-only.
- **`.d.ts` is hand-written and has no drift detection.** Every existing tool converts
  `.d.ts` → Dart, not the reverse. Keeping it in sync is a maintenance obligation; T6
  should exercise the typings, not just the runtime.
- **`dart:html` is deprecated** (Dart 3.7; "will stop working in the future"). It
  compiles under dart2js today, so a *dependency* may rely on it silently — a risk to
  track, never a path for our own code.
- **Local SDK trails stable.** These measurements are on 3.12.0; current stable is 3.13.
  Re-measure on upgrade.
- **The collections surface has zero end-to-end coverage against a real atServer.**
  `AtCollection`'s class doc (`collections.dart:58-62`) declares "Status: stable" and
  names real compatibility mechanisms (`interface class`, `final` event subclasses, enum
  slack) — this is not a dispute of that contract. But all 209 of its tests are mocktail
  unit tests against `MockAtClient`; nothing in `tests/at_functional_test/` or
  `tests/at_end2end_test/` references it. The API also took a breaking change 2 days
  after introduction (`fb4c96587`, mandatory `typeTag`), reworked `EventSource`
  semantics since, and shipped 7 correctness fixes in 3.15.0-rc1. **Ruling: the
  JS-side collections surface ships marked unstable/0.x in the npm package** until this
  project's own T6/T4 gates exercise it against a live atServer — the marker reflects a
  gap in *our* boundary validation, not upstream's contract.
- **No `dispose()` on `AtCollection`, at all.** Every reference SDK in Axis C
  (§1 of the Layer A/B/C design note) has an explicit cleanup call
  (`removeChannel`, `stopClient`). Upstream's own comments (`collections.dart:439`/`:447`)
  acknowledge the gap ("Held so a future `dispose()` can cancel cleanly"), and
  `availableEvents`' scheduler runs for the collection's lifetime regardless
  (`:2786-2788`). The facade's `(namespace, eventSource)` cache bounds this to one leak
  per distinct collection a page has opened, not per object constructed — but does not
  eliminate it.
- **`CEvent` is deliberately not `sealed`** (`collections.dart:5077`) — new event
  subtypes can ship in a minor version. The JS discriminated union's encoder and every
  documented consumer pattern must include a default/unknown branch, or a future
  upstream minor silently breaks JS consumers that pattern-matched exhaustively.
- **Write-compatibility with typed Dart peers carries a residual risk** (§5.2). A typed
  Dart peer reading a record written before the tag existed still sees `n/a` (an untagged
  item is adopted on update), so a mixed JS+Dart fleet can still meet records that are not
  typed. Route A is the mitigation: `AtClient.collection` supports `writeTypeTag`,
  `JsCollectionsAdapter` passes `type` through it, and `BridgeCollection` exposes the
  adapter, so JS writes carry the declared `type` tag on the wire (see
  [§11](#11-open-questions) JS-7).

---

## 11. Open questions

**JS-1 — Which path does `cryptography` select under dart2js, and is it faster?**
Its Web Crypto path becomes reachable ([§3](#3-what-choosing-dart2js-changes-upstream)).
If it activates, Argon2id and AES may be fast enough to close the deferred performance
work outright. Measure before assuming either way.

**JS-2 — Does the facade expose `AtCollection`, and when? RESOLVED 2026-08-18.** Not
merely exposed — it is now the **sole** JS data plane (D-10); the flat key/value plane is
removed. See [§5](#5-the-typescript-surface). Superseded the original "phase two,
`wherePath`-only" framing: the facade builds `Predicate` from a `.where(path, op, value)`
chain rather than binding `wherePath` directly, so JS never constructs the AST.

**JS-3 — Should the npm package ship a dart2wasm build too?** Zero source cost, twice the
artifacts and test matrix. `build_web_compilers` and Flutter both feature-detect and pick
at load time. Revisit if a consumer reports a startup or size problem — not before.

**JS-4 — Does `at_client_web` keep both jobs?** It would host the Dart platform
implementations *and* the JS facade, while serving Node as well as browsers
([§4](#4-where-the-facade-lives)). Acceptable now; revisit if the facade grows.

**JS-5 — Who owns the `.d.ts` and the npm release?** Publishing to npm is a new release
channel for this repo, with no CI, no versioning convention, and no owner today.

**JS-6 — Throw vs. return-tuple for the error surface?** [§6](#6-error-mapping) rules
`AtError extends Error` — every failure rejects the Promise, carrying a stable `.code`.
`supabase-js` takes the opposite lane: most calls resolve to `{ data, error }` and never
reject, on the theory that a forgotten `try`/`catch` degrades to an ignorable `error`
field rather than an unhandled rejection killing the process — the same failure class
[§1.2](#12-the-failure-mode-is-a-process-kill-not-a-type-error) documents. The throw
model stands as ruled — it is the more idiomatic shape for a Promise-first API and
matches the `stripe-node` precedent — but is not proven against real consumer feedback.
Revisit only if a consumer reports missed `.catch` in practice; do not pre-emptively
switch.

**JS-7 — Route A (`writeTypeTag`) or route B (carrier-class shim) for write-compatibility?**
[§5.2](#52-the-two-gears-and-why-the-dart-side-must-be-typed) identifies that every record
a JS binding writes stamps `type: 'n/a'` because `_resolveType` keys on a reified Dart
`Type` the JS side cannot supply. Route A needs an upstream, additive change and is this
project's preferred outcome; route B is bounded (a fixed ceiling of concurrent tags) and
achievable unilaterally in the facade. **Resolve on upstream's answer to the additive
change; document the gap and ship read-compatibility in the meantime.**

*Status, 2026-11-14:* upstream has implemented route A as `writeTypeTag` in at_client
4.1.0 (unreleased), together with a per-client reopen check in
`AtClient.collection` that throws `ArgumentError`. The §5.5 adapter adopts it; JS writes still stamp
`n/a` until the facade exposes the adapter. Route B stays documented as the fallback.

*Status, 2026-11-24:* the §5.5 adapter passes `writeTypeTag` and `BridgeCollection`
exposes the adapter to JS, so JS writes carry the declared tag.

**JS-8 — `AtClientManager`'s singleton blocks multi-instance JS clients.**
`packages/at_client/lib/src/manager/at_client_manager.dart` holds a
`static final AtClientManager _singleton`, historically driven by `setCurrentAtSign(...)`
(removed in at_client 4.0). A caller can build clients that register nowhere — `buildAtClient`
and `Atsign.open` hand back a client the caller owns — so multi-instance is expressible
in Dart today; what remains single is the *current* atSign the manager and its
`AtSignChangeListener`s track. A JS
consumer calling `AtClient.create({atSign: '@alice'})` then `AtClient.create({atSign:
'@bob'})` expects two independent clients — every reference SDK in Axis C
(Layer A/B/C design note §1) is multi-instance by construction — but today the
second call mutates global state under the first. **Interim: ship documented as one
atSign per page/process, plus a facade-level `AtFailure.alreadyInitialised` thrown on a
second *distinct* atSign** (converts silent corruption into a clear error, ~10 lines in
Layer B). Making `AtClientManager` itself instantiable is a breaking major and separate
work — track it, do not fold it into this project's scope.
