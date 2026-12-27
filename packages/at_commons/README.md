<a href="https://atsign.com#gh-light-mode-only"><img width=250px src="https://atsign.com/wp-content/uploads/2022/05/atsign-logo-horizontal-color2022.svg#gh-light-mode-only" alt="The Atsign Foundation"></a><a href="https://atsign.com#gh-dark-mode-only"><img width=250px src="https://atsign.com/wp-content/uploads/2023/08/atsign-logo-horizontal-reverse2022-Color.svg#gh-dark-mode-only" alt="The Atsign Foundation"></a>

[![Pub Package](https://img.shields.io/pub/v/at_commons)](https://pub.dev/packages/at_commons)

# at_commons

Foundational types used across every package in the Atsign Protocol SDK:
key representations, metadata, atSign validation, root-domain parsing,
verb builders (Atsign Protocol wire format), and the exception hierarchy.

`at_commons` is a pure-Dart library with no dependency on any specific
client implementation. Most application developers consume these types
transitively via [`at_client`](../at_client); you'll reach for
`at_commons` directly when you need to construct an `AtKey` by hand,
interpret exceptions, or build Atsign Protocol verbs at a lower level.

## AtKey

`AtKey` represents a key in the atServer keystore. Prefer the static
factory methods over the field-builder form — they encode the key
*shape* (self / shared / public / local / cached) at the type level:

```dart
// Shared with another atSign
AtKey shared = (AtKey.shared('phone', namespace: 'myapp', sharedBy: '@alice')
      ..sharedWith('@bob'))
    .build();

// Public (readable by anyone)
AtKey pub = AtKey.public('avatar', namespace: 'myapp', sharedBy: '@alice').build();

// Self (only readable by the owner)
AtKey self = AtKey.self('prefs', namespace: 'myapp', sharedBy: '@alice').build();

// Local (never synced to the cloud)
AtKey local = AtKey.local('cache', '@alice', namespace: 'myapp').build();

// Parse from a wire-format string
AtKey parsed = AtKey.fromString('@bob:phone.myapp@alice');
```

Useful getters:

| Getter            | Example output           |
|-------------------|--------------------------|
| `fullKey`         | `phone.myapp`            |
| `fullKeyAndOwner` | `phone.myapp@alice`      |
| `toString()`      | `@bob:phone.myapp@alice` |

## Metadata

`Metadata` carries per-key settings. The fields most app code actually
touches:

| Field            | Type        | Description                                                                |
|------------------|-------------|----------------------------------------------------------------------------|
| `ttl`            | `int?`      | Lifetime in ms from the write, or after `ttb`; `0` means no expiry         |
| `ttb`            | `int?`      | Delay in ms from the write before the key becomes available                |
| `ttr`            | `int?`      | Recipient cache refresh interval in seconds; `-1` means cache indefinitely |
| `ccd`            | `bool?`     | Cascade-delete cached copies when the original is deleted                  |
| `isPublic`       | `bool?`     | Key is publicly readable                                                   |
| `isEncrypted`    | `bool?`     | Value is encrypted                                                         |
| `isBinary`       | `bool?`     | Value is binary data                                                       |
| `namespaceAware` | `bool`      | Whether the namespace is appended to the key on the wire                   |
| `immutable`      | `bool?`     | Key may not be updated once set                                            |
| `expiresAt`      | `DateTime?` | When the key expires; an atServer given `ttl` too takes this               |
| `availableAt`    | `DateTime?` | When the key becomes available; an atServer given `ttb` too takes this     |

To state a time, call `expireAt(when)`, `availableFrom(when)` or
`neverExpire()`; after either of the first two, `ttl`, `ttb`, `expiresAt` and
`availableAt` agree. An atServer given `availableAt` and no `expiresAt` counts
`ttl` from the write, so state a window with those two methods. For what
released at_client versions send, see "Absolute times and released clients" in
the `Metadata` API documentation.

## Atsign / AtRootDomain

```dart
Atsign alice = '@alice'.toAtsign();          // validated, fully qualified
AtsignWithoutAt a = alice.withoutAt;         // no leading '@'

AtRootDomain root = AtRootDomain.parse('root.atsign.org:64');
AtRootDomain prod = AtRootDomain.atsignDomain; // production default
```

## Exceptions

All exceptions extend `AtException`. The main sub-hierarchies are:

- **`AtConnectException`** — connection / auth failures
  (`SecondaryServerConnectivityException`, `UnAuthorizedException`,
  `HandShakeException`, …)
- **`AtServerException`** — server-side errors
  (`InboundConnectionLimitException`, `LookupException`,
  `InternalServerException`, …)
- **`AtEnrollmentException`** — APKAM enrollment failures
  (`AtInvalidEnrollmentException`, `AtEnrollmentRevokeException`,
  `AtThrottleLimitExceeded`)
- Standalone: `InvalidAtKeyException`, `KeyNotFoundException`,
  `AtTimeoutException`, `InvalidAtSignException`, `AtSigningException`,
  `AtIOException`, `UpdateExpectationNotMetException` (`AT0036`, an `update`
  carrying `expect` found the record not as expected), and others.

`clipForMessage(text)` fits text from outside the process into one line of an
exception message or log: it escapes each backslash, each control, format,
line or paragraph separator character and each lone surrogate, and keeps at
most `maxMessageTextLength` (180) UTF-16 code units, escapes included,
adding `...` when it cuts; never pass it key material or a secret.

## Verb builders

Each builder constructs an Atsign Protocol wire command via `buildCommand()`.
Application code normally doesn't touch these directly — the client
packages use them internally — but they're exposed for lower-level
tooling (see the test suite in [`test/`](test) for concrete usage).

| Builder              | Protocol verb |
|----------------------|---------------|
| `UpdateVerbBuilder`  | `update:`     |
| `DeleteVerbBuilder`  | `delete:`     |
| `LookupVerbBuilder`  | `lookup:`     |
| `LLookupVerbBuilder` | `llookup:`    |
| `PLookupVerbBuilder` | `plookup:`    |
| `ScanVerbBuilder`    | `scan`        |
| `NotifyVerbBuilder`  | `notify:`     |
| `MonitorVerbBuilder` | `monitor`     |
| `SyncVerbBuilder`    | `sync:`       |
| `EnrollVerbBuilder`  | `enroll:`     |
| `StatsVerbBuilder`   | `stats:`      |
| `BatchVerbBuilder`   | `batch:`      |

`BatchVerbBuilder` is not a `VerbBuilder`, so it is not passed where one is
taken. Its `buildCommand()` throws `IllegalArgumentException` when a command
holds a line feed before its closing newline. `BatchResponse.listFromReply`
reads the reply to a `batch` into one answer for each command sent, given their
number as `sent`. One marked `skipped` was not run and has no `response`; any
other has a `response`, whose `isError` says whether the command failed.

`UpdateVerbBuilder.expect` makes an `update` conditional:
`UpdateExpect.none()` writes only when no record is stored under the key, and
`UpdateExpect.version(n)` only over a record the atServer has at version `n`,
as the atServer returned it (a copy held anywhere else counts its own writes).
Send it only to an atServer that lists `update.expect` in its `info` features.
After `AT0036`, read the record from the atServer before sending again.

## Other types

- **`AtBytes`** — wrapper for base64-encoded binary payloads
- **`KeyType`** — `selfKey`, `sharedKey`, `publicKey`, `localKey`,
  `cachedSharedKey`, …
- **`EnrollmentStatus`** — `pending`, `approved`, `denied`, `revoked`,
  `expired`
- **`PublicKeyHash`** — hash + algorithm of a public encryption key
- **`SecureSocketConfig`** — TLS configuration for atServer connections

## Where to go next

- [`at_client`](../at_client) — the client that uses these types
- [`at_auth`](../at_auth) — onboarding / authentication that produces
  the keys embedded in `AtKey`
