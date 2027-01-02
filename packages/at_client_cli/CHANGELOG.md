## 1.4.1

- feat: `at_activate approve` and `auto` print the namespaces a request asks
  for before approving it.
- feat: `at_activate approve` and `auto` take `--namespaces <ns:rw,...>` and
  leave pending any request that asks for more than the list, or names no
  namespaces; `approve -i` then exits 1. A name in the list matches that
  namespace exactly, and `*` does not cover `__manage`.
- fix: `at_activate auto` approves one request at a time, so requests that
  arrive together no longer take it past its `--limit`. An approval the
  atServer made counts towards the limit when its key package does not verify.
- fix: `at_activate approve` and `auto --approve-existing` go on to the
  remaining requests when one request's key package does not verify. `approve`
  still ends with an error.

## 1.4.0

- feat: a command added with `AtActivateCommand.inRun` is handed an
  `AtActivateRun`, whose `grantsHeld()` answers the keyfile's grants without
  opening a client. Requires `at_client` 4.7.0 or later.
- fix: two reads of the same secret started together at a terminal share one
  hidden prompt.
- fix: in an `at_activate interactive` session at a terminal, a failed command
  or a mistyped option no longer ends the session. A session fed from a pipe or
  a file stops at the first line that fails and exits 1.
- fix: `at_activate spp` with a passcode it does not accept is reported as an
  argument error.

## 1.3.0

- fix: requires `at_client` 4.6.0 or later, so a command's client adds the
  KEM keys its list names and never retires one at start-up.
- fix: `AuthCliArgs.postureForApprover` is deprecated. at_activate's commands
  no longer call it, and it ignores a program's default posture and `--kems`;
  use `AtActivate.main`'s `defaultPosture`, or
  `AuthCliArgs.postureIn(results) ?? AtClientPreference().posture` for the
  same value.
- feat: `at_activate` takes the enrollment passcode, semi-permanent passcode,
  CRAM secret and keyfile pass phrase from a file or standard input
  (`--passcode-file`, `--spp-file`, `--cramkey-file`, `--pass-phrase-file`),
  so they stay off the command line; `CLIBase` takes `--pass-phrase-file`.
- feat: at a terminal, `at_activate` asks for a passcode or an encrypted
  keyfile's pass phrase it was not given, with the input hidden.
- feat: `at_activate enroll` and `at_activate spp` no longer require `-s`.
- fix: when standard input ends, `at_activate onboard` no longer loops at
  the key-backup question, and says the input ended at the emailed
  verification code; `--cramkey-file` skips that question as `-c` does.
- fix: `at_register` exits 6 with a message, not a stack trace, when
  standard input ends at the verification code prompt.
- feat: a program running at_activate as its own, through `AtActivate.main`,
  can set the posture and KEMs its commands default to, require a KEM, and
  add commands of its own (`AtActivateCommand`), whose clients at_activate
  stops when the command ends, as at_activate's own commands now do; its
  `Version:` lines name its version beside at_client_cli's.
- feat: `at_activate --kems` chooses the KEMs a command's client mints keys
  for and seals to; a bad `--kems` makes any command exit 1.
- feat: `AtActivateConnections` chooses where an `AtActivate.main` run, its
  commands and a program's own, connect and keep their stores, so a test can
  point it at its own atServer.
- fix: `at_activate help` lists the arguments common to all commands, as
  `--help` does.
- feat: `awaitStartupTail` is exported, so a program's own command can wait
  for its client's post-quantum startup.
- fix: `at_activate enroll --namespaces sshnp:rw,sshrvd` says `sshrvd` names
  no access, where it said only "Invalid value"; an item with an empty
  namespace or access, or more than one colon, is refused the same way.
- feat: `AuthCliArgs.argNameKems` names the `--kems` option.
- fix: `at_activate otp` exits 1 when its request fails, where it exited 0
  and printed no passcode; in `interactive` that ends the session, as a
  failed `spp` does.
- fix: an `--expiry` that is not a duration, such as `2h30m` for `2h,30m`, is
  refused by name, where it ended with "Invalid duration format". It must
  be whole milliseconds, at least 1ms; `enroll` also takes `0s`, for keys
  that never expire.
- fix: `createAtClient`, and at_activate's commands other than `onboard` and
  `enroll`, keep their store in memory instead of making one on disk, under
  `~/.atsign/storage/<atSign>/at_activate/` (or in `TEMP` on Windows), that
  nothing read again.

