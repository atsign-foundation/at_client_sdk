# RPC — Structured Request/Response with AtRpc

`AtRpc` / `AtRpcClient` give you a request/response abstraction between two
atsigns, built on Atsign Protocol notifications: requests travel as
`request.<reqId>.<domain>.__rpcs.<baseNameSpace>` notifications, responses as
`<ack|nack|success|error>.<reqId>....` notifications. Both classes are exported
from `package:at_client/at_client.dart`, and so from both platform packages.

**When to use RPC vs the alternatives:**

| You need…                                     | Use                                  |
| --------------------------------------------- | ------------------------------------ |
| Shared, persistent, typed app data            | `AtCollection<T>` (the default)      |
| Fire-and-forget events / telemetry            | `NotificationService` send/subscribe |
| "Call another atsign and get an answer back"  | **AtRpc / AtRpcClient**              |

RPC is for *actions and queries* ("plan this route", "what is your status?"),
not for *data* — results worth keeping should be written to an `AtCollection`
by the responder, not parked in RPC payloads.

---

## Client side — `AtRpcClient`

The high-level client wraps request/response correlation in a single call:

```dart
import 'package:at_client_cli/at_client_cli.dart'; // a Flutter app: at_client_flutter

final client = AtRpcClient(
  serverAtsign: '@routeplanner',
  atClient: atClient,
  baseNameSpace: 'my_app',           // your app's namespace
  domainNameSpace: 'route_planning', // logical group of RPCs within the app
);

// Sends the request, awaits the success response, returns its payload.
final Map<String, dynamic> answer =
    await client.call({'from': 'A', 'to': 'B'});
```

- `call()` generates the request id, sends via the underlying `AtRpc`, and
  completes when a `success` response arrives. A `nack`/`error` response
  completes the future with an error — wrap in try-catch.
- `ack` responses are informational ("received, working on it"); `call()` keeps
  waiting for the final result.
- **`answerTimeout:` bounds the wait for the answer.**
  `call(payload, answerTimeout: Duration(seconds: 30))` waits that long once
  the request has been sent, then throws `AtTimeoutException` and drops the
  request, so a late answer is not taken; zero or less throws as soon as it
  is sent. The wait for the notification listener (`listenerReadyTimeout`,
  30 s) and the send attempts come first; a listener that never comes up
  throws `AtTimeoutException` too. Without `answerTimeout:`, a listener that
  never comes up throws dart:async `TimeoutException`, and once the request
  has been sent `call()` waits until the answer arrives or the client stops.
  A request whose every send fails is dropped as well. A `.timeout(...)` on
  the returned future ends only your wait: the client still holds the
  request, and an asking half built with `answererNameSpace` still counts it
  among the 1000 it remembers.

> **Gotcha:** `AtRpcClient` is one-way — its `handleRequest` throws
> `UnimplementedError`. One process cannot use the same `AtRpcClient` to serve
> requests; create an `AtRpc.server` (below) for that, on a *different* atsign.

## Server side — `AtRpc.server`

```dart
Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) async {
  final result = await planRoute(request.payload);
  return AtRpcResp(
    reqId: request.reqId,
    respType: AtRpcRespType.success,
    payload: result,
  );
}

final rpc = AtRpc.server(
  atClient: atClient,
  baseNameSpace: 'my_app',
  domainNameSpace: 'route_planning',
  requestHandler: handleRequest,
  allowList: {'@commuter1'.toAtsign(), '@commuter2'.toAtsign()},
  allowAll: false,
  enableRequestMutex: false,   // true when running multiple server instances
);
rpc.start();                   // subscribes to request notifications
```

- **`allowList`** — requests from atsigns not on the list are discarded before
  your handler runs. `allowAll: true` bypasses this; then *your handler* is
  responsible for checking `fromAtSign`.
- The framework auto-sends an `ack` before invoking your handler, and converts
  a thrown exception into a `nack` with the error message — so throwing on bad
  input is fine.
- `AtRpcResp` provides `ack`/`nack` static helpers only; build `success` and
  `error` responses with the main constructor (`respType:
  AtRpcRespType.success` / `.error`).
- Sends retry automatically: up to `maxSendAttempts` (default 4) with backoff.
  A request `notify` refuses is not sent again.
