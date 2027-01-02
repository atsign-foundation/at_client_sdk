<a href="https://atsign.com#gh-light-mode-only"><img width=250px src="https://atsign.com/wp-content/uploads/2022/05/atsign-logo-horizontal-color2022.svg#gh-light-mode-only" alt="The Atsign Foundation"></a><a href="https://atsign.com#gh-dark-mode-only"><img width=250px src="https://atsign.com/wp-content/uploads/2023/08/atsign-logo-horizontal-reverse2022-Color.svg#gh-dark-mode-only" alt="The Atsign Foundation"></a>

[![pub package](https://img.shields.io/pub/v/at_client_cli)](https://pub.dev/packages/at_client_cli) [![pub points](https://img.shields.io/pub/points/at_client_cli?logo=dart)](https://pub.dev/packages/at_client_cli/score) [![gitHub license](https://img.shields.io/badge/license-BSD3-blue.svg)](./LICENSE)

# at_client_cli

The Atsign Protocol for a Dart command-line program, daemon or server:

- `at_activate` and `at_register`, for **registering**, **activating** and
  **enrolling** atSigns from a terminal;
- `CLIBase`, which turns a program's standard command-line flags into an
  online `AtClient`;
- `CliKeys`, where those programs keep an atSign's keyfile and local store.

A program imports `package:at_client_cli/at_client_cli.dart` and nothing else
from the SDK, and does not add at_client to its pubspec. The barrel
re-exports at_client, its storage backends and mixins, so `AtClient`,
`Atsign`, `SignedEnvelope` and `verifySignedEnvelope` all come from that one
import. A test may also import `package:at_client_cli/testing.dart`, for
`TestEnvelopeSigner`.

The lifecycle itself is [`at_client`](../at_client)'s — `Atsign.activate`,
`Atsign.open` and `Atsign.enroll` do the work, and this package gives them a
command line. It replaces at_onboarding_cli and at_cli_commons: see
[Moving from at_onboarding_cli and at_cli_commons](#moving-from-at_onboarding_cli-and-at_cli_commons).

If you're new to the Atsign Protocol lifecycle (register → activate → APKAM
enroll), read
[`at_auth`'s README](../at_auth/README.md#the-atsign-lifecycle) first —
this package is the CLI concretisation of that model.
[`at_client_flutter`](../at_client_flutter) is the Flutter-UI equivalent.

## Turnkey CLI tools

Both ship as executables when this package is globally activated:

```sh
dart pub global activate at_client_cli
```

### `at_register` — get a free atSign

```sh
at_register -e your_email@example.com
```

Fetches a free atSign, emails you a verification code, then activates the
atSign once you paste the code back. The generated `.atKeys` file lands in
`~/.atsign/keys/`.

The registrar API key names your app to the registrar. `at_register` sends
the one in `AT_REGISTRAR_API_KEY` when it is set, and otherwise a key built
into at_client_cli; to name your own app, create a key via the registrar at
my.atsign.com and set the variable to it.

`at_register` takes no `--posture`: it activates at at_client's default
(`legacy` today). An app that runs at `pqReady` or `pqActive` upgrades those
keys itself at its first start, which needs the atServer; until that start
completes, a `pqActive` client writes nothing. An atSign you already hold can
be activated at a posture of its own with `at_activate onboard --posture`.

### `at_activate` — the atSign's lifecycle from the terminal

Every invocation should name a command. With none, `at_activate` still runs
`onboard`, as at_onboarding_cli 1.x did, but prints a deprecation warning,
because a later major will refuse it.

```sh
# Activate a newly registered atSign with the CRAM secret the registrar sent
at_activate onboard -a @alice -c <cram_secret>

# ...or let at_activate fetch it: the registrar emails a verification code,
# which you paste back. It sends AT_REGISTRAR_API_KEY when it is set, and
# otherwise the built-in key, as at_register does
at_activate onboard -a @alice
```

Either form writes the **master `.atKeys`** to
`~/.atsign/keys/@alice_key.atKeys`. **These are the root of trust for
`@alice` — back them up.**

The remaining commands run on the keyfile `-k` names (that one by default):

| Command                                            | What it does                                                                                                             |
| -------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| `status -a @alice`                                 | asks where the atSign stands; the exit code says: 0 activated, 1 atServer up but not yet activated, 2 atServer unreachable, 3 no such atSign, 4 atDirectory unreachable |
| `enroll -a @alice --app <app> --device <device> --namespaces <ns:rw,...> --passcode <otp> [--approval-timeout <duration>]` | submits an APKAM enrollment for a new app and device and waits for its approval; run on a keyfile already waiting on a request, it resumes that wait rather than submitting another, whatever app or device the request was filed under, and says which app, device and namespaces it was filed with when they differ; a request the manager denies, or that expires, is cleared from the keyfile by the next run; run on a keyfile holding the live keys of an enrollment recorded under the same app, device and namespaces, it asks the atServer to confirm them and sends no request, saying so when an `--expiry` or `--key-exchange` typed with it is ignored, and that a new keyfile and device name are how to use it; run on live keys recorded under other names, it refuses the keyfile, saying the names they record and how to go on. `--approval-timeout`, in the form `--expiry` takes, bounds the wait for the approval. The exit code says: 0 enrolled, 1 failed or refused, 75 when no approval was seen within `--approval-timeout`, or the atServer could not be reached while waiting for the approval or confirming live keys: run the same command again. A failure while sending the request exits 1, since the request may have reached the atServer. A script bounds how often it runs the command again on 75, since a wrong root domain or a TLS failure also reads as an atServer that cannot be reached |
| `cancel -a @alice -k <keyfile>`                    | gives up the pending enrollment request the keyfile holds and removes its keys from it, sending nothing: the request stays on the atServer, for the Atsign's manager to deny, or to revoke if they approved it meanwhile; a keyfile holding live keys is refused, and left as it is |
| `otp` / `spp`                                      | issues a one-time passcode, or sets a semi-permanent one, that a new enrollment quotes                                    |
| `list`, `fetch`                                    | the enrollment roster, or one enrollment's record                                                                        |
| `approve`, `deny`, `revoke`, `unrevoke`, `delete`  | decides an enrollment by its id; `auto` listens and approves the requests that match its app and device patterns; each pattern matches any part of a name, and `^name$` only the whole name; `approve` and `auto` print the namespaces a request asks for before approving it, and with `--namespaces <ns:rw,...>` (`-n`) pass over a request that asks for more than the list, or names no namespaces, saying so and leaving it pending (`approve -i` then exits 1): `r` is within `rw`, a name in the list matches that namespace exactly (`wavi` does not cover `data.wavi`), and `*` covers every namespace except `__manage`, which the list must name |
| `interactive`                                      | a shell over the commands above; at a terminal, a line that fails is reported and the next line runs, and the session exits 1 if a request failed; when standard input is not a terminal, the session stops at the first line that failed or could not be run, saying `Stopped at line N`, and exits 1 |
| `decrypt`                                          | writes a passphrase-protected keyfile out decrypted                                                                     |

A secret need not go on the command line, where other users of the machine
and the system journal can see it. Each of these options names a file holding
the secret, or `-` for standard input, in place of the option that takes the
secret itself:

| File option         | In place of                                  | Used by                                        |
| ------------------- | -------------------------------------------- | ---------------------------------------------- |
| `--passcode-file`   | `-s` / `--passcode`, the enrollment passcode | `enroll`                                       |
| `--spp-file`        | `-s` / `--spp`, the semi-permanent passcode  | `spp`                                          |
| `--cramkey-file`    | `-c` / `--cramkey`, the CRAM secret          | `onboard` (it skips the key-backup question as `-c` does) |
| `--pass-phrase-file`| `-P`, the pass phrase of an atKeys file      | every command that reads a keyfile, and `CLIBase` |

One trailing newline is dropped, `-` at a terminal reads one hidden line, a
secret given two ways is refused, and `-` can stand for only one secret per
run. It stands for none in `interactive`, which reads its commands from
standard input, nor in `onboard` with no CRAM secret, which reads the emailed
verification code from it. At a terminal, `at_activate` (not
`CLIBase`) asks, with the input hidden, for a passcode that
`enroll` or `spp` needs, or the pass phrase of an encrypted keyfile, that was
given no other way; with no terminal the command exits 1 naming `-s` or `-P` and its file option. `enroll` asks only
when it is about to send a new request, never when it resumes one.

Keep a file that holds a secret readable by its owner only (`chmod 600`).

```sh
# the passcode arrives on standard input, never in the process list
printf '%s\n' "$PASSCODE" | at_activate enroll -a alice --app <app> --device <device> \
    --namespaces <ns:rw,...> --passcode-file -
```

`--posture legacy|pqReady|pqActive` is accepted on every command and decides
what a client built for it does post-quantum (see the
[at_client README](../at_client/README.md#post-quantum-cryptography)).
An unnamed `--posture` is at_client's default on every command (`legacy`
today), and `onboard` and `enroll` say so when they take it. Approving
a post-quantum enrollment needs the post-quantum providers, so under `legacy`
at_client refuses such an approval when it reads the request; pass
`--posture pqReady` to approve one. `enroll --key-exchange legacy|pq`
chooses how the enrollment's symmetric key travels, for the approver that
will pick the request up; `pq` needs `--posture pqReady` or `pqActive`, since
an rsa2048 enrollment with the pq key exchange is refused.

`--kems` names the KEMs a command's client mints keys for and seals to,
preferred first, from `x-wing` and `ml-kem-1024` (`xwing` is read as
`x-wing`); an enrollment request advertises a key for the first. Naming them
narrows sealing too: a peer offering none of them is refused. At a
post-quantum posture, a command's client adds a key for each KEM the list
names that its enrollment lacks, and retires none. At the legacy posture,
`--kems` changes nothing for a keyfile holding no post-quantum keys. Unset, the
posture's own lists apply.

On an atSign that has published any namespace key, enroll a device with
`--posture pqReady` or above, so its approval conveys the namespace keys. A
device enrolled at the legacy key exchange whose app runs at pqReady or above
re-enrolls itself at its first start and asks the atSign's other enrollments
for those keys, which only an enrollment online at the time can answer; one
whose app runs legacy reads none of the atSign's post-quantum data. `approve`
warns when it approves such a request, and approves it as asked.

## APKAM enrollment

A new device / app authenticating as an existing atSign should go
through APKAM rather than asking the user for their master keys. The
worked example lives under [`example/bin/apkam_examples/`](example/bin/apkam_examples):

- [`apkam_enroll.dart`](example/bin/apkam_examples/apkam_enroll.dart) —
  the **new** device submits an enrollment request scoped to specific
  namespaces
- [`enroll_app_listen.dart`](example/bin/apkam_examples/enroll_app_listen.dart)
  — a device holding the master keys listens for and approves /
  denies incoming requests, through `client.enrollments`
- [`apkam_authenticate.dart`](example/bin/apkam_examples/apkam_authenticate.dart)
  — the new device authenticates with its newly-issued scoped keys

Full step-by-step walkthrough:
[`example/README.md`](example/README.md).

## Library usage

### A program's client: `CLIBase`

`CLIBase` turns the standard command-line flags into an online client:

```dart
import 'package:at_client_cli/at_client_cli.dart'; // the only SDK import

Future<void> main(List<String> args) async {
  final parser = CLIBase.createArgsParser(namespace: 'my_app');
  final AtClient client = (await CLIBase.fromCommandLineArgs(args,
          parser: parser,
          preference: AtClientPreference(posture: PqPosture.pqActive)))
      .atClient;
  // ...
  await client.stop();
}
```

`-a` names the atSign, `-k` its keyfile (`~/.atsign/keys/<atSign>_key.atKeys`
by default), `-r` the atDirectory, `-s` the local store and `-P` (or
`--pass-phrase-file`, a path or `-` for standard input) the keyfile's pass
phrase; `--help` lists the rest. Keys it cannot use (a keyfile that is
missing or cannot be read, names another atSign, or holds no credential or no
keypair it can sign with)
throw `AtKeysUnusableException` before anything connects, once it has said on
stderr what is wrong and what to do next. `fromCommandLineArgs` waits up to
`--max-connect-attempts` tries, 3 seconds apart, for the client to come
online. Otherwise it stops the client and throws:

- `AtCredentialRefusedException` when the atServer refuses the keys, naming
  the cause, and saying when the enrollment awaits approval or was denied;
- `AtEnrollmentDeniedException` or `AtEnrollmentExpiredException`, both
  `AtEnrollmentException`s, when the enrollment request the keyfile holds is
  denied or expires, removing its keys or, when the keyfile cannot be
  written, saying in their message that the keys stay;
- a plain `AtEnrollmentException` when the atServer keeps answering the wait
  for approval with neither a decision nor "not yet", keeping the request for
  the next run;
- whatever fetching or decrypting the keys threw when the request was
  approved but its keys could not be collected, keeping the request: an
  `AtException` such as `AtLookUpException` for an error reply or none,
  errors such as `FormatException` or `ArgumentError` for a reply that does
  not parse or decrypt, and a plain `AtEnrollmentException` only when no
  conveyed key decrypts them. The request may already be approved, so run
  again rather than cancel it;
- `SecondaryNotFoundException` when the atDirectory has no atServer for the
  Atsign;
- `SecondaryServerConnectivityException` when no atServer accepted or refused
  the keys in time (an outage, or a server error such as AT0011), the one a
  retry loop should catch.

A keyfile still holding only its enrollment request is resumed: the program
says it is waiting for approval of that enrollment, naming the
`at_activate cancel` command that gives the request up, waits as at_activate
does, and runs once it is approved. Ctrl-C while it waits keeps the request
for the next run.

Pass `preference:` an `AtClientPreference` to set anything the flags do not.
Its `atClientParticulars.appName` and `appVersion` name your program to the
atServer on every connection that authenticates; a client that names nothing
is named after its program file, and logs a warning when it starts.

### The lifecycle verbs, with `CliKeys`

A program that does not take `CLIBase`'s flags calls at_client's verbs
itself. The one import carries them, since at_client_cli re-exports
at_client's native API, its storage backends and mixins, the registrar and
the logging handlers. `CliKeys` gives the verbs the keyfile and store a command-line
program keeps. Unless it sets `AtSignLogger.root_level`, such a program logs
only the SDK's warnings, to stdout;
`AtSignLogger.defaultLoggingHandler = StdErrLoggingHandler()` sends them to
stderr:

```dart
import 'package:at_client_cli/at_client_cli.dart';

final preference = AtClientPreference(posture: PqPosture.pqActive)..namespace = 'my_app';
final keys = CliKeys.fileFor('@alice');       // ~/.atsign/keys/@alice_key.atKeys
final storage = CliKeys.storageFor('@alice', program: 'my_app');
final lookUps = secureSocketLookUps();
final atDirectory =
    CacheableSecondaryAddressFinder(preference.rootDomain, preference.rootPort);
```

`CliKeys.fileFor` takes a `path` and a `passPhrase`; `CliKeys.storageFor`
puts the store at `~/.atsign/storage/<atSign>/<program>/<id>`, `single` when no
`id` is given, where `CLIBase` keeps it for that namespace, or at `path`, and
the client closes it when it stops. `lookUps` builds every connection the
client opens, and
`secureSocketLookUps()` is the one `CLIBase` uses, TLS on TCP; `lookUpsFor(rootDomain)`
is deprecated and returns it. When the root domain names a proxy (`proxy:host:port`), at_lookup
sends `from:<atSign>` first on every connection so the proxy can route it.

`at_activate`'s `onboard` and `enroll` share one local store per atSign, under
`~/.atsign/storage/<atSign>/at_activate/`, so running two of them at once for
the same atSign is not supported: the second fails when it opens the store.

Activate a new atSign with its CRAM secret (or run `at_activate onboard`
without `-c`, which fetches one from the registrar against an emailed
verification code):

```dart
final owner = await Atsign('@alice').activate(
    cramSecret: secret, keys: keys, preference: preference, storage: storage,
    lookUps: lookUps, secondaryAddressFinder: atDirectory);
```

Open a client on keys already held. It comes back online, offline or
refused, and `connection` says which:

```dart
final client = await Atsign('@alice').open(
    keys: keys, preference: preference, storage: storage,
    lookUps: lookUps, secondaryAddressFinder: atDirectory);
print(client.connection.current);
```

Enrol a new device, quoting a passcode an enrolled client issued, and wait
for that client to approve. The keyfile is the resume record: a request
already in it is picked up by `resumeEnrollment` rather than repeated.

```dart
final deviceKeys = CliKeys.fileFor('@alice', path: 'my_app_laptop.atKeys');
final pending = await Atsign('@alice').enroll(
    otp: otp, app: 'my_app', device: 'laptop',
    namespaces: {'my_app': 'rw'}, keys: deviceKeys, preference: preference,
    lookUps: lookUps, secondaryAddressFinder: atDirectory);
final enrolled = await pending.client(preference,
    storage: CliKeys.storageFor('@alice',
        program: 'my_app', id: pending.enrollmentId));
```

The approving side, on an enrolled client:

```dart
for (final request in await owner.enrollments.pending()) {
  await owner.enrollments.approve(request.enrollmentId!);
}
final passcode = await owner.enrollments.otp();
```

Worked examples covering each flow are in [`example/bin/`](example/bin).

### Embedding at_activate

A program that ships at_activate's commands under its own name runs
`AtActivate.main(args, program: 'my_tool', programVersion: '1.2.3')`, so
every connection its commands authenticate names `my_tool` at `1.2.3`
rather than at_activate, and every `Version:` line reads
`Version: 1.2.3 (at_client_cli <version>)`. With no `programVersion`, every
`Version:` line shows at_client_cli's version alone and the connections name
`unknown`.

It can also give the posture and KEMs its commands run at when `--posture`
and `--kems` are unset, a KEM those default KEMs and every `--kems` list must
hold (given only with default KEMs), and commands of
its own, which take the arguments every command shares and open a client as
at_activate's own commands do:

```dart
Future<void> main(List<String> args) async => exit(await AtActivate.main(args,
    program: 'my_tool',
    programVersion: '1.2.3',
    defaultPosture: PqPosture.pqActive,
    defaultKems: [SecretSharingAlgos.mlKem1024, SecretSharingAlgos.xWing],
    requiredKem: SecretSharingAlgos.mlKem1024,
    commands: [
      AtActivateCommand('grants',
          usage: 'Prints the namespaces this keyfile may use.',
          run: (args, open) async {
        final client = await open(waitForPqStartup: false);
        print((await client.ownGrants()).namespaces);
        return 0;
      }),
    ]));
```

A command that needs the grants of its keyfile's credential, and not a
client, is added with `AtActivateCommand.inRun`. Its function is handed an
`AtActivateRun`: the same arguments, the same opener, and `grantsHeld()`,
which answers as `Atsign.grantsHeldBy` does, through the program's
connections, and writes nothing:

```dart
AtActivateCommand.inRun('grants',
    usage: 'Prints the namespaces this keyfile may use.', run: (run) async {
  await AuthCliArgs.passPhraseIn(run.args);
  print((await run.grantsHeld()).namespaces);
  return 0;
}),
```

Primary keys and keys that record their grants answer with no connection;
otherwise one connection to the atServer is made, found through the
program's atDirectory when its `AtActivateConnections` gave one, else the one
the command line names, and closed. It is one attempt:
`--max-connect-attempts` does not apply to it. Each call reads afresh. A
command awaits the future it returns, or first awaits
`AuthCliArgs.passPhraseIn(run.args)` as the snippet above does: the call reads
the pass phrase, unless the command read it already, so at a terminal it can
show a hidden prompt, and a run that ends while that prompt is waiting leaves
it waiting with the terminal not echoing. A failure of a future the command
did not await is not reported and does not change the exit code, and its
connection is not cut short when the run ends, so a program that returns from
`main` without calling `exit` stays alive until the ask finishes or times out.

at_activate reads no pass phrase before the command is called. Reading the
keyfile's pass phrase from standard input, when that is not a terminal,
blocks the program, so no signal handler runs during it. A command that
watches signals first calls `await AuthCliArgs.passPhraseIn(run.args)`, as
the snippet above does, before it subscribes: that reads the pass phrase
once for the run, by the route the command line names, so once it has
returned `open` and `grantsHeld()` read nothing more; a read that failed is
not remembered. An interrupt during the read ends the process: by
at_activate's prompt handler, which restores the terminal and exits 130, while
a hidden prompt is showing, and otherwise, in any other blocking read, as it
does any program with no handler. The prompt is hidden at a terminal for an
encrypted keyfile with no route named, and for `--pass-phrase-file -` with any
keyfile. A command made with the plain `AtActivateCommand` constructor is run
as it always was.

A client the opener opens runs at the posture it names, or at the posture in
force when it names none; `--kems` or the program's default KEMs apply to it
either way. A client
opens in the namespace the opener is given, none when it is given none, and
its post-quantum startup acts in that namespace; with none, the startup steps
that act in a namespace, such as offering and requesting the signing root's
private key, are skipped. at_activate stops every client the opener opened
once the command ends; a command stops one itself before opening another for
the same Atsign. Each client `createAtClient` or the opener opens keeps its
store in memory, so nothing is written to disk, and syncs nothing: a command
reads and writes with `useRemoteAtServer: true`.

A program's tests can run at_activate's commands, its own included, against
an atServer of the test's: pass `AtActivate.main` an
`AtActivateConnections`. Every connection to an atServer is
then built by its `lookUps` and every atServer address asked of its
`atDirectory`, and its optional `storage` gives each client's store. `onboard`
given no CRAM secret still asks the registrar for one, so a test passes `-c`.
A test that replaces standard input answers `hasTerminal`, and `echoMode`
when it says there is a terminal: at_activate reads them to decide whether to
ask for a secret.

## Moving from at_onboarding_cli and at_cli_commons

[Upgrading to at_client 4.0](https://github.com/atsign-foundation/at_client_sdk/blob/trunk/docs/upgrade-to-4.md) takes a program through the whole move, at_client included; this section covers this package's own changes.

at_client_cli carries both packages' code. Their last majors,
at_onboarding_cli 2.0.0 and at_cli_commons 4.0.0, re-export it under a
deprecated library and keep the `at_activate` and `at_register` executables,
so `dart pub global activate at_onboarding_cli` still installs working tools.
A program that used `AtOnboardingService`, `AtOnboardingPreference` or the
helpers below changes code at the bump; one that used only `CLIBase` and the
path helpers changes its dependency and import. The `.atKeys` file
at_onboarding_cli 1.x wrote is read unchanged.

| at_onboarding_cli 1.x, at_cli_commons 3.x                                                       | at_client_cli 1.0                                                                                                                                                       |
| ------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `package:at_onboarding_cli/at_onboarding_cli.dart`, `package:at_cli_commons/at_cli_commons.dart` | `package:at_client_cli/at_client_cli.dart`                                                                                                                              |
| `dart pub global activate at_onboarding_cli`                                                     | `dart pub global activate at_client_cli`; the old command still installs the same tools                                                                                 |
| `CLIBase(..., preference: AtOnboardingPreference())`                                             | unchanged, except that `preference:` takes an `AtClientPreference`                                                                                                      |
| `CLIBase` on a refused first open, `AtOpenRefusedException`                                      | `AtCredentialRefusedException` for every refusal; `SecondaryNotFoundException` for an atSign the atDirectory does not know; `SecondaryServerConnectivityException` only when no atServer accepted or refused the keys (an outage, or, with at_client 4.1.0, a server error such as AT0011) |
| `AtOnboardingServiceImpl(atSign, pref).authenticate()`, then `.atClient`                         | `CLIBase.fromCommandLineArgs(...)`, or `Atsign(atSign).open(...)` with `CliKeys`                                                                                        |
| `.onboard()`                                                                                     | `Atsign(atSign).activate(...)`, or `at_activate onboard`                                                                                                                |
| `.enroll(...)`, `.sendEnrollRequest(...)`, `.awaitApproval(...)`, `.createAtKeysFile(...)`       | `Atsign(atSign).enroll(...)` and `PendingEnrollment.client(...)`; `Atsign.resumeEnrollment` picks a pending request up after a restart                                  |
| `.isOnboarded()`                                                                                 | `at_activate status`, or at_lookup's `checkAtSignServer`                                                                                                                |
| `.close()`                                                                                       | `atClient.stop()`                                                                                                                                                       |
| `.atLookUp`, `.atChops`, `.atAuth`, `.completeActivation()`, `.getAtClient()`                    | none; the client's own connection does what they exposed                                                                                                                |
| `AtOnboardingPreference`                                                                         | `AtClientPreference`; its `atKeysFilePath` and `passPhrase` are `CliKeys.fileFor(atSign, path: ..., passPhrase: ...)`, its `storagePath` is `CliKeys.storageFor(...)`. With no `path`, `storageFor` opens a new store at `~/.atsign/storage/<atSign>/<program>/single`, not the old `~/.atsign/at_onboarding_cli/storage/<atSign>/hive`; pass that directory as `path` to keep using the old store |
| `AtOnboardingPreference()..signingAlgoType = ...`                                                | `AtClientPreference(posture: ..., authenticationKeyAlgorithm: ...)`, fixed at construction                                                                              |
| `createAtClient(...)`                                                                            | `createAtClient(...)`, unchanged: the same parameters, and the client at_activate's commands open                                                                       |
| `OnboardingUtil`                                                                                 | `at_activate onboard` fetches a CRAM secret, and `at_register` a free atSign, each with the registrar API key in `AT_REGISTRAR_API_KEY` when it is set, or a built-in one |
| `AuthKeyType`                                                                                    | none: read a keyfile with `CliKeys.fileFor(atSign).read(atSign)`                                                                                                        |
| `MySyncProgressListener`                                                                         | a `SyncProgressListener` of the program's own                                                                                                                           |
| `package:at_onboarding_cli/src/activate_cli/activate_cli.dart`                                   | `AtActivate.main(args)`, or the `at_activate` executable                                                                                                                |
| `AtOnboardingException` and its subclasses                                                       | `AtClientException`, which they extended                                                                                                                                |
| `at_activate -a @alice -c <secret>` (no command)                                                 | `at_activate onboard -a @alice -c <secret>`; an invocation naming no command still runs `onboard`, with a deprecation warning                                           |
| `CLIBase`'s `-d`/`--legacy-root-domain`, and `createArgsParser(addLegacyRootDomainArg: ...)`     | `-r`/`--root-server`; the option and the parameter are gone, and `at_activate`'s `-d` is still the device name                                                          |
| `--hashingAlgoType`                                                                              | gone; it did nothing                                                                                                                                                    |
| (no signing-algorithm flag)                                                                      | `--posture legacy\|pqReady\|pqActive` on every command; `enroll --key-exchange legacy\|pq` for how the enrollment's key travels                                          |
| the `*.enrollment.checkpoint` file                                                               | gone; the keyfile holds the pending keys                                                                                                                                |
| at_activate's store under `~/.atsign/at_onboarding_cli/storage/`                                 | under `~/.atsign/storage/<atSign>/at_activate/`, started afresh; the keys, in the keyfile, are untouched                                                               |
| the keyfile `onboard` writes                                                                     | at_auth's own document: the self-encryption key is no longer duplicated under the atSign, and a passphrase-protected file uses a salted envelope that 1.x tooling cannot read |

## Where to go next

- [`at_auth`](../at_auth) — the keyfile format and key stores, and the
  protocol layer under at_client
- [`at_client_flutter`](../at_client_flutter) — the Flutter-UI
  equivalent of this package
- [`at_client_skills`' package map](../at_client_skills/skills/at_client_skills-sdk/references/06-package-map.md)
  — which SDK package a program of each kind imports

## Open source usage and contributions

BSD3-licensed. See [`CONTRIBUTING.md`](../../CONTRIBUTING.md) for
guidance on setting up tools, running tests, and raising a PR.
