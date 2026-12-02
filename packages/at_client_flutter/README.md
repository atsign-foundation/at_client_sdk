<a href="https://atsign.com#gh-light-mode-only"><img width=250px src="https://atsign.com/wp-content/uploads/2022/05/atsign-logo-horizontal-color2022.svg#gh-light-mode-only" alt="The Atsign Foundation"></a><a href="https://atsign.com#gh-dark-mode-only"><img width=250px src="https://atsign.com/wp-content/uploads/2023/08/atsign-logo-horizontal-reverse2022-Color.svg#gh-dark-mode-only" alt="The Atsign Foundation"></a>

[![pub package](https://img.shields.io/pub/v/at_client_flutter)](https://pub.dev/packages/at_client_flutter) [![pub points](https://img.shields.io/badge/dynamic/json?url=https://pub.dev/api/packages/at_client_flutter/score&label=pub%20score&query=grantedPoints)](https://pub.dev/packages/at_client_flutter/score) [![build status](https://github.com/atsign-foundation/at_client_sdk/actions/workflows/at_client_sdk.yaml/badge.svg?branch=trunk)](https://github.com/atsign-foundation/at_client_sdk/actions/workflows/at_client_sdk.yaml) [![gitHub license](https://img.shields.io/badge/license-BSD3-blue.svg)](./LICENSE)

# at_client_flutter

The **Flutter layer** on top of [`at_client`](../at_client). Adds
pre-built onboarding / authentication dialogs, device-keychain storage
for atKeys, and Flutter-specific extensions — so a new Flutter app can
go from "user has an atSign" to "`AtClient` in hand" with a few widget
calls. One import covers an app:
`package:at_client_flutter/at_client_flutter.dart` re-exports
`at_client`, and nothing here asks an app to import `at_auth`. Import only
that barrel, and do not add at_client to the app's pubspec. A test may also
import `package:at_client_flutter/testing.dart`, for `TestEnvelopeSigner`.

Supports mobile, desktop, and IoT targets via Flutter. **Flutter
web is not supported** — atSign onboarding and key handling rely
on platform plugins (key-chain, file storage) that don't have web
implementations today.

## What's in the box

| Capability                       | API                                                                                                    |
|----------------------------------|--------------------------------------------------------------------------------------------------------|
| Select atSign + root domain      | `AtSignSelectionDialog.show(context)` → `AtsignSelection`                                              |
| Onboard a new atSign (CRAM)      | `RegistrarCramDialog.show(...)` then `CramDialog.show(...)` → `AtClient`                               |
| Authenticate via `.atKeys` file  | `AtKeysFileDialog.show(...)` then `PkamDialog.show(...)` → `AtClient`                                  |
| Authenticate via device keychain | `PkamDialog.show(..., keys: KeychainAtKeysIo())` → `AtClient`                                          |
| Enroll a new device via APKAM    | `ApkamActivationDialog.show(...)` → `AtClient` (request side) / `EnrollmentRequestList` (approve side) |
| Wait on a pending enrollment     | `PkamDialog.show(...)` on keys holding only a pending enrollment → waits for approval, offers Cancel   |
| Manage enrollments               | `client.enrollments` — list, approve, deny, revoke, passcodes (from `at_client`)                       |
| Keychain read / write / delete   | `KeychainStorage` ([`lib/src/keychain/keychain_storage.dart`](lib/src/keychain/keychain_storage.dart)) |
| Flutter helpers on core types    | `import 'package:at_client_flutter/extensions.dart';`                                                  |
| Verify a signed envelope offline | `verifySignedEnvelope(envelope, signer: publishedApsk)` → `EnvelopeVerified` or `EnvelopeRefused` (experimental) |

## Examples

The authoritative, end-to-end walkthroughs live in this package's
example app. Read these rather than copying snippets from here:

- [`example/lib/walkthrough.dart`](example/lib/walkthrough.dart) — all
  four authentication / onboarding flows (CRAM onboarding, atKeys-file
  login, keychain login, APKAM enrollment), each ending with the
  `AtClient` in hand. If you only read one file, read this one.
- [`example/lib/apkam_example.dart`](example/lib/apkam_example.dart) —
  the approve/deny side of APKAM (e.g. a "manager" device approving a
  new phone's enrollment request), with a passcode from
  `client.enrollments.otp()` that the new device quotes to request
  enrollment.
- [`example/lib/main.dart`](example/lib/main.dart) — minimal host app
  wiring the two flows above into navigation.

Smaller copy/paste snippets live under
[`example/lib/snippets`](example/lib/snippets):

- [`example/lib/snippets/at_backup_key.dart`](example/lib/snippets/at_backup_key.dart)
  — replacement for the deprecated `at_backupkey_flutter` package.

Invitations, which replace the deprecated `at_invitation_flutter` package, are
`AtClientInvitations` in `at_client`; the app at
[`example/invitations`](example/invitations) shows them end to end.

For a **full Flutter app** using `at_client_flutter` in anger, see
the two flagship examples — deliberately positioned side-by-side
to make a fundamental SDK trade-off visible:

### todos — the idiomatic `AtCollection<T>` Flutter app

[`example/todos/`](example/todos/README.md) is the **first
place to look** when building a real Flutter application on the
Atsign Protocol that needs a typed shared **dataset**. It drives
every common collection-shaped pattern through the mobile /
desktop widget stack: typed `AtCollection<T>` with `fromJson` /
`typeTag`, sub-collections (notes per todo), the `Query<T>`
builder with reactive `watch()` / `watchWithSub` / `watchSingle`,
`sharedWith` updates, built-in read receipts, scheduled visibility
via `availableAt`. Wire-compatible with the
[CLI sibling](../at_client/example/README.md#collections--todos-app)
so the same data flows live between TUI and Flutter instances.

Full design, source tour, and multi-device demo in
[`example/todos/README.md`](example/todos/README.md).

### dockerstats — live container telemetry

[`example/dockerstats/`](example/dockerstats/README.md) is the
canonical worked example of an SDK pattern the API doesn't
impose: **deliver via short-lived notifications, store in a
relational database**. The publisher (a [Dart CLI](../at_client/example/README.md#dockerstats--notification-based-live-telemetry))
emits one `docker stats` sample per container per cycle as a
single `notificationService.send(...)` — no AtCollection, no
keystore writes, no sync queue. The Flutter dashboard subscribes,
persists every sample as-received to a per-atSign **SQLite**
database (no roll-up, no compaction at rest), and renders charts
off that local store with a user-selectable window (5 m → all).
Each window change runs one SQL `GROUP BY` query sized to the
chart's pixel budget, so even an "all" view over years of raw
data stays responsive; live notifications fold into the visible
buckets incrementally.

It exists to demonstrate the trade-off explicitly: mis-applying
`AtCollection<T>` to a high-frequency observation stream — where
query / aggregation / windowing is the dominant design concern —
would be wrong. `AtCollection<T>` is for typed shared *datasets*
(the `todos` example above); notifications + local DB is for
*streams* of observations.

Full design, query-time aggregation semantics, and the seed-DB
workflow for cross-window chart development are in
[`example/dockerstats/README.md`](example/dockerstats/README.md).

## Onboarding, provisioning & timeouts

**The registrar API key.** `RegistrarCramDialog` takes a `RegistrarService`
built with a registrar URL and an `apiKey`. The service sends the key to the
registrar (`my.atsign.com`) on the calls that find a free atSign and
exchange the code emailed to the user for that atSign's CRAM secret. It
names the app to the registrar and acts for no atSign: the CRAM secret still
needs the code from the user's email. An app developer can create an API key
via the registrar at [my.atsign.com](https://my.atsign.com).

Registering a brand-new atSign and having its atServer **provisioned** are two
separate steps — provisioning can lag registration by anything from seconds to a
few minutes. `CramDialog` (at_client's `Atsign.activate` underneath) handles
that wait for you: it polls for the atServer to come up for **5 minutes** by
default, every 2 seconds. Opening an atSign that already has keys (`PkamDialog`,
`Atsign.open` underneath) instead makes **one bounded connect attempt**, seconds
long, and hands back the client with its `connection` state — online, offline or
refused — because an existing atSign is already provisioned and a dead network
there should surface quickly. Keys holding only an enrollment awaiting approval
are the exception: `PkamDialog` waits for the approval, as described below.

What a Flutter app should do:

1. **Let `CramDialog` wait.** The 5-minute provisioning poll is built in — don't
   wrap your own retry loop around it (that just re-stacks the retries this
   design removed).

2. **Show progress, not a blind spinner.** A multi-minute wait behind an
   indeterminate spinner reads as "hung." `CramDialog` shows each step of the
   activation as it happens; pass `progressBuilder` when the default rendering
   does not fit your design, and it takes over entirely.

3. **When the dialog reports a failure, offer *Retry* rather than a longer
   wait.** In the rare case provisioning runs past 5 minutes, a "Still setting
   up your atSign — tap to keep waiting" button that shows `CramDialog` again
   (a fresh 5-minute poll) beats baking in a 15-minute single timeout that
   makes every genuine failure feel broken.

4. **Returning users go through `PkamDialog`**, which comes back in seconds
   either way, unless their keys hold only a pending enrollment. An offline
   client still serves what it holds locally and reports
   on `client.connection.changes` when the atServer is reached; a refused one
   (revoked, an unapproved enrollment) is the state an app asks the user about.
   Keys it cannot use fail at once, and the dialog says why.

> **Note:** the activation has no cancellation token, so the 5-minute poll runs
> to completion or timeout even if the user navigates away — a "Cancel" button
> can only change the UI, not abort the in-flight poll. True cancellation is
> tracked in [#2075](https://github.com/atsign-foundation/at_client_sdk/issues/2075).

## The client the dialogs hand back

Every dialog hands back the `AtClient` it opened, and the app owns it: it is the
app's to use and, when it is done, to `stop()`. An app whose screens read
`AtClientManager.getInstance().atClient` makes it current with
`AtClientManager.getInstance().use(client)`; an app that passes the client around
needs no `AtClientManager` at all, and `EnrollmentRequestList` takes an
`atClient` for that case. The details (the namespace, making the client
current) are in [`example/lib/walkthrough.dart`](example/lib/walkthrough.dart),
in the `_preference()` and `_adopt(...)` functions.

The dialogs take the `AtClientPreference` and, optionally, the `AtClientStorage`
the client opens on. With none, they open a Hive store in the app's support
directory (`getApplicationSupportDirectory()`), or under
`preference.hiveStoragePath` while the app still sets it. An app that kept its
store anywhere else passes it as `storage:` before at_client 5.0 removes
`hiveStoragePath`. They also take `lookUps:`, at_client's
`AtLookUpFactory`, for an app that chooses its transport or reaches its
atServers through a proxy: every connection the client they hand back opens
comes from it. With none, TLS on TCP with the defaults. Together with
`keys:` these are the three platform-supplied things a client is built from;
[at_client's README](../at_client/README.md#in-code-four-verbs)
shows the factory.

## Keychain storage

`KeychainStorage` wraps the device keychain (iOS / Android / macOS /
Windows via `biometric_storage`) and stores atKeys. `CramDialog` and
`ApkamActivationDialog` file the keys they mint in the keychain unless given
another `keys` store, and `PkamDialog` takes `backupKeys`, stores the keys are
copied into once the client is open — so a login from a `.atKeys` file
populates the keychain for next time.

`KeychainAtKeysIo` is a full `WrittenAtKeysIo`: as well as `read` and
`write` it implements `flush`, and overrides `update` to hold the
keychain's write lock from its read to its write. That matters because
the post-quantum paths add key material to the store as they run — a
namespace key's private half, the atSign's signing-root private — and on
Flutter this is the *default* store. Use `update` for any addition, never a
hand-rolled `read` → mutate → `flush`; see
[at_auth's note on why](../at_auth/README.md#the-atkeys-file-format).

`write` is create-only, like every other `WrittenAtKeysIo`: it throws
`AtKeysFileOverwriteException` if the atSign already has an entry. To
change keys that are already stored, use `update`; `flush` is only for a
keyset that was not read from the keychain.
`read` of an atSign the keychain does not hold throws
`AtKeysSourceAbsentException`, as the file store does, which is how
`Atsign.enroll` tells "no keys yet" from "keys this process cannot read".

An enrollment awaiting approval lives in the keys store too, as pending key
material: `ApkamActivationDialog` reads it back and resumes the wait rather
than submitting a second request, and so does `PkamDialog` when the keys it
is given hold only that, in a store it can write. Both offer Cancel while
they wait. A confirmed Cancel abandons the request (`PendingEnrollment.cancel`):
it removes the pending keys from the store and leaves the request on the
atServer, and the dialog asks for the Atsign's manager to deny it, or to
revoke it if they approved it already. An approval filed before the Cancel
took effect stands, and the dialog opens the client on it; keys the store
cannot remove stay there, and the dialog says so. Closing the dialog instead
keeps the request, and the next dialog resumes it.

Windows apps additionally need:

```yaml
dependencies:
  biometric_storage: ^5.0.1
```

Direct usage is rare, but when you need it:

```dart
final keychainStorage = KeychainStorage();

AtKeys? alice = await keychainStorage.getAtsign('@alice');
List<String> stored = await keychainStorage.getAllAtsigns();
await keychainStorage.appendAtKeysToKeychain(keys: atKeys);
await keychainStorage.removeAtsignFromKeychain('@alice');
```

## Exporting atKeys

End users **must** back up their master atKeys (see
[at_auth's lifecycle writeup](../at_auth/README.md#phase-2--onboard-the-atsign-generate-the-master-atkeys)).
The keychain → file export:

```dart
final atSign = AtClientManager.getInstance().atClient.getCurrentAtSign()!;
final atKeys = await KeychainStorage().getAtsign(atSign);
if (atKeys == null) throw Exception('No keys found for $atSign');

final atKeysIo = FileAtKeysIo(
  filePath: (_) => '/path/to/${atSign}_key.atKeys',
);
await atKeysIo.write(atSign, atKeys);
```

`write` creates the file: it throws `AtKeysFileOverwriteException` when the
file already exists, so await it and export to a path that is free.

## Migrating from 1.x

[Upgrading to at_client 4.0](https://github.com/atsign-foundation/at_client_sdk/blob/trunk/docs/upgrade-to-4.md) takes an app through the whole move, at_client included; this section covers at_client_flutter's own changes.

2.0 removes the two services that orchestrated at_auth for an app, and an app
no longer imports at_auth. The dialogs take the atSign, the keys store and the
`AtClientPreference`, and hand back the `AtClient` they opened; an app with
its own UI calls the `Atsign` verbs through `AtsignFlows`, which supplies the
store (`storageOrDefault`), the transport and the atDirectory, as the dialogs
do. Nothing an app reads after login changes.

| 1.x                                                                                              | 2.0                                                                                                                                                                                |
| ------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `AuthService().onboard(AtOnboardingRequest(atSign)..rootDomain = ..., cramKey)`                  | `CramDialog.show(context, atSign: ..., cramKey: ..., preference: ...)` → `AtClient`, or `const AtsignFlows().activate(atSign, cramSecret: ..., keys: KeychainAtKeysIo(), preference: ...)`      |
| `AuthService().authenticate(AtAuthRequest(atSign, atKeysIo: ...), backupKeys: ...)`              | `PkamDialog.show(context, atSign: ..., keys: ..., preference: ..., backupKeys: ...)` → `AtClient`, or `const AtsignFlows().open(atSign, keys: ..., preference: ...)`                           |
| `AtClientManager.getInstance().setCurrentAtSign(..., atChops: response.atChops, ...)` afterwards | `AtClientManager.getInstance().use(client)`; `setCurrentAtSign` is removed                                                                                                         |
| `response.isSuccessful`, `response.atAuthKeys`, `response.atLookUp`                              | a null client means the dialog failed or was cancelled; the keys are in the store the client opened on; the connection is the client's (`client.connection.current`)               |
| `FlutterEnrollmentService().enroll(AtEnrollmentRequest(...))` then `awaitApproval`, then a `PkamDialog` | `ApkamActivationDialog.show(context, atSign: ..., rootDomain: ..., appName: ..., deviceName: ..., namespaces: ..., preference: ...)` → `AtClient`, or `const AtsignFlows().enroll(atSign, ...)` then `pending.client(preference, storage: await storageOrDefault(atSign, preference))` |
| `FlutterEnrollmentService().approve(...)` / `.deny(...)` / `.revoke(...)`                        | `client.enrollments.approve(id)` / `.deny(id)` / `.revoke(id)`; `EnrollmentRequestList(atClient: client)` renders the roster and decides                                          |
| `.getEnrollments(...)` / `.list(statuses, atLookUp)`                                             | `client.enrollments.requests` (a stream of new requests) / `.list(statuses: ...)` / `.pending()`                                                                                   |
| `.generateOtp()` / `.setSpp(spp: ...)`, answering an `Otp`                                       | `client.enrollments.otp()` / `.spp(value, expiry: ...)`, answering a `Passcode`; `KeychainStorage().saveSpp(atSign, passcode)` keeps it                                             |
| `.getActiveSpp()` / `.getAllSpps()`                                                              | `KeychainStorage().getActiveSpp(atSign)` / `.getAllSpps(atSign)`                                                                                                                   |
| `.isManagerKey()`                                                                                | no direct equivalent: read `client.enrollments.list()` and look for an approved enrollment holding `__manage`, which is what it did                                                 |
| `AtSignSelectionDialog.show(context)` → `AuthRequest`                                            | → `AtsignSelection` (`atSign`, `rootDomain`)                                                                                                                                       |
| `RegistrarCramDialog.show(context, request, registrar: ...)`                                     | `RegistrarCramDialog.show(context, atSign, registrar: ...)`                                                                                                                        |
| `ApkamActivationDialog.show(...)` → `AtEnrollmentResponse`, `atKeysIo:`                          | → `AtClient`; `keys:` is where the enrollment's keys are filed, the keychain by default, and a request already pending there is resumed rather than repeated                       |
| `EnrollmentRequestList()` on the manager's current client                                        | unchanged; `EnrollmentRequestList(atClient: ...)` for an app that passes its client around                                                                                          |
| `KeychainStorage.readEnrollmentData` / `writeEnrollmentData` / `deleteEnrollmentData` / `validateEnrollment`, `EnrollmentData`, `Otp` | gone: an enrollment awaiting approval lives in the keys store as pending key material                                                                              |
| `import 'package:at_client_flutter/at_client_flutter.dart'` for `AtAuthRequest`, `AtEnrollmentRequest`, `AtEnrollmentResponse`, ... | gone with the services; `AtKeys`, `AtKeysIo`, `FileAtKeysIo`, `InMemoryAtKeysIo`, `NamespacePermission` and `EnrollmentKeyExchangeMode` still come through, from at_client, and `RegistrarService` from at_auth |

A returning user's login can now come back **offline**: `PkamDialog` hands
back the client whatever the network did, and `client.connection.current`
says whether it is online, offline or refused. A 1.x app treated every
failure to reach the atServer as a failed login; a 2.0 app decides.

### Before and after

The things a 1.x app commonly did, each as it was and as it is now. The 2.0
side shares one preference, and passes no storage: the dialogs open Hive in the
app's support directory, where a 1.x app that set `hiveStoragePath` to it kept
its store.

```dart
// Step one for an app built on 1.x: pqReady, then pqActive once
// every client runs pqReady (the at_client README's rollout ladder).
final preference = AtClientPreference(posture: PqPosture.pqReady)..namespace = 'my_app';
```

**Log in from the keychain, then set up the client**

```dart
// 1.x
final response = await AuthService().authenticate(
  AtAuthRequest(atSign, atKeysIo: KeychainAtKeysIo(), rootDomain: rootDomain),
  backupKeys: [KeychainAtKeysIo()],
);
if (!response.isSuccessful) return;
final acp = AtClientPreference()
  ..rootDomain = rootDomain.rootDomain
  ..rootPort = rootDomain.rootPort
  ..namespace = 'my_app'
  ..hiveStoragePath = dir.path
  ..commitLogPath = dir.path;
await AtClientManager.getInstance().setCurrentAtSign(
  response.atSign, 'my_app', acp,
  enrollmentId: response.enrollmentId,
  atChops: response.atChops,
  atLookUp: response.atLookUp,
);

// 2.0
final client = await PkamDialog.show(context,
  atSign: atSign,
  rootDomain: rootDomain,
  keys: KeychainAtKeysIo(),
  preference: preference,
);
if (client == null) return;                       // cancelled, or the dialog failed
AtClientManager.getInstance().use(client);        // if screens read the manager
```

The same for a `.atKeys` file: `keys: atKeysIo` from `AtKeysFileDialog.show`,
plus `backupKeys: [KeychainAtKeysIo()]` to copy the keys into the keychain.

**Onboard a new atSign**

```dart
// 1.x
final request = await AtSignSelectionDialog.show(context);           // AuthRequest
final cramKey = await RegistrarCramDialog.show(context,
    request as AtOnboardingRequest, registrar: registrar);
final response = await CramDialog.show(context, request: request, cramKey: cramKey!);
if (response == null || !response.isSuccessful) return;
await AtClientManager.getInstance().setCurrentAtSign(/* as above */);

// 2.0
final selection = await AtSignSelectionDialog.show(context);         // AtsignSelection
final cramKey = await RegistrarCramDialog.show(context, selection!.atSign, registrar: registrar);
final client = await CramDialog.show(context,
  atSign: selection.atSign,
  rootDomain: selection.rootDomain,
  cramKey: cramKey!,
  preference: preference,
);
if (client == null) return;
AtClientManager.getInstance().use(client);
```

**Enroll this device with an atSign another device holds**

```dart
// 1.x: three steps, and the enrollment checkpoint lived in the keychain
final enrollment = await ApkamActivationDialog.show(context,
  atSign: atSign, rootDomain: rootDomain, appName: 'my_app',
  deviceName: 'default', namespaces: {'my_app': 'rw'});
if (enrollment?.atAuthKeys == null) return;
final response = await PkamDialog.show(context,
  request: AtAuthRequest(atSign, atAuthKeys: enrollment!.atAuthKeys!, rootDomain: rootDomain),
  backupKeys: [KeychainAtKeysIo()]);
if (response == null || !response.isSuccessful) return;
await AtClientManager.getInstance().setCurrentAtSign(/* as above */);

// 2.0: one step; the dialog waits for the approval and hands back the client.
// A request already pending in `keys` is resumed, not repeated.
final client = await ApkamActivationDialog.show(context,
  atSign: atSign, rootDomain: rootDomain, appName: 'my_app',
  deviceName: 'default', namespaces: {'my_app': 'rw'},
  preference: preference,
  keys: KeychainAtKeysIo(),
);
if (client == null) return;
AtClientManager.getInstance().use(client);
```

**Approve, deny and revoke on the manager device; passcodes**

```dart
// 1.x
final service = FlutterEnrollmentService();
service.getEnrollments(statusFilters: [EnrollmentStatus.pending]).listen((r) => ...);
await AtEnrollment.create().approve(
  EnrollmentRequestDecision.approved(
      enrollmentId: r.enrollmentId,
      apkamSymmetricKey: AtBytes.fromString(r.encryptedAPKAMSymmetricKey!),
      atSign: atSign),
  AtClientManager.getInstance().atClient.getRemoteSecondary()!.atLookUp,
);
final Otp otp = await service.generateOtp();
final Otp spp = await service.setSpp(spp: value, sppExpiry: expiry);
final active = await service.getActiveSpp();

// 2.0: the client's own handle; passcodes the keychain keeps
final enrollments = client.enrollments;
enrollments.requests.listen((Enrollment r) => ...);      // new requests as they arrive
final pending = await enrollments.pending();
await enrollments.approve(r.enrollmentId!);              // or deny(id), revoke(id)
final Passcode otp = await enrollments.otp();
final Passcode spp = await enrollments.spp(value, expiry: expiry);
await KeychainStorage().saveSpp(atSign, spp);
final active = await KeychainStorage().getActiveSpp(atSign);
```

**Log out, and switch atSigns**

```dart
// 1.x: the manager owned the client
await AtClientManager.getInstance().setCurrentAtSign(nextAtSign, 'my_app', acp, ...);

// 2.0: the app owns it. Opening an atSign whose client is live is refused,
// so every sign-in stops the previous client first.
await client.stop();
final next = await PkamDialog.show(context, atSign: nextAtSign, keys: KeychainAtKeysIo(),
    preference: preference);
if (next != null) AtClientManager.getInstance().use(next);
```

**What a failed login looks like**

```dart
// 1.x: any failure to reach the atServer was a failed login
if (!response.isSuccessful) showError(response.atClientException);

// 2.0: the client comes back, and says what happened
final state = client.connection.current;   // online | offline | refused, with a cause
if (state.isRefused) askTheUser(state.cause);          // revoked, unauthenticated, ...
client.connection.changes.listen((s) => setState(() => _state = s));
```

## Where to go next

- [`at_client`](../at_client) — the SDK whose `AtClient` the dialogs hand
  back, and whose `Atsign` verbs they run
- [`at_auth`](../at_auth) — the `.atKeys` keyfile format and the registrar
  client
- [`at_commons`](../at_commons) — `AtKey`, `Metadata`, and friends

## Open source usage and contributions
BSD3-licensed. See [`CONTRIBUTING.md`](../../CONTRIBUTING.md) for
guidance on setting up tools, running tests, and raising a PR.