- **A failed send completes the call.** A request that could not be sent
  makes `sendRequest()` throw and `call()` complete with the error: at once
  when `notify` refuses it for a reason `AtRpc.serveAskersBeneath`'s dartdoc
  lists, such as no key at the namespace it is sealed to, or the atServer
  refusing it for good, and otherwise with
  the last attempt's error once the attempts run out. If the answer arrived
  while the send was still failing, `call()` completes with the answer
  instead. Catch the error where you await. A throw means the send was not confirmed, not that the request
  never arrived: a first attempt can time out after the atServer took it.
  The atServer's refusal is an `AtNotifyErrorReplyException`: `errorCode` is
  the code its `error:` reply names, and `isRefusedForGood` is true for
  `AT0009`, a notify the enrollment is not authorised to send, which is
  refused again until the enrollment's grants change.
- **An answering half can see a request twice**, when a first attempt the
  atServer took is retried; turn on `enableRequestMutex` so the handler
  runs once.
- Requests expire after `AtRpc.defaultNotificationExpiry` (30 s) if not
  delivered.

## Multiple server instances

Run N instances of the same responder atsign and set `enableRequestMutex:
true`: each incoming request is raced through a server mutex
(`tryAcquireServerMutex`), so exactly one instance responds. It needs an
atServer from p3.13.0; on an older one every lock is refused, so a responder
with the mutex on handles no requests. This is the packaged form of the
server-mutex pattern — read
[14-multi-agent.md](14-multi-agent.md) when building multi-instance agents,
RPC-based or not.

## Askers that each hold a narrower namespace

When each asker's enrollment holds only a namespace one label beneath the
service's, as device enrollments holding `pump.dev.x.atsc` and
`valve.dev.x.atsc` do beneath a service whose enrollment holds `dev.x.atsc`,
build both halves the new way. Built without these parameters, `AtRpc`
names and takes requests under its own `baseNameSpace`, and matches an
answer by request id alone.

```dart
// The devices each Atsign may ask for
final devicesOf = {
  '@plant'.toAtsign(): {'pump', 'valve'},
};

// The service, its enrollment holding dev.x.atsc
final rpc = AtRpc.server(
  atClient: atClient,
  baseNameSpace: 'dev.x.atsc',          // its role namespace
  domainNameSpace: 'auth_check',
  requestHandler: (request, fromAtSign) async {
    // the asker's namespace beneath the role, compared whole:
    // 'pump', from 'pump.dev.x.atsc'
    const role = '.dev.x.atsc';
    final arrived = request.arrivedUnder;
    final device = arrived != null && arrived.endsWith(role)
        ? arrived.substring(0, arrived.length - role.length)
        : null;
    // authorise the Atsign and the device together, and the device the
    // payload names must be the one that asked
    final allowed =
        devicesOf[fromAtSign.toAtsign()]?.contains(device) == true &&
            request.payload['device'] == device;
    return AtRpcResp(
        reqId: request.reqId,
        respType: AtRpcRespType.success,
        payload: {'allowed': allowed});
  },
  allowList: devicesOf.keys.toSet(),
  allowAll: false,
  enableRequestMutex: false,
  serveAskersBeneath: true,
);
rpc.start();

// A device, its enrollment holding only pump.dev.x.atsc
final client = AtRpcClient(
  serverAtsign: '@alice',
  atClient: atClient,
  baseNameSpace: 'pump.dev.x.atsc',     // its own namespace
  domainNameSpace: 'auth_check',
  answererNameSpace: 'dev.x.atsc',      // the service's role namespace
);
final answer = await client.call({'device': 'pump'});
```

- **The answering half** (`serveAskersBeneath: true`) takes a request only
  when exactly one label lies between `__rpcs` and its role namespace, as in
  `request.17.auth_check.__rpcs.pump.dev.x.atsc`, and its id is at most 16
  digits and at most 2^53 - 1. A request under the role namespace itself,
  or with an id longer than 16 digits, never reaches it, so it draws no
  warning: an asker built at the role namespace gets no answer from it. It
  refuses any other request with a warning, such as one with two labels
  there, and also one from a sender that is not an Atsign, one whose answer
  key, or with `enableRequestMutex` whose lock key, would be over 248
  characters, and one whose answer key would fail the key validation
  `notify` applies, as a label holding a space, a colon or a `$` does.
