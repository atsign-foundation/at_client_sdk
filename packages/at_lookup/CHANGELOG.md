## 4.3.1

- fix: `executeVerb` given a builder type it has no way to send throws an
  `AtLookUpException` with code `AT0022` naming the type, where it threw
  `AT0014`, "Request timed out".

## 4.3.0

- fix: a command sent while a reply nobody has read is still queued closes
  the connection and is not written, so the caller reconnects instead of
  reading a reply that belongs to another command. `executeCommand` throws
  `ConnectionInvalidException`; `executeVerb` throws an `AtLookUpException`
  whose `cause` is that `ConnectionInvalidException`.

- fix: a browser `wss` connect first sends an HTTPS pre-flight request to the
  atServer's origin, waiting at most 2 seconds (or half of a caller timeout)
  for it, because Chromium cancels a cold WebSocket handshake to a TLS listener
  that asks for a client certificate but opens it once any HTTPS request to
  that origin has been answered with "no certificate".
- fix: a browser WebSocket connect that fails to open is retried on a fresh
  socket: three attempts of 3 seconds each, with pauses of 0.5 seconds and then
  1 second. The attempts and pauses take 10.5 seconds, plus up to 2 seconds of
  pre-flight wait, so a dead server fails within 12.5 seconds. An `error`, a
  `close` before open and an attempt not opening within 3 seconds are retried,
  a URL the browser refuses fails at once, and closing the lookup ends the
  ladder at once with no further socket. A connect given no timeout is
  bounded, as before, by the network default
  (`AtClientPreference.networkTimeout`) across the whole ladder.
  `WebSocketTransport.flush` on a destroyed or peer-closed transport throws
  `AtIOException` even with nothing buffered.

## 4.2.0

- feat: `AtLookUpException.isErrorReply` tells the atServer's `error:` reply
  naming a code, to the command a lookup sent, from any other failure, such
  as a proxy refusing the connection. A caller building one itself uses
  `AtLookUpException.errorReply`.

## 4.1.0

No code change since 4.1.0-rc.1, which lists every change. What changes for
an app upgrading from 4.0.0:

- feat: a lookup built with a `proxy:<host>` root domain sends
  `from:<atSign>` first on each connection it opens. A caller that sent it
  from its own `onConnect` for such a root must stop, or the proxy is sent it
  twice.
- feat: after the atServer turns a notification reconnect away,
  reconnecting carries on, waiting longer after each such answer, up to 5
  minutes between attempts, and `notificationRefusals` carries an
  `UnAuthenticatedException` for each. An implementer of `AtLookupMuxable`
  adds the `notificationRefusals` getter.
- feat: `errorResponseCode` and `errorResponseException` read an atServer's
  `error:` reply, and `AtLookUpException.cause` holds the failure
  `executeVerb` wrapped.
- fix: an `error:<code>:<text>` reply throws an `AtLookUpException` with that
  code and text, as the dash and JSON forms do, and `executeVerb` wraps any
  `UnAuthenticatedException` as an `AtLookUpException` with code `AT0401`.
- fix: a `proxy:<host>` root naming a bracketed IPv6 literal, such as
  `proxy:[::1]`, reaches that address over TLS.

## 4.1.0-rc.1
- feat: `errorResponseCode` reads the code an atServer's `error:` reply
  names, in any form, and `errorResponseException` the exception a lookup
  throws for that reply.
- feat: `AtLookUpException.cause` holds the failure `executeVerb` wrapped.
- feat: a lookup built with a `proxy:<host>` root domain sends
  `from:<atSign>` first on each connection it opens, ahead of any
  `onConnect`, as it already resolves every atSign to the proxy. A caller that
  sent `from:<atSign>` from its own `onConnect` for such a root must stop, or
  the proxy is sent it twice. An `error:` reply to it, a proxy that cannot
  route the atSign, closes the connection and fails the command with that
  error.
- fix: a `proxy:<host>` root naming a bracketed IPv6 literal, such as
  `proxy:[::1]`, reaches that address over TLS. It used to fail its lookup
  with a `FormatException`, and a TLS connect to `[::1]` failed its host
  lookup. Only brackets round an IPv6 address come off: `[zz]` or
  `[127.0.0.1]` is looked up as written, and fails.