## 1.2.1

- fix: requires `at_chops` 3.10.0 or later.
- fix: `at_activate enroll` on a keyfile already enrolled under the same app,
  device and namespaces says when an `--expiry` or `--key-exchange` you typed
  was ignored, and how to use it: enroll with a new keyfile (-k) and device
  name (-d).
- fix: `at_activate enroll` on a keyfile whose keys are recorded under other
  names now says which app, device and namespaces they are recorded under,
  and how to go on: run again with those values, or use a new keyfile (-k),
  with another device name (-d) when the app and device are the same.
- fix: `at_activate enroll` resuming a request filed with other namespaces
  says which namespaces it was filed with.

## 1.2.0

- feat: `at_activate enroll` run again on a keyfile whose enrollment has
  completed, for the same app, device and namespaces, confirms it with the
  atServer and exits 0.
- feat: `at_activate enroll --approval-timeout 5m` stops waiting for the
  approval after that long and exits 75; the same command run again goes on
  waiting.
- feat: `at_activate enroll` exits 75, saying to run it again, when its
  atServer cannot be reached while it waits for the approval or confirms
  live keys.
- chore: needs at_client 4.5.0 and at_auth 4.2.0.

## 1.1.0

No code change since 1.1.0-rc.1, which lists every change. What changes for
a program upgrading from 1.0.0:

- feat: `at_activate cancel -a <atSign> -k <keyfile>` gives up the pending
  enrollment request a keyfile holds, and at_activate and `CLIBase` programs
  name that command wherever they wait on one. A `switch` over
  `AuthCliCommand` needs a `cancel` case.
- fix: `CLIBase` (for a missing keyfile) and `createAtClient` (for keys it
  cannot use) throw `AtKeysUnusableException`, which is neither an
  `ArgumentError` nor an `UnAuthenticatedException`; catch it for those cases.
- fix: a `CLIBase` program whose enrollment request is denied ends with
  `AtEnrollmentDeniedException`, and one whose request has expired with
  `AtEnrollmentExpiredException`.
- fix: a `CLIBase` program whose atServer answers its PKAM with a server
  error, such as AT0011, retries as for an atServer not reached, and ends
  with `SecondaryServerConnectivityException`.
- fix: `proxyLookUps()` and `lookUpsFor()` are deprecated for
  `secureSocketLookUps()`. at_lookup now sends a proxy's `from:<atSign>`
  itself, for a `proxy:<host>` root domain only, so a caller that reached a
  proxy without one must make it the root.
- feat: `at_activate` and `at_register` name themselves and their version on
  every `from:`. `createAtClient` takes `appName` and `appVersion`, and
  `AtActivate.main` takes `program` and `programVersion`, to name yours.
- fix: at_activate and `CLIBase` programs report a keys problem once, naming
  the keyfile and the next step, and `at_activate enroll` resumes the request
  its keyfile already holds.
- fix: `at_activate auto_approve` acts only on requests from its own Atsign.
- feat: `package:at_client_cli/testing.dart` re-exports at_client's
  experimental `TestEnvelopeSigner`.
- build: requires at_client 4.1.0, at_auth 4.1.0, at_lookup 4.1.0 and
  at_commons 5.26.0.

## 1.1.0-rc.1

- feat: `at_activate cancel -a <atSign> -k <keyfile>` gives up the pending
  enrollment request the keyfile holds, removing its keys; the request stays
  on the atServer for the Atsign's manager to deny. A keyfile holding live
  keys is refused. A `switch` over `AuthCliCommand` needs a `cancel` case.
- feat: a `CLIBase` program waiting on its keyfile's pending request,
  `at_activate enroll` waiting on the request it filed or resumed, and
  at_activate's report of such a keyfile, name the `at_activate cancel`
  command that gives it up, quoting the keyfile's path where a shell needs
  it, with `-P <passphrase>` when the keyfile was opened with one.
- fix: `at_activate cancel` and `enroll` say what is wrong with a keyfile
  they cannot read, or one recorded for another Atsign, and `enroll` no
  longer waits on that other Atsign's request.
- fix: at_activate and programs built on `CLIBase` name the keyfile as "the
  AtKeys store (<path>)" when its keys cannot be read for a reason other
  than a wrong or missing passphrase, hold no keypair to authenticate with,
  or are recorded for another Atsign.