- It answers under the namespace the request arrived under. A legacy
  request is answered with the legacy crypto provider and no pin; any
  other with the crypto provider it arrived under, pinned there with
  `sealToNamespace` when the asker is another Atsign. It asks nothing
  about keys: `notify` encrypts the answer as the client's posture allows
  and refuses one it cannot encrypt as asked; where the client allows the
  legacy fallback, it sends a pinned answer to an asker with no key there
  with legacy encryption instead. An answer it refuses because
  it cannot take the pin (under a crypto provider that seals to no
  namespace key, such as an app's own), the posture refuses legacy, the
  crypto provider is not registered, the asker has no key there, the
  enrollment may not file the content key, no scheme both sides support can
  seal it, its key's name or recipient is one validation refuses, it fails
  with an `AtKeyException`, or its sealed value is longer than
  `maxDataSize`, and one the atServer refuses for good, is
  logged once and not sent again, and the asker is sent nothing; any other
  failure is retried. The handler reads that namespace from
  `AtRpcReq.arrivedUnder`, never from the payload. The sender chooses it, so
  authorise on `fromAtSign` together with it.
- **The asking half** (`answererNameSpace`) pins its requests to the
  service's key at that namespace, so they go post-quantum, at
  `PqPosture.pqReady` and above; at `PqPosture.legacy` it sends them with
  legacy encryption and no pin. At `pqReady` and above, a `call()` to
  another Atsign that names the legacy crypto provider is refused. It takes
  an answer only from
  the Atsign it asked, under its own namespace, and remembers its last 1000
  unanswered requests; it forgets one once it takes a success, error or
  nack for it, or once `notify` refuses its first attempt, unless an
  earlier send of it still waits; while it holds 1000, a request `notify`
  then refuses has still pushed out the oldest.
- **Both halves on one Atsign** work too: a device enrollment holding
  `pump.dev.x.atsc` can ask a service enrollment of its own Atsign holding
  `dev.x.atsc`, with that Atsign on the service's `allowList`. Neither the
  request nor the answer is then pinned: each is written as data the Atsign
  writes to itself, encrypted as the client's posture says (sealed at the
  device's namespace at `pqActive`), and the handler tells devices apart by
  `arrivedUnder` alone. The service enrollment opens a request only
  once it holds the device's private for that namespace. The device passes
  it on when it mints the key, if the service enrollment has started by
  then; otherwise it comes from the service's approver, if the approver
  holds it. Until then
  a request waits for at most six minutes and is then dropped with a
  warning on the service's side, and the device's `call()` does not
  complete. Build the device's asking half with `isServer: false`: one left
  at the default `true` also answers the requests it sends to its own
  Atsign.
- **A refused request completes the call at once.** If `notify` refuses
  the request for one of those reasons, for example because the service has
  published no key at `dev.x.atsc`, `call()` completes at once with that
  error, as any failed send does. A client whose
  preferences allow the legacy fallback (`allowLegacyCryptoFallback`), at a
  posture that allows legacy (not `pqActive`), sends a request the service
  has no key for under legacy encryption instead. A
  request id outside 0 to 2^53 - 1 is refused with `ArgumentError` before
  anything is sent.
- **Construction refuses** `serveAskersBeneath` unless the instance only
  answers (`isServer: true`, `isClient: false`), and `answererNameSpace`
  unless the instance asks (`isClient: true`) and its `baseNameSpace` equals
  `answererNameSpace` or lies one label beneath it.

> **Gotcha:** on the service's Atsign, do not run an `AtRpc` built without
> the new parameters at `pump.dev.x.atsc` beside a `serveAskersBeneath` half
> at `dev.x.atsc`. Both take the same requests under different mutex keys,
> so each request is answered twice. Two halves of different kinds at one
> role take different requests.

## AtCollection-first boundary

RPC does not replace collections and cannot be expressed through them —
`AtRpc` is its own notification-based machinery, and `AtCollection` has no
request/response semantics. Use RPC strictly for the interaction (the ask and
the answer); persist anything durable through `AtCollection<T>` as usual.