- fix: `LookUpUtil.getSecondaryInfo` splits `host:port` on the last `:`, so
  `[::1]:8443` gives `[::1]` and `8443`. It used to split on every `:` and
  keep the first two parts, giving `[` and an empty port. `[::1]` with no
  port gives nothing.
- feat: after the atServer turns a notification reconnect away, answering
  without letting the client in, reconnecting carries on, waiting longer
  after each such answer, up to 5 minutes between attempts.
- feat: `notificationRefusals` carries an `UnAuthenticatedException` for
  each notification reconnect the atServer turns away; `notifications`
  carries no refusals, as in 4.0. An implementer of `AtLookupMuxable` adds
  the `notificationRefusals` getter.
- fix: an `error:<code>:<text>` reply throws an `AtLookUpException` with
  that code and text, as the dash and JSON forms do; a reply with no code at
  its head gives `AT0014`.
- fix: `executeVerb` wraps an `UnAuthenticatedException` of any subtype, such
  as one an authenticator throws, as an `AtLookUpException` with code
  `AT0401`, and `AtLookUpExceptionUtil.getErrorCode` returns an
  `AtLookUpException`'s own code.

## 4.0.0
- docs: [Upgrading to at_client 4.0](https://github.com/atsign-foundation/at_client_sdk/blob/trunk/docs/upgrade-to-4.md) takes an app from at_client 3 to 4.
- breaking: `AtLookupImpl`'s constructor is internal to at_lookup; build a
  lookup with `AtLookUp.withSecureSocket` or `withTransport`.
- feat: `package:at_lookup/at_lookup_web.dart` reaches an atServer from a
  browser: `webSocketLookUps()` finds it through the atDirectory over HTTPS
  and connects over `wss://`; `fixedAddressWebSocketLookUps(host:, port:)`
  connects every atSign to one atServer, for development.
- feat: `AtLookUp.withTransport` builds a lookup over any transport.
- fix: a closed connection is replaced on the next command rather than
  written to. Over TLS, a close the atServer makes while notifications are
  paused is seen once they resume.
- fix: every command an authenticator sends goes on the connection its
  authentication began on.
- fix: stopping notifications while they are starting no longer closes a
  connection the lookup has since logged in on, so the next command needs no
  second login.
- fix: nothing else goes out on a connection until its `onConnect` has
  finished, and a connection whose `onConnect` fails is closed, so the next
  call opens one and runs `onConnect` again.
- fix: in a browser, a connect to an atServer gives up after the network
  timeout, and closing a lookup stops a connect or atDirectory lookup still in
  progress.
- fix: an atDirectory answer longer than 512 bytes, or that is not a host
  name and a port, is refused, over TLS as in a browser, and over TLS the
  answer is read whole however it arrives. In a browser the atDirectory is
  asked for the atSign in its canonical form; over TLS an atSign holding a
  line feed is refused before any connection is made.
- fix: in a browser, an atServer address the WebSocket constructor refuses
  fails with `SecondaryConnectException`, as any other failure to connect does.
- fix: a command holding a line feed before its end is refused, and none of
  it is sent. `executeCommand` throws `IllegalArgumentException`, and
  `executeVerb` an `AtLookUpException` with code AT0022, before the lookup
  finds, connects to or logs in to the atServer; `AtCommandExecutor.sendSync`
  and `AtConnection.write` throw `IllegalArgumentException`.
- fix: a connection lost while authenticating is retried once on a fresh
  connection; a second loss fails with `ConnectionInvalidException`.
- fix: a lost connection fails a verb with `AT0004`, as other socket failures
  do.
- fix: setting `authenticator` takes effect on the next command that needs
  authentication, which logs in again with it rather than running on the
  previous authenticator's login.
- breaking: `AtLookUp.connection` is an `AtConnection?`.
- breaking: `CacheableSecondaryAddressFinder`, `SecureSocketUtil`,
  `SecondaryUrlFinder`, `SecondaryAddressCacheEntry` and
  `AtLookupSecureSocketFactory` now come from `at_lookup_io.dart`, not
  `at_lookup.dart`.
- feat: `FixedSecondaryAddressFinder` resolves every atSign to one fixed
  address.
- breaking: `AtLookupImpl` requires `secondaryAddressFinder` and
  `transportFactory`, and no longer takes `secureSocketConfig` — that now
  belongs to the transport factory. `AtLookUp.withSecureSocket` requires
  `secondaryAddressFinder` too. Native callers can use
  `secureSocketLookUps()` from `at_lookup_io.dart` instead.
- breaking: `AtLookupImpl.findSecondary` is removed. Use a
  `SecondaryAddressFinder`.
- breaking: `AtLookUp.withSecureSocket`, `withTransport`, `AtLookupImpl`,
  `secureSocketLookUps`, `webSocketLookUps` and `AtLookUpFactory` take no
  `clientConfig`; give it to at_auth's `authenticatorFor`, which sends it in
  `from:`.
- breaking: `MonitorClient` is removed. It has no replacement.
- breaking: `AtLookupTransport` takes a `transportFactory` (an
  `AtTransportFactory`) in place of `socketFactory` and `secureSocketConfig`;
  `secureSocketTransport(...)` callers are unaffected.
- breaking: `AtConnection` no longer exposes a socket. `getSocket()` is gone —
  read arriving bytes from `inbound`, write raw bytes with `add(List<int>)`,
  and `write(String)` returns a `Future`. A connection is built over an
  `AtTransport`, which an `AtTransportFactory` opens.
- breaking: `AtLookupImpl`'s `secureSocketFactory` is now `transportFactory`
  and takes an `AtTransportFactory`; `AtLookupSecureSocketListenerFactory` is
  now `AtLookupMessageListenerFactory`. Anything constructing an
  `OutboundConnectionImpl` itself changes with it, including code reaching
  `src/connection/` through `implementation_imports`.
- breaking: `AtLookUp`'s credential-ladder members (`atChops`, `enrollmentId`,
  `signingAlgoType`, `hashingAlgoType`, `authenticate_cram`, and
  `executeVerb`'s `sync` param) are removed. A connection's authenticated
  enrollment is `connection?.getMetaData()?.authenticatedAsEnrollmentId`.
- breaking: `AtLookUp`'s `update`, `lookup`, `plookup`, `llookup`, `delete`
  and `scan` are removed, with `AtLookupMuxable.readResponse`. Run a verb
  builder through `executeVerb` instead.
- breaking: `cramAuthenticate`, `authenticate(privateKey)` and the
  `privateKey` and `cramSecret` fields are removed. For CRAM, set
  `authenticator` to at_auth's `authenticatorForCramSecret(...)` and call
  `pkamAuthenticate()`.
- breaking: `atLookupOverSecureSocket` is removed. Use
  `AtLookUp.withSecureSocket` or `secureSocketLookUps()` with an
  authenticator.
- breaking: the `secondaryAddressFinder` setter is removed; pass the finder
  when the lookup is built.
- breaking: `pkamAuthenticate` takes no `enrollmentId`; the authenticator
  decides. `authenticatedAsEnrollmentId` names the enrollment the atServer
  accepted, after a reconnect too.
- breaking: a failed write throws `AtIOException` on every transport; catch
  it where you caught `SocketException`. `executeVerb` still reports it as
  `AT0004`.
- feat: `authenticator` and `stop()` are on `AtLookUp` itself, not only on
  `AtLookupMuxable`.
- fix: a `startNotifications` called while another is still starting joins
  it, so one `monitor:` goes out however many callers ask; a start after
  `stopNotifications` begins afresh.
- fix: the commands a lookup logs carry `***` in place of the passcode in
  `otp:put` and the `otp` an `enroll:` request carries.
- build: no longer depends on `at_chops`.

## 3.7.0

- feat: `AtLookUp.withSecureSocket(...)` creates a lookup from an
  `AtRootDomain`, an `authenticator` and an `AtLookupTransport`, and returns
  an `AtLookupMuxable`. `onConnect` runs on each new connection before
  anything else can use it, for a proxy, and a connection whose `onConnect`
  fails is closed.
- feat: `AtLookupMuxable` also carries the atServer's notifications, through
  `notifications`, `startNotifications` and `stopNotifications`;
  `notificationConnectionUp` says whether that connection is up, and
  `dropConnection` closes it and leaves the lookup usable.
- feat: `AtLookupMuxable.stop()` ends a lookup for good: work in flight fails
  with `StoppedException`, and so does every later call. `close()` still
  closes the connection, and the next call reconnects. (3.7.0-rc2 to rc4 had
  `close()` end the lookup for good; that is `stop()` now.)
- feat: an application can choose how a client's connections travel, through
  `AtLookUpFactory`; the TLS default, `secureSocketLookUps`, is in the new
  `package:at_lookup/at_lookup_io.dart`, which re-exports `at_lookup.dart`.
- feat: `AtAuthenticator` and `AtCommandExecutor` let a caller supply its own
  authentication.
- feat: `checkAtSignServer(lookUp, atSign)` reports whether an atSign is
  registered, whether its atServer answers and whether it is activated, with
  the cause of any failure.
- feat: a connection's metadata records when it authenticated, and the
  enrollment id the lookup was asked to authenticate as.
- feat: `BaseConnection.inbound` and `BaseConnection.add` read and write a
  connection's raw bytes.
- feat: `validatedFromChallenge` is public, so an authenticator built outside
  at_lookup refuses the same `from:` challenges.
- feat: while notifications are on, each heartbeat the atServer answers logs
  `Heartbeat OK: lastReceipt <time of the last notification>` at info.
- fix: a request in flight when its connection closes fails at once, instead
  of waiting for the response timeout: `executeCommand` throws a
  `ConnectionInvalidException` that says so, and `executeVerb` an
  `AtLookUpException` carrying it.
- fix: a TLS connect is bounded through the end of the handshake, so a peer
  that never finishes it no longer hangs the connect or keeps the process
  alive.
- fix: two authentications racing on one lookup no longer leave its verbs
  refused as unauthenticated, and a command after `close()` authenticates its
  new connection even when an authentication begun before finishes late.
- fix: a refused CRAM authentication's exception carries the atServer's
  response, and a response line starting `stream:` is refused as unexpected
  (AT0014).
- fix: `lookup(..., verifyData: true)` returns the value only when its
  signature verifies against the sharer's public key.
- fix: a command holding a line feed before its end is refused, and none of
  it is sent. `executeCommand` throws `IllegalArgumentException`, and
  `executeVerb` an `AtLookUpException` with code AT0022, before connecting or
  authenticating; `sendSync` and a connection's `write` throw
  `IllegalArgumentException`.
- perf: a response is read as soon as it arrives, rather than up to 10ms
  later.
- chore: opening and closing a connection log at finer rather than info.
- chore: a reply ends at its newline, as the atServer writes it, and a line
  that is no reply to anything closes the connection, so the next command
  opens a fresh one.
- chore: a read gives up after `AtNetworkTimeouts.defaultTimeout` (30 s unless
  set) with nothing arriving, rather than 10 s; a whole reply still has 90 s.
- chore: `SecureSocketUtil.createSecureSocket` returns at_lookup's own
  `SecureSocket`: `close()` flushes and then closes both directions, and
  `renegotiate()` throws `UnsupportedError`.
- deprecated, for removal in 4.0: `AtLookupImpl`'s constructor, in favour of
  `AtLookUp.withSecureSocket`; the credential members `atChops`,
  `signingAlgoType`, `hashingAlgoType` and `enrollmentId`, and
  `AtLookupImpl`'s `privateKey` and `cramSecret`, in favour of an
  `AtAuthenticator`; `executeVerb`'s `sync` parameter, which was never read;
  and `AtLookupMuxable.readResponse`, whose only use was the stream verb.
- deprecated, for removal in 4.0: `update`, `lookup`, `plookup`, `llookup`,
  `delete` and `scan`, in favour of `executeVerb` with the matching verb
  builder; `cramAuthenticate`, in favour of an `AtAuthenticator`;
  `MonitorClient`, in favour of `AtLookupMuxable`'s notifications; and
  `AtConnection.getSocket()`, in favour of `BaseConnection.inbound` and
  `add`.
- deprecated, for removal in 4.0: `AtLookupImpl.authenticate`,
  `pkamAuthenticate`'s `enrollmentId`, `AtLookupImpl.socketFactory` and
  setting `secondaryAddressFinder` on a built lookup, in favour of what the
  lookup is built with; and `AtLookupSecureSocketListenerFactory`, renamed
  `AtLookupMessageListenerFactory` in 4.0.0.
- build: requires `at_chops` ^3.6.0 and `at_commons` ^5.18.0.

## 3.6.1

- fix: strengthen the from challenge. A client now checks that a `from:`
  challenge has the shape an atServer issues — `_<uuid><atSign>:<uuid>`, and
  that the atSign it names is the one this client asked for — before signing
  it. Defensive in anticipation of broader use of the APKAM keypair in future.

## 3.6.0

- feat: `CacheableSecondaryAddressFinder` takes an optional `cacheDuration` to override the default 1-hour cache TTL.
- fix(deps): updated the `at_chops` constraint to `^3.3.0`, the actual minimum this package compiles against.
- refactor: route PKAM/CRAM signing + hashing through at_chops
  (`PkamSigningAlgo` / `SHA512HashingAlgo`); `crypton` and `crypto` are no
  longer imported anywhere in the package and have been dropped from
  `dependencies`. Byte-identical by construction.
- feat: bound network operations with a timeout so a dead network cannot hang
  the SDK. `SecureSocketUtil.createSecureSocket` now accepts an optional
  `timeout` (and honours `SecureSocketConfig.connectTimeout`), passing it to
  `SecureSocket.connect`. `SecondaryAddressFinder.findSecondary` takes an
  optional `timeout` that bounds the entire atDirectory lookup — the retry loop
  and the previously-fixed 30-second response busy-wait — as a single deadline.
  Both default to `AtNetworkTimeouts.effectiveDefault` (30s) and are capped at
  60s (#1909). Requires `at_commons ^5.13.0`.

## 3.5.0

- chore(deps): at_chops ^3.0.0

## 3.4.1

- fix: revert breaking changes

## 3.4.0

- chore: clean up lint from new `strict_top_level_inference` rule
- feat: AtLookupException non-nullable errorCode and errorMessage

## 3.3.0

- chore(deps): remove unused deps (path)
- chore(deps): at_commons ^5.5.0

## 3.2.0
- feat: add `SecureSocketConfig? config` to `SecondaryUrlFinder` constructor
- fix: make `SecureSocketConfig.tlsKeysSavePath` optional

## 3.1.0
- feat: add `OutboundConnection? connection` to the `AtLookUp` interface

## 3.0.52
- fix: update exception and log messages to use standard terminology 
  ('atServer' instead of 'secondary server', 'atDirectory' instead of 'root 
  server')

## 3.0.51
- fix: potential bug handling atSigns which end in `data` e.g. `@foo_data`

## 3.0.50
- fix: Flush socket after write and rethrow any exceptions occurred 
## 3.0.49
- build[deps]: Upgraded the following packages:
  - at_commons to v5.0.0
  - at_utils to v3.0.19
  - at_chops to v2.0.1
## 3.0.48
- feat: consume EnrollVerbBuilder in AtLookup.executeVerb()
- chore: upgrade at_commons to v4.1.1 and at_utils to v3.0.18
## 3.0.47
- fix: Fixed legacy error handling so error message isn't truncated if it 
  contains a hyphen
## 3.0.46
- fix: Modify "executeCommand" to parse the error response from server and return appropriate exception
## 3.0.45
- build[deps]: Upgraded at_chops to v2.0.0
## 3.0.44
- build[deps]: Upgraded the following packages:
    - at_commons to v4.0.0
    - at_utils to v3.0.16
    - at_chops to v1.0.7
## 3.0.43
- fix: revert removing private key reference from at_lookup_impl
## 3.0.42
- fix: more informative exception messages
- fix: removed private key reference from at_lookup_impl
## 3.0.41
- feat: introduce methods cramAuthenticate and close into the AtLookup interface
- deprecate: authenticate_cram() from AtLookupImpl. [cramAuthenticate should be used instead]
- build(deps): Upgrade at_commons to v3.0.57 and at_chops to v1.0.5
## 3.0.40
- feat: make `SecondaryUrlFinder` (atServer address lookup) resilient to 
  transient failures to reach an atDirectory
- feat: made `retryDelaysMillis` a public static variable
  in `SecondaryUrlFinder`; this allows clients to control
  - (1) how many retries are done and
  - (2) the delay after each subsequent retry
## 3.0.39
- feat: Changes for apkam
- chore: Upgraded at_commons to 3.0.53 and at_utils to 3.0.15
## 3.0.38
- fix: wrap socket.listen in runZonedGuarded to ensure weird network errors are
  always caught
## 3.0.37
- fix: ensure outbound sockets are cleaned up properly
## 3.0.36
- feat: changes to call at_chops.sign() method which supports different signing algorithms.
- chore: upgrade at_commons to 3.0.43, at_utils to 3.0.12 and at_chops to 1.0.3
## 3.0.35
- fix: fallback code for backward compatibility if at_chops instance is not set
## 3.0.34
- feat: added new method pkamAuthenticate in at_lookup_impl which uses at_chops for pkam signing.
## 3.0.33
- fix: Removed race condition (related to management of outbound connection state after timeouts) which
could in very rare circumstances cause unnecessary long delays
## 3.0.32
- feat: Upgrade at_commons for notifyFetch verb
## 3.0.31
- fix: tls keys are being dumped only by some secure socket connections when decryptPackets is set to true
- feat: tcpNoDelay set to true for all sockets 
- fix: Dart analyzer issues
## 3.0.30
- Introduce clientConfig which can be used to send client configurations to server.
## 3.0.29
- Enhance the executeVerb to handle server responses in JSON format
## 3.0.28
- createConnection() now directly uses CacheableSecondaryAddressFinder which can be passed on as optional param
- Introducing SecureSocketUtil which [optionally] allows creation of secure sockets with security context
- Add mutex to PKAM and CRAM authentication
- AtCommons upgraded to latest version v3.0.20
## 3.0.27
- Improved timeout handling logic in outbound message listener
- Upgraded at_commons version to 3.0.19
## 3.0.26
- Update at_commons version 3.0.18 to display hidden keys in scan
## 3.0.25
- Update at_commons version 3.0.17 for AtException hierarchy
## 3.0.24
- Removed invalid line added to base_connection.dart
## 3.0.23
- Update at_commons version 3.0.16 for bypass cache feature
## 3.0.22
- find secondary bug fix
## 3.0.21
- Added CacheableSecondaryAddressFinder
## 3.0.20
- Update at_commons version
- Remove unnecessary print statement
## 3.0.19
- Export secondary address cache from the package
- Update at_commons and at_utils version
## 3.0.18
- Updated dependencies
## 3.0.17
- Added cache for secondary url lookup from root server
## 3.0.16
- Rename NotifyDelete to NotifyRemove
## 3.0.15
- Update at_commons version for Info and NoOp verb
- Update at_commons version for NotifyDelete verb
## 3.0.14
- Upgrade at_commons version for bug fix in notify verb syntax
## 3.0.13
- Upgrade at_commons version for shared key metadata support in notify
## 3.0.12
- Add encryption shared key and public key checksum of sharedWith atsign in metadata
## 3.0.11
- increase outbound connection timeout
## 3.0.10
- outbound listener bug fix
## 3.0.9
- at_commons version change for AtTimeoutException
- Handle error: responses from server
## 3.0.8
- at_lookup fix race condition when not using await with lookup requests
## 3.0.7
- at_utils version change for fix formatAtSign bug for null value
## 3.0.6
- at_commons and at_utils version change
## 3.0.5
- at_commons and at_utils version change
## 3.0.4
- at_utils and at_commons version change for AtKey validations. 
## 3.0.3
- Reduce wait time on address lookup to root server 
## 3.0.2
- Reduce wait time on server response
## 3.0.1
- connection close replaced with destroy
## 3.0.0
- Sync pagination feature
## 2.0.5
- bug fix for no verb response
## 2.0.4
- at_commons version change
## 2.0.3
- at_utils and at_commons version change for stream resume
## 2.0.2
- at_utils and at_commons version change
## 2.0.1
- at_utils and at_commons version change
## 2.0.0
- Null safety upgrade
## 1.0.0+8
- Refactor code with dart lint rules
- at_utils and at_commons version changes
## 1.0.0+7
- Third party package dependency upgrade
- Call back to auto restart monitor connection
## 1.0.0+6
- at_utils and at_commons version changes
## 1.0.0+5
- atsign validation changes
- at_utils and at_commons version changes
## 1.0.0+4
- at_utils and at_commons version changes
## 1.0.0+3
- public data signing, at_utils and at_commons version changes
## 1.0.0+2
- at_utils and at_commons version changes
## 1.0.0+1
- at_utils version changes
## 1.0.0
- Initial version, created by Stagehand