- fix: `at_activate list`, `approve` and `auto` show the ids, statuses,
  names and namespaces a request carries, and the keys and senders `auto`
  names as it passes a notification over, with their control characters
  escaped.
- fix: `at_activate enroll`'s resume message shows the enrollment id and the
  names a keyfile records with their control characters escaped.
- fix: `at_activate enroll` resumes the request its keyfile already holds,
  even one filed under another app or device name, and says which names
  the request records.
- feat: `at_activate` and `at_register` name themselves, at at_client_cli's
  version, on every `from:` their clients send to authenticate, and
  `createAtClient` takes optional `appName` and `appVersion` to name yours.
- feat: `AtActivate.main` takes optional `program` and `programVersion`, so a
  program that runs at_activate names itself and its version on every
  `from:` in place of at_activate's. With no `programVersion`, the version
  named is `unknown`.
- feat: `package:at_client_cli/testing.dart` re-exports at_client's
  experimental `TestEnvelopeSigner`, for tests that verify signed envelopes.
- chore: requires at_client 4.1.0-rc.1, at_auth 4.1.0-rc.1 and at_commons 5.26.0.
- fix: `at_activate auto_approve` acts only on requests from its own atSign.
- fix: `at_activate status` asks the atDirectory once, prints no posture
  notice, and says a refused atServer connection is unreachable rather than
  an unexpected failure (it still returns 2).
- fix: a `CLIBase` program whose atServer answers its PKAM with a server
  error, such as AT0011, or with no challenge to sign, retries as it does
  for an atServer not reached, and ends with
  `SecondaryServerConnectivityException`, not `AtCredentialRefusedException`.
- fix: a `CLIBase` program whose enrollment request is denied ends with
  `AtEnrollmentDeniedException`, and one whose request has expired with
  `AtEnrollmentExpiredException`, both `AtEnrollmentException`s, and either
  removes the request's keys or, when the keyfile cannot be written, says in
  its message that they stay. A wait for approval that ends on any other
  refusal keeps the request for the next run, even when the atServer's text
  says "denied".
- docs: `CLIBase`'s dartdoc and the README say that an approval whose keys
  cannot be fetched or decrypted ends with whatever doing so threw, mostly
  not an `AtEnrollmentException`, keeping the request.
- fix: a proxy root's `from:<atSign>` comes from at_lookup 4.1.0-rc.1, which sends
  it itself, and only for a `proxy:<host>` root domain. `proxyLookUps()` and
  `lookUpsFor()` are deprecated for `secureSocketLookUps()`; a caller that
  reached a proxy without a `proxy:<host>` root must make it the root.
  Requires at_lookup 4.1.0-rc.1.
- fix: at_activate and programs built on `CLIBase` report a keys problem
  once, naming the keyfile and the next step to take where there is one.
- feat: when an Atsign's keys are absent, at_activate looks up its public
  key, for up to 5 seconds, to say whether to activate it or enroll this
  machine. The activate command it gives, and the one programs built on
  `CLIBase` give, names the root they were given with `-r`, and a lookup
  still running after 5 seconds is stopped, closing its connection.
- fix: a passphrase-protected keyfile is reported as having a wrong or
  missing passphrase only when the passphrase was refused; any other reason
  it cannot be opened, such as an envelope version this build has no code
  for, is reported as itself.
- fix: at_activate and programs built on `CLIBase` name the keyfile that
  holds no credential; at_activate also names one holding only a pending
  enrollment request, and says to run the enroll command again once the
  request is approved.
- fix: `CLIBase` (for a missing keyfile) and `createAtClient` (for keys it
  cannot use) throw `AtKeysUnusableException`, which is neither an
  `ArgumentError` nor an `UnAuthenticatedException`; catch it for those cases.

## 1.0.0

- docs: [Upgrading to at_client 4.0](https://github.com/atsign-foundation/at_client_sdk/blob/trunk/docs/upgrade-to-4.md) takes an app from at_client 3 to 4.
- feat: `at_activate approve` warns when it approves a request made at the
  legacy key exchange on an atSign that publishes a namespace key: the
  approval conveys none of the atSign's namespace keys, and revoking it with
  the `at_activate revoke` command it prints and requesting again at
  `--posture pqReady` conveys them.
- feat: a `CLIBase` program that cannot reach the atServer names the
  atDirectory address and what failed.
- feat: a `CLIBase` program whose keyfile holds no credential, as a denial,
  a cancel or an expiry leaves it, says so on stderr and stops at once.
- feat: a `CLIBase` program shows the SDK's warnings on stderr by default,
  such as a notification it could not decrypt; `-v` shows the rest.
- feat: `at_register`, and `at_activate onboard` without `-c`, ask the
  registrar with the API key in `AT_REGISTRAR_API_KEY` when it is set, and
  otherwise with a built-in key, so both work without it. A key that is set
  but holds a character an HTTP header cannot carry is refused before
  anything is sent.
- feat: a program built on `CLIBase` whose keyfile still holds only its
  enrollment request waits for the approval, as at_activate does, and then
  runs, rather than throwing.
- feat: instances of a program that share a keyfile opened through
  `CliKeys.fileFor`, as `CLIBase` opens it, retrofit it one at a time.
- feat: at_client_cli is at_onboarding_cli and at_cli_commons in one package:
  `CLIBase`, the at_activate and at_register tools, and the library behind
  them. `AtActivate.main` and `AtRegister.main` run the tools inside another
  program.
- feat: `package:at_client_cli/at_client_cli.dart` is the only SDK import a
  command-line program needs: it re-exports at_client's native API, the Hive,
  SQLite and in-memory stores, at_client's mixins (`AtClientInvitations`,
  `EnrollmentUpdater`), `RegistrarService` and the io logging handlers.
- feat: `CliKeys.fileFor` and `CliKeys.storageFor` are the keyfile and local
  store a command-line program keeps for an atSign, ready for at_client's
  `Atsign.activate`, `open` and `enroll`.
- feat: `lookUpsFor(rootDomain)` gives a program that opens its own client
  the connections `CLIBase` makes, through a proxy when the root domain names
  one (`proxy:host:port`).
- feat: `createAtClient` opens a command's client from its keyfile, syncing
  nothing, as at_activate's commands do. It takes at_onboarding_cli
  2.0.0-rc8's parameters, so a program that called it there compiles
  unchanged.
- breaking: `AtOnboardingService`, `AtOnboardingPreference`,
  `OnboardingUtil`, `AuthKeyType`, `MySyncProgressListener`,
  `EnrollmentDetails`, `PrintAllArgParserUsage` and the
  `AtOnboardingException` family are not carried over. A program opens its
  client with `CLIBase` or `Atsign.open`; the README's migration table names
  what replaces each.
- breaking: `CLIBase`'s `preference` is an `AtClientPreference`.
- breaking: `CLIBase` takes no `-d`/`--legacy-root-domain`, so use
  `-r`/`--root-server`, and `CLIBase.createArgsParser` and
  `fromCommandLineArgs` take no `addLegacyRootDomainArg`. `at_activate`'s
  `-d` is still the device name. The tools take no `--hashingAlgoType`,
  which did nothing.
- breaking: `CLIBase` takes no `downloadDir`, which nothing read.
- breaking: `CLIBase` throws `AtCredentialRefusedException` for every
  refusal and `SecondaryNotFoundException` for an atSign the atDirectory does
  not know; `SecondaryServerConnectivityException` now means only an outage.
- fix: on Windows, `standardAtClientStorageDir` returns its directory under
  `TEMP` rather than overflowing the stack.
- fix: `at_activate auto` goes on listening after an enrollment request it
  cannot read or act on, which it reports on stderr, until it has approved as
  many as it was asked to.
- fix: with debug logging on, a registrar request is logged by its URL and
  response status, never by its body.
- fix: `RegistrationFlow.start`, and so `Register.main`, throw an
  `AtClientException` when the registrar refuses a step.
- fix: at_activate's `--mca` sets how many times a command tries to connect,
  three seconds apart; the default of 10 waits about 30 seconds.
- fix: at_register exits with at_activate's non-zero code, instead of 0,
  when the activation after registration fails.
- fix: at_register confirms a verification code the registrar accepts with a
  follow-up at once, so the third code accepted still gets the CRAM key. A
  registrar that asks again to confirm a confirmed code ends the registration
  with exit 4.
- fix: the at_activate Dockerfile builds from the repo root on Dart 3.
- fix: at_register exits 5, not 4, after three refused verification codes,
  and asks for no fourth code.
