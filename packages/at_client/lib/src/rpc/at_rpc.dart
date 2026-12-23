import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:at_client/src/client/at_client_spec.dart';
import 'package:at_client/src/client/server_mutex.dart';
import 'package:at_client/src/crypto/crypto_config.dart' show CryptoConfig;
import 'package:at_client/src/crypto/legacy_crypto_provider_id.dart'
    show legacyCryptoProviderId;
import 'package:at_client/src/crypto/crypto_runtime.dart' show CryptoRuntime;
import 'package:at_client/src/response/at_notification.dart';
import 'package:at_client/src/rpc/at_rpc_types.dart';
import 'package:at_client/src/rpc/rpc_logging_handler.dart'
    if (dart.library.io) 'package:at_client/src/rpc/rpc_logging_handler_io.dart';
import 'package:at_client/src/service/notification_service.dart';
import 'package:at_client/src/service/notify_refusal.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_utils.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:meta/meta.dart';

/// The callbacks which the creator of the [AtRpc] object needs to provide
abstract class AtRpcCallbacks {
  /// Called when a 'request' is received
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign);

  /// Called when a 'response' is received
  ///
  /// The same response can arrive more than once: a responder sends a reply
  /// again when it cannot confirm the atServer accepted it. Ignore a repeat
  /// for a request already answered, as [AtRpcClient] does.
  Future<void> handleResponse(AtRpcResp response);
}

typedef RpcRequestHandler = Future<AtRpcResp> Function(
  AtRpcReq request,
  String fromAtSign,
);

class AtRpcClient implements AtRpcCallbacks {
  // NOTE: a request or response payload is logged at finest only.
  static final AtSignLogger logger =
      AtSignLogger(' AtRpcClient ', loggingHandler: rpcLoggingHandler());

  late final String serverAtsign;
  late final AtRpc rpc;

  Map<int, Completer<Map<String, dynamic>>> completerMap = {};

  /// A client asking [serverAtsign] under [baseNameSpace].
  ///
  /// With [answererNameSpace], it asks an answering half built with
  /// `serveAskersBeneath`, as [AtRpc.answererNameSpace] describes.
  AtRpcClient({
    required String serverAtsign,
    required AtClient atClient,
    required String baseNameSpace, // e.g. my_app
    String rpcsNameSpace = '__rpcs',
    required String domainNameSpace, // e.g. math_evaluator
    String? answererNameSpace,
  }) {
    this.serverAtsign = AtUtils.fixAtSign(serverAtsign);
    rpc = AtRpc(
      atClient: atClient,
      baseNameSpace: baseNameSpace,
      rpcsNameSpace: rpcsNameSpace,
      domainNameSpace: domainNameSpace,
      callbacks: this,
      allowList: {},
      allowAll: false,
      isClient: true,
      isServer: false,
      answererNameSpace: answererNameSpace,
    );
    rpc.start();
    unawaited(rpc.responsesEnded.then((_) {
      for (final completer in completerMap.values) {
        if (!completer.isCompleted) {
          completer.completeError(StoppedException('the client for '
              '${atClient.getCurrentAtSign()} stopped before a response '
              'arrived'));
        }
      }
      completerMap.clear();
    }));
  }

  /// Sends [payload] to the server atSign and completes with its response,
  /// sealing the request under [cryptoProviderId], or this client's default
  /// when it is null; built with `answererNameSpace`, a request to another
  /// Atsign with none named goes under the namespace-key provider at
  /// `PqPosture.pqReady` and above, and one naming the legacy crypto provider
  /// is refused there, as [AtRpc.answererNameSpace] describes.
  ///
  /// Throws [StoppedException] when the client is stopped, or stops before the
  /// response arrives. Throws the error notify gave when notify refuses the
  /// request for a reason [AtRpc.serveAskersBeneath] lists, and otherwise what
  /// the last attempt to send it met when no attempt succeeded, as
  /// [AtRpc.sendRequest] says, unless an answer arrived meanwhile: a request
  /// whose first attempt timed out after the atServer took it can be
  /// answered, and then completes as that answer says.
  ///
  /// Given [answerTimeout], once the request has been sent it waits that long
  /// for the response, then forgets the request, so a later response to it is
  /// not taken, and throws [AtTimeoutException]; a zero or negative
  /// [answerTimeout] throws it as soon as the request has been sent. The clock
  /// starts after the send: the wait for the notification listener, bounded by
  /// [AtRpc.listenerReadyTimeout], and the send attempts come first. A
  /// listener not up by then throws [AtTimeoutException] given
  /// [answerTimeout], and [TimeoutException], as [AtRpc.ready] does, given
  /// none. Given none, it waits until the response arrives or the client
  /// stops. A caller's own `.timeout` on the returned future ends only the
  /// caller's wait: the client still holds the request.
  Future<Map<String, dynamic>> call(Map<String, dynamic> payload,
      {String? cryptoProviderId, Duration? answerTimeout}) async {
    if (rpc.atClient.isStopped) {
      throw StoppedException('the client for '
          '${rpc.atClient.getCurrentAtSign()} has stopped');
    }
    AtRpcReq request = AtRpcReq.create(payload);
    final completer = Completer<Map<String, dynamic>>();
    completerMap[request.reqId] = completer;
    completer.future.ignore();
    logger.info('Sending request ${request.reqId} to $serverAtsign');
    logger.finest('Request ${request.reqId} payload: ${request.payload}');
    try {
      if (answerTimeout != null) await _listenerUp();
      await rpc._sendRequest(
          toAtSign: serverAtsign,
          request: request,
          cryptoProviderId: cryptoProviderId,
          listenerUp: answerTimeout != null);
    } catch (_) {
      if (completer.isCompleted) return completer.future;
      _abandon(request.reqId);
      rethrow;
    }
    if (answerTimeout == null) return completer.future;
    return completer.future.timeout(answerTimeout, onTimeout: () {
      _abandon(request.reqId);
      throw AtTimeoutException(
          'No answer to request ${request.reqId} from $serverAtsign in '
          '$answerTimeout');
    });
  }

  /// Stops waiting for request [requestId]: no call completes with its answer,
  /// and an asking half forgets it.
  void _abandon(int requestId) {
    completerMap.remove(requestId);
    rpc._forgetRequest(requestId, serverAtsign);
  }

  Future<void> _listenerUp() async {
    try {
      await rpc.ready();
    } on TimeoutException {
      throw AtTimeoutException('the notification listener for '
          '${rpc.atClient.getCurrentAtSign()} was not up after '
          '${rpc.listenerReadyTimeout}');
    }
  }

  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) {
    // We're just a client, we don't handle requests
    throw UnimplementedError();
  }

  @override
  Future<void> handleResponse(AtRpcResp response) async {
    logger.info('Got ${response.respType.name} response for request '
        '${response.reqId}');
    logger.finest('Response ${response.reqId} payload: ${response.payload}');

    final Completer? completer = completerMap[response.reqId];

    if (completer == null || completer.isCompleted) {
      logger.warning('Ignoring the ${response.respType.name} response for '
          'request ${response.reqId}: no completer found');
      return;
    }

    switch (response.respType) {
      case AtRpcRespType.ack:
        // We don't complete the future when we get an ack
        logger.info('Got ack for request ${response.reqId}');
        break;
      case AtRpcRespType.success:
        logger.info('Got success response for request ${response.reqId}');
        completer.complete(response.payload);
        completerMap.remove(response.reqId);
        break;
      default:
        logger.warning('Got ${response.respType.name} response for request '
            '${response.reqId}');
        completer.completeError('Got non-success response : $response');
        completerMap.remove(response.reqId);
        break;
    }
  }
}

/// A simple rpc request-response abstraction which uses Atsign Protocol
/// notifications under the hood.
/// - 'requests' are sent as notifications with a 'key' like:
/// request.&lt;requestId&gt;.[domainNameSpace].[rpcsNameSpace].[baseNameSpace]
/// - 'responses' are sent as notifications with a 'key' like:
/// &lt;ack|nack|success|error&gt;.&lt;requestId&gt;.[domainNameSpace].[rpcsNameSpace].[baseNameSpace]
///
/// An answering half can instead serve askers that each hold a namespace one
/// label beneath its role namespace, as a device enrollment holding only
/// `pump.dev.x.atsc` does beneath a service's `dev.x.atsc`. It is built with
/// [serveAskersBeneath] and the role namespace as [baseNameSpace]; each asker
/// is built with its own namespace as [baseNameSpace] and the role namespace
/// as [answererNameSpace]. A request is then named under the asker's
/// namespace, `request.<id>.[domainNameSpace].[rpcsNameSpace].pump.dev.x.atsc`,
/// and answered under the namespace it arrived under. Built without these, an
/// [AtRpc] names its requests under [baseNameSpace], takes only requests named
/// there, matches an answer by its request id alone, and takes its request
/// mutex on the request id.
///
/// An answering half built without these at an asker's namespace, such as
/// `pump.dev.x.atsc`, takes the same requests as one built with
/// [serveAskersBeneath] at the role namespace above it, `dev.x.atsc`, and the
/// two take different request mutex keys, so both answer each request: do not
/// run that pair. Two answering halves of different kinds at one role
/// namespace take different requests, since one takes only requests named at
/// the role and the other only those one label beneath it.
///
/// Sample usage:
/// - Requester:
/// ```
/// ```
/// - Responder:
/// ```
/// ```
class AtRpc {
  // NOTE: a request or response payload is logged at finest only.
  static final AtSignLogger logger = AtSignLogger('AtRpc');

  static Duration defaultNotificationExpiry = Duration(seconds: 30);

  /// The [AtClient] used by this AtRpc
  final AtClient atClient;

  /// Base namespace, typically the namespace used by the using application.
  /// For example an app called 'Buzz' could have a namespace like `'buzz'` or
  /// `'buzz_app'`
  final String baseNameSpace;

  /// A namespace within the [baseNameSpace] which should be used just for RPCs.
  /// Defaults to `'__rpcs'`
  final String rpcsNameSpace;

  /// A namespace within the [rpcsNameSpace], allowing logical separation of
  /// different types of RPCs. Apps can then create multiple AtRpc objects,
  /// each of which is sending and / or listening to a subset of the RPCs.
  final String domainNameSpace;

  /// The list of atSigns you wish to be able to send requests to you. Any
  /// requests received from any atSign not in this list will be discarded
  /// and not delivered to the [AtRpcCallbacks.handleRequest] callback
  final Set<String> allowList;

  /// The callback functions which will be called when requests or responses
  /// are received
  final AtRpcCallbacks callbacks;

  /// The stream of request notifications
  Stream<AtNotification>? _requestStream;

  /// The stream of request notifications
  Stream<AtNotification>? get requestStream => _requestStream;

  /// The stream of response notifications
  Stream<AtNotification>? _responseStream;

  /// The stream of response notifications
  Stream<AtNotification>? get responseStream => _responseStream;

  final Completer<void> _responsesEnded = Completer<void>();

  /// Completes when the response listener [start] subscribed has ended, which
  /// is what the client stopping does to it.
  Future<void> get responsesEnded => _responsesEnded.future;

  /// When sending requests and responses, sometimes network is down,
  /// the socket connection is broken, or so on, and a retry is required.
  /// [sendRequest] and [sendResponse] will try to send the notification up to
  /// [maxSendAttempts] times before giving up, pausing for 200
  /// milliseconds before its first retry, 1 second before its second retry
  /// and 5 seconds before its third (and every subsequent) retry. The
  /// default value of 4 means a total maximum of 4 attempts - i.e. a first
  /// attempt and 3 retries. When [sendRequest] gives up, it throws. A
  /// refusal [serveAskersBeneath] lists stops [sendRequest], and
  /// [sendResponse] in a half built with [serveAskersBeneath], after one
  /// attempt.
  int maxSendAttempts = 4;

  /// Allow requests which are not on the allow list.
  /// **NOTE**: It is the application's request handling code's
  /// responsibility to handle this appropriately, for example by checking
  /// the `fromAtSign` against the `allowList` and acting accordingly.
  ///
  final bool allowAll;

  final bool isClient;
  final bool isServer;

  /// Enables the mutex in [handleRequestNotification] to ensure redundancy
  /// handling across all services that use [AtRpc].
  ///
  /// When enabled, it prevents multiple [AtRpc] responses from being sent for
  /// the same request: each request's id is held as a server mutex
  /// (`tryAcquireServerMutex`) for 30 seconds by the one responder that takes
  /// it. It needs an atServer from p3.13.0; an older one refuses every lock,
  /// so a responder with this on handles no requests. If taking it fails after
  /// the atServer stored it, such as on a timeout, no responder handles that
  /// request and none sends a nack; the requester's own timeout ends it.
  ///
  /// The mutex is the self key
  /// `<requestId>.session_mutexes.[domainNameSpace].[rpcsNameSpace].[baseNameSpace]`.
  /// With [serveAskersBeneath], its first label is instead the first 32
  /// hexadecimal characters of the SHA-256 digest of the UTF-8 text
  /// `<n>:<asker><n>:<namespace><n>:<id>`, where `<asker>` is the asker's
  /// canonical Atsign, `<namespace>` the namespace the request arrived under,
  /// folded, `<id>` the request id in decimal, and each `<n>` the length of
  /// the field after it in UTF-16 code units, so one asker's id never blocks
  /// another's request. A request whose mutex key would be longer than 248
  /// characters is refused on receipt, with a warning.
  final bool enableRequestMutex;

  /// Whether this answering half serves askers one label beneath
  /// [baseNameSpace], its role namespace, rather than askers in
  /// [baseNameSpace] itself.
  ///
  /// It takes a request only when exactly one label lies between
  /// [rpcsNameSpace] and [baseNameSpace] in its key, as `pump` does in
  /// `request.17.auth_check.__rpcs.pump.dev.x.atsc`, and its request id is
  /// at most 16 digits and at most 2^53 - 1, as [AtRpcReq.create] draws them.
  /// Its subscription leaves out a request under [baseNameSpace] itself, with
  /// no label there, and one whose id is longer than 16 digits, so neither
  /// draws a warning, and an asker whose own namespace is [baseNameSpace]
  /// gets no answer from it. It refuses any other, such as one with two
  /// labels there, one from a sender that is not an Atsign, and one whose
  /// answer's key would be too long to send or would fail the key validation
  /// the notification service applies, as a label holding a space, a colon
  /// or a character outside the key format does, with a warning naming it
  /// and its sender and without answering.
  ///
  /// It answers under the namespace the request arrived under, folded. An
  /// answer to a legacy request names the legacy crypto provider and no
  /// `sealToNamespace`; an answer to any other names the crypto provider the
  /// request arrived under and, when the asker is another Atsign,
  /// `sealToNamespace` set to that namespace. It asks nothing about keys
  /// itself: notify encrypts the answer as this client's posture allows, and
  /// refuses one it cannot encrypt as asked; where the client allows the legacy
  /// fallback, notify instead sends a pinned answer to an asker with no key
  /// there with legacy encryption. An answer notify refuses because its
  /// validation refuses the key's name or recipient, it fails with an
  /// [AtKeyException], it cannot take the pin, the posture refuses legacy, the
  /// crypto provider is not registered, the crypto provider it names cannot
  /// handle the key, the other Atsign advertises, or this Atsign's own copy of
  /// the content key names, no key under an algorithm this client seals to,
  /// the namespace it seals to has no key, this enrollment may not file the
  /// content key, or its sealed value is longer than
  /// `AtClientPreference.maxDataSize`, and one
  /// the atServer refuses for good, as
  /// [AtNotifyErrorReplyException.isRefusedForGood] says, is logged once at
  /// warning and not sent again. Any other failure is retried as
  /// any failed send is. The handler reads that namespace from
  /// [AtRpcReq.arrivedUnder], and is called whether or not the ack was sent,
  /// as in an [AtRpc] built without it.
  ///
  /// Refused at construction unless [isServer] is true and [isClient] false.
  final bool serveAskersBeneath;

  /// For an asking half, the namespace of the answerer's key its requests are
  /// sealed to, such as an answering half's role namespace when it is built
  /// with [serveAskersBeneath].
  ///
  /// With it, an answer reaches [AtRpcCallbacks.handleResponse] only when it
  /// comes from the Atsign its request went to, under [baseNameSpace], and
  /// names a request id of at most 16 digits and at most 2^53 - 1; any other
  /// is dropped with a warning. This half forgets a request once it takes a
  /// success, error or nack for it, once its [AtRpcClient] call times out or
  /// fails to send it, or, unless an earlier send of it still waits, once
  /// notify refuses its first attempt, so a repeat of that answer, or an answer
  /// to it, is dropped the same way. It keeps at most 1000 unanswered
  /// requests, dropping the oldest first as it remembers a new one, before
  /// notify sends it, so a later answer to a dropped request is not handed
  /// on, and an [AtRpcClient] call waiting for it with no answerTimeout does
  /// not complete.
  ///
  /// When the answerer is this client's own Atsign, neither the request nor
  /// the answer is pinned: each is written as data the Atsign writes to
  /// itself, and notify encrypts it as it does any notification sent with no
  /// pin, as this client's posture says. Where that seals it with a namespace
  /// key, at [baseNameSpace], the answering enrollment opens a request only
  /// once it holds this enrollment's private for [baseNameSpace]. That private
  /// reaches it when this enrollment mints the key, if the answering
  /// enrollment has started by then, or otherwise from its approver, if that
  /// holds it. Until then a request waits for at most six minutes and is then
  /// dropped with a warning on the answering side, and an [AtRpcClient] call
  /// waiting for it does not complete. A request this client's posture writes
  /// legacy, as `PqPosture.pqReady`'s does, is answered legacy, which an
  /// answering enrollment whose posture refuses legacy, as `PqPosture.pqActive`
  /// does, does not send. Built with [isServer] left true, as this constructor
  /// defaults, this instance also answers the requests it sends to this
  /// client's own Atsign; build an asking half with `isServer: false`.
  ///
  /// A request to another Atsign carries `sealToNamespace` set to it unless
  /// this client's posture configures no post-quantum provider, as
  /// `PqPosture.legacy` does. So, naming no crypto provider, it goes with
  /// legacy encryption at legacy, and otherwise under the namespace-key
  /// provider, sealed to the answerer's key at this namespace. Naming the
  /// legacy crypto provider, or any other that seals to no namespace key, it
  /// is refused at `PqPosture.pqReady` and above: notify takes no
  /// `sealToNamespace` with such a crypto provider, and `PqPosture.pqActive`
  /// refuses legacy encryption besides. A client that must reach an answerer
  /// with no key at this namespace sets
  /// `AtClientPreference.allowLegacyCryptoFallback`, at a posture that allows
  /// legacy, and names no crypto provider. Its answer is
  /// then pinned to this client's key at [baseNameSpace], which
  /// `PqPosture.pqReady` and above publish at start-up, so ask once start-up
  /// has published it; where none is published there, the answering half's
  /// notify refuses the answer, and an [AtRpcClient] call waiting for it does
  /// not complete. A request notify refuses for a reason [serveAskersBeneath]
  /// lists makes [sendRequest] throw at once, and any other failure makes it
  /// throw once its attempts run out, so an [AtRpcClient] call completes with
  /// that error unless its answer has already arrived. Refused at construction unless [isClient] is true and
  /// [baseNameSpace], compared folded, equals it or lies one label beneath it.
  /// Where [baseNameSpace] equals it, each request goes under that namespace
  /// itself, which an answering half built with [serveAskersBeneath] is never
  /// told of, so a call to one gets no answer.
  final String? answererNameSpace;

  /// An answer-only [AtRpc] that hands each request to [requestHandler].
  ///
  /// [serveAskersBeneath] is as [AtRpc.serveAskersBeneath] describes.
  factory AtRpc.server({
    required AtClient atClient,
    required String baseNameSpace,
    String rpcsNameSpace = '__rpcs',
    required String domainNameSpace,
    required RpcRequestHandler requestHandler,
    Set<Atsign>? allowList,
    required bool allowAll,
    required bool enableRequestMutex,
    bool serveAskersBeneath = false,
  }) {
    return AtRpc(
      atClient: atClient,
      baseNameSpace: baseNameSpace,
      rpcsNameSpace: rpcsNameSpace,
      domainNameSpace: domainNameSpace,
      callbacks: _Callbacks(requestHandler),
      allowList: allowList ?? {},
      allowAll: allowAll,
      isClient: false,
      isServer: true,
      enableRequestMutex: enableRequestMutex,
      serveAskersBeneath: serveAskersBeneath,
    );
  }

  /// An [AtRpc] in [baseNameSpace] that asks when [isClient] and answers when
  /// [isServer].
  ///
  /// Throws [IllegalArgumentException] when neither is true, when
  /// [serveAskersBeneath] is given to anything but an answer-only instance,
  /// when [answererNameSpace] is given to an instance that does not ask, and
  /// when [answererNameSpace] is neither [baseNameSpace] nor the namespace one
  /// label above it.
  AtRpc({
    required this.atClient,
    required this.baseNameSpace,
    this.rpcsNameSpace = '__rpcs',
    required this.domainNameSpace,
    required this.callbacks,
    required this.allowList,
    this.allowAll = false,
    this.isClient = true,
    this.isServer = true,
    this.enableRequestMutex = false,
    this.serveAskersBeneath = false,
    this.answererNameSpace,
  }) {
    if (!isClient && !isServer) {
      throw IllegalArgumentException('isClient or isServer must be true');
    }
    if (serveAskersBeneath && isClient) {
      throw IllegalArgumentException('serveAskersBeneath needs an answer-only '
          'AtRpc: isServer true and isClient false');
    }
    final answerer = answererNameSpace?.toLowerCase();
    if (answerer != null) {
      if (!isClient) {
        throw IllegalArgumentException('answererNameSpace needs an asking '
            'AtRpc: isClient true');
      }
      final base = baseNameSpace.toLowerCase();
      final label = base.endsWith('.$answerer')
          ? base.substring(0, base.length - answerer.length - 1)
          : null;
      if (answerer.isEmpty ||
          !(base == answerer ||
              (label != null && label.isNotEmpty && !label.contains('.')))) {
        throw IllegalArgumentException('answererNameSpace "$answerer" must be '
            'baseNameSpace "$base" or the namespace one label above it');
      }
    }
    if (isClient && isServer) {
      logger.warning('isClient and isServer both true.'
          ' This will cause problems if the same atSign is being used'
          ' for both requests and responses');
    }
  }

  /// Starts listening for notifications of the requests and responses
  /// in the `$domainNameSpace.$rpcsNameSpace.$baseNameSpace` namespace
  void start() {
    logger.info('allowList is $allowList; allowAll is $allowAll');

    // If we're a server, listen for request notifications
    if (isServer) {
      final String requestsRegex = serveAskersBeneath
          ? '${_caseless('request')}\\.\\d{1,16}\\.${_caseless(domainNameSpace)}\\.'
              '${_caseless(rpcsNameSpace)}\\.(?:[^.@]+\\.)+'
              '${_caseless(baseNameSpace)}@'
          : 'request.\\d+.$domainNameSpace.$rpcsNameSpace.$baseNameSpace@';
      logger.info('Subscribing to $requestsRegex');

      _requestStream = atClient.notificationService
          .subscribe(regex: requestsRegex, shouldDecrypt: true);

      _requestStream!.listen((n) => _handle(n, handleRequestNotification),
          onError: _onNotificationError,
          onDone: () => logger.info('RPC request listener stopped'));
    }

    // If we're a client, listen for response notifications
    if (isClient) {
      final String responsesRegex = answererNameSpace != null
          ? '(?:${AtRpcRespType.values.map((t) => _caseless(t.name)).join('|')})'
              '\\.\\d{1,16}\\.${_caseless(domainNameSpace)}\\.'
              '${_caseless(rpcsNameSpace)}\\.${_caseless(baseNameSpace)}@'
          : '(success|error|ack|nack).\\d+.$domainNameSpace.$rpcsNameSpace.$baseNameSpace@';
      logger.info('Subscribing to $responsesRegex');

      _responseStream = atClient.notificationService
          .subscribe(regex: responsesRegex, shouldDecrypt: true);

      _responseStream!.listen((n) => _handle(n, handleResponseNotification),
          onError: _onNotificationError, onDone: () {
        logger.info('RPC response listener stopped');
        if (!_responsesEnded.isCompleted) _responsesEnded.complete();
      });
    }
  }

  /// Runs [handler] on [notification] and logs whatever it throws, so an
  /// error handling one notification neither reaches the zone nor stops the
  /// listener.
  Future<void> _handle(AtNotification notification,
      Future<void> Function(AtNotification) handler) async {
    try {
      await handler(notification);
    } catch (e, st) {
      logger.severe('Exception $e handling notification ${notification.key} '
          'from ${notification.from}');
      logger.severe(st);
    }
  }

  void _onNotificationError(Object e) {
    if (e is StoppedException) {
      logger.info('RPC listener ended by the stop');
      return;
    }
    logger.severe('Notification Failed: $e');
  }

  /// How long [ready] waits for the notification listener before giving up.
  Duration listenerReadyTimeout = const Duration(seconds: 30);

  /// Completes once this atSign's notification listener is up.
  ///
  /// [start] subscribes and returns before the listener's socket has written
  /// its `monitor:` command, and nothing replays what the far side sends in
  /// that window, so anything expecting to be sent to must await this; throws
  /// [TimeoutException] past [listenerReadyTimeout].
  Future<void> ready({Duration? timeout}) async {
    final NotificationService ns = atClient.notificationService;
    final Completer<void> up = Completer<void>();
    // NOTE: subscribe before reading the current state — the stream is
    // broadcast and does not replay, so a transition landing in between would
    // be lost and this would wait for the next one.
    final StreamSubscription<NotificationListenerState> sub =
        ns.currentListenerStateStream.listen((NotificationListenerState s) {
      if (s == NotificationListenerState.listening && !up.isCompleted) {
        up.complete();
      }
    }, onError: (Object e) {
      if (!up.isCompleted) up.completeError(e);
    }, onDone: () {
      if (!up.isCompleted) {
        up.completeError(StoppedException('the notification listener for '
            '${atClient.getCurrentAtSign()} stopped'));
      }
    });
    try {
      if (ns.currentListenerState == NotificationListenerState.listening &&
          !up.isCompleted) {
        up.complete();
      }
      await up.future.timeout(timeout ?? listenerReadyTimeout);
    } finally {
      await sub.cancel();
    }
  }

  /// Sends a request by sending a notification with 'key' of
  /// `request.${request.reqId}.$domainNameSpace.$rpcsNameSpace.$baseNameSpace`
  /// with payload of `jsonEncode([request].toJson())`
  /// to [toAtSign]
  ///
  /// Waits for [ready] first when [isClient], so the response cannot arrive
  /// before there is anything subscribed to receive it. The request names
  /// [cryptoProviderId], or no crypto provider when it is null, and notify
  /// encrypts it as this client's posture says. With [answererNameSpace], a
  /// request to another Atsign also carries `sealToNamespace` set to it,
  /// unless this client's posture configures no post-quantum provider; a
  /// request to this client's own Atsign carries none, as [answererNameSpace]
  /// describes.
  ///
  /// With [answererNameSpace], a request whose id lies outside 0 to 2^53 - 1,
  /// which an answering half built with [serveAskersBeneath] does not take,
  /// is refused with [ArgumentError] before anything is sent.
  ///
  /// A notification whose result carries an exception counts as a failed
  /// attempt, as one that throws does. A refusal [serveAskersBeneath] lists
  /// is thrown at once, and any other failure once the attempts run out; a
  /// throw says the send was not confirmed, not that the atServer never took
  /// the request. The log lines for a failed attempt show the failure quoted,
  /// escaped and clipped.
  Future<void> sendRequest(
          {required String toAtSign,
          required AtRpcReq request,
          String? cryptoProviderId}) =>
      _sendRequest(
          toAtSign: toAtSign,
          request: request,
          cryptoProviderId: cryptoProviderId,
          listenerUp: false);

  /// [sendRequest], skipping its wait for [ready] when [listenerUp].
  Future<void> _sendRequest(
      {required String toAtSign,
      required AtRpcReq request,
      String? cryptoProviderId,
      required bool listenerUp}) async {
    if (answererNameSpace != null &&
        (request.reqId < 0 || request.reqId > _maxRequestId)) {
      throw ArgumentError.value(
          request.reqId,
          'request',
          'has an id outside 0 to $_maxRequestId, which an answering half '
              'built with serveAskersBeneath does not take');
    }
    if (isClient && !listenerUp) {
      await ready();
    }
    toAtSign = AtUtils.fixAtSign(toAtSign);
    String requestRecordIDName =
        'request.${request.reqId}.$domainNameSpace.$rpcsNameSpace';
    var requestRecordID = AtKey()
      ..key = requestRecordIDName
      ..sharedBy = atClient.getCurrentAtSign()
      ..sharedWith = AtUtils.fixAtSign(toAtSign)
      ..namespace = baseNameSpace
      ..metadata = _newMetaData();

    // Need to be able to receive responses from the atSigns we're sending requests to
    allowList.add(toAtSign);
    final alreadyAsked = _asked.contains((request.reqId, toAtSign));
    if (answererNameSpace != null) {
      _rememberRequest(request.reqId, toAtSign);
    }

    final sealTo = answererNameSpace == null ||
            _isOwnAtsign(toAtSign) ||
            atClient.getPreferences()?.posture.configuresPqProviders != true
        ? null
        : answererNameSpace;
    var requestJson = jsonEncode(request.toJson());
    bool sent = false;
    int delayMillis = 200;
    for (int attemptNumber = 1;
        attemptNumber <= maxSendAttempts && !sent;
        attemptNumber++) {
      try {
        logger.info('Sending notification ${requestRecordID.toString()}');
        logger.finest(
            'Notification ${requestRecordID.toString()} payload: $requestJson');
        final result = await atClient.notificationService.notify(
            NotificationParams.forUpdate(requestRecordID,
                value: requestJson,
                notificationExpiry: defaultNotificationExpiry,
                cryptoProviderId: cryptoProviderId,
                sealToNamespace: sealTo),
            checkForFinalDeliveryStatus: false,
            waitForFinalDeliveryStatus: false);
        final failure = result.atClientException;
        if (failure != null) throw failure;
        sent = true;
        logger.info('Notification ${requestRecordID.toString()} sent');
      } catch (e) {
        if (atClient.isStopped) {
          logger.warning(
              'Not sending request ${request.reqId}: the client stopped');
          throw StoppedException('the client for '
              '${atClient.getCurrentAtSign()} stopped before request '
              '${request.reqId} was sent');
        }
        // NOTE: the failure's text can carry key algorithm names the answerer
        // published.
        final shown = _quoted('$e');
        if (_isRefusal(e)) {
          logger.warning('Not sending request ${request.reqId} to $toAtSign: '
              'notify refused it, so it is not sent again: $shown');
          if (attemptNumber == 1 && !alreadyAsked) {
            _forgetRequest(request.reqId, toAtSign);
          }
          rethrow;
        }
        if (attemptNumber < maxSendAttempts) {
          logger.warning(
              'Exception $shown sending request ${request.reqId} on attempt $attemptNumber - will retry in $delayMillis ms');
        } else {
          logger.severe(
              'Exception $shown sending request ${request.reqId} on attempt $attemptNumber - giving up');
          rethrow;
        }
        await Future.delayed(Duration(milliseconds: delayMillis));
        if (delayMillis < 5000) {
          delayMillis *= 5;
        }
      }
    }
  }

  // ***********************************************************************
  // *** Everything below this point is not part of the public AtRpc API ***
  // ***********************************************************************

  Metadata _newMetaData() => Metadata()
    ..isPublic = false
    ..isEncrypted = true
    // namespaceAware IS SET TO FALSE FOR A REASON:
    // https://github.com/atsign-foundation/at_client_sdk/pull/1670
    ..namespaceAware = false;

  /// Not part of API, but visibleForTesting.
  /// Receives 'request' notifications, and
  /// - ignores a request from a sender not on [allowList], unless [allowAll]
  /// - ignores one whose key carries no request id, and with
  ///   [serveAskersBeneath] one it does not take, as that describes
  /// - sends an [AtRpcRespType.nack] response when the payload cannot be
  ///   parsed, or names a different request id
  /// - with [enableRequestMutex], takes the request's mutex, and leaves the
  ///   request alone when it cannot, since the responder that took it answers
  /// - sends an [AtRpcRespType.ack], calls [AtRpcCallbacks.handleRequest], and
  ///   sends its response with [sendResponse], or an [AtRpcRespType.nack] if
  ///   it throws
  @visibleForTesting
  Future<void> handleRequestNotification(AtNotification notification) async {
    if (!allowList.contains(notification.from)) {
      final key =
          serveAskersBeneath ? _quoted(notification.key) : notification.key;
      final from =
          serveAskersBeneath ? _quoted(notification.from) : notification.from;
      final detail = serveAskersBeneath
          ? 'Request notification $key value: ${notification.value}'
          : 'Request notification $key: $notification';
      if (allowAll) {
        logger.info('Will handle request from atSign $from'
            ' which is not on allowList (but allowAll is true)'
            ' : $key');
        logger.finest(detail);
      } else {
        logger.shout('Ignoring request from atSign $from'
            ' which is not on the allowList (and allowAll is false)'
            ' : $key');
        logger.finest(detail);
        return;
      }
    }

    int requestId = -1;
    String? arrival;
    if (serveAskersBeneath) {
      final taken = _takenBeneath(notification);
      if (taken == null) return;
      (requestId, arrival) = taken;
    } else {
      // request key should be like:
      // @toAtSign:request.<id>.<domainNameSpace>.<rpcsNameSpace>.<baseNameSpace>@fromAtSign
      // strip off the prefix `@toAtSign:request.`
      String requestKey =
          notification.key.replaceFirst('${notification.to}:request.', '');
      // We should now have something like:
      // <id>.<domainNameSpace>.<rpcsNameSpace>.<baseNameSpace>@fromAtSign
      // We want to keep just the <id> and discard the rest
      requestKey = requestKey.replaceAll(
          '.$domainNameSpace.$rpcsNameSpace.$baseNameSpace${notification.from}',
          '');

      try {
        requestId = int.parse(requestKey);
      } catch (e) {
        logger
            .warning('Failed to get request ID from ${notification.key} - $e');
        return;
      }
    }

    // print('Received request with id ${notification.key} and value ${chalk.brightGreen.bold(notification.value)}');
    final AtRpcReq request;

    try {
      final parsed = AtRpcReq.fromJson(jsonDecode(notification.value!));
      request = arrival == null
          ? parsed
          : AtRpcReq(
              reqId: parsed.reqId,
              payload: parsed.payload,
              arrivedUnder: arrival);
    } catch (e, st) {
      final key = _shown(notification.key, arrival);
      logger.warning('Failed to deserialize AtRpcReq from '
          '$key: ${_withoutSource(e)}');
      logger.finest('Request notification $key value: '
          '${notification.value}');
      logger.warning(st);
      final unparsed =
          AtRpcReq(reqId: requestId, payload: {}, arrivedUnder: arrival);
      await sendResponse(
          notification,
          unparsed,
          AtRpcResp.nack(
              request: unparsed,
              message: 'The request could not be parsed as an AtRpcReq'));
      return;
    }

    if (request.reqId != requestId) {
      var message =
          'Ignoring request: requestID from the notification key $requestId'
          ' does not match requestID from notification payload ${request.reqId}';
      logger.warning(message);
      // NOTE: with an arrival, the nack goes under the key's id, the one
      // _takenBeneath checked, never the payload's.
      final nacked = arrival == null
          ? request
          : AtRpcReq(
              reqId: requestId,
              payload: request.payload,
              arrivedUnder: arrival);
      // send NACK
      await sendResponse(notification, nacked,
          AtRpcResp.nack(request: nacked, message: message));
      return;
    }

    bool mutexAcquired = enableRequestMutex &&
        await _tryAcquireSessionMutex(
            arrival == null
                ? '$requestId'
                : _askerDigest(notification.from, arrival, requestId),
            notification.to,
            asker: serveAskersBeneath
                ? _quoted(notification.from)
                : notification.from);
    if (enableRequestMutex && !mutexAcquired) {
      return;
    }

    // send ACK
    await sendResponse(notification, request, AtRpcResp.ack(request: request));

    late AtRpcResp response;
    try {
      response = await callbacks.handleRequest(request, notification.from);
      await sendResponse(notification, request, response);
    } catch (e, st) {
      if (e is StoppedException || atClient.isStopped) {
        logger
            .warning('Abandoned request ${request.reqId}: the client stopped');
        return;
      }
      logger.warning('Exception $e from callbacks.handleRequest for request '
          '${request.reqId}');
      logger.warning(st);
      await sendResponse(
          notification,
          request,
          AtRpcResp.nack(
              request: request,
              message: 'Exception $e from callbacks.handleRequest for '
                  'request $request'));
    }
  }

  /// The request id and the namespace [notification] arrived under, folded,
  /// for a request this answering half takes; otherwise null, after a warning
  /// naming the request and its sender.
  (int, String)? _takenBeneath(AtNotification notification) {
    final Atsign from;
    try {
      from = notification.from.toAtsign();
    } on InvalidAtSignException {
      _refuseRequest(notification, 'its sender is not an Atsign');
      return null;
    }
    final name = _nameFrom(notification, from);
    final match = name != null && name.startsWith('request.')
        ? _requestBeneath.firstMatch(name.substring('request.'.length))
        : null;
    final role = baseNameSpace.toLowerCase();
    if (match == null) {
      _refuseRequest(
          notification, 'it is not named exactly one label beneath $role');
      return null;
    }
    final requestId = _boundedId(match.group(1)!);
    if (requestId == null) {
      _refuseRequest(notification, _idRefusal(match.group(1)!));
      return null;
    }
    final arrival = '${match.group(2)}.$role';
    if (!_answerFits(notification, requestId, arrival)) {
      _refuseRequest(
          notification,
          'an answer to it would have a key longer than '
          '${KeyLengthValidation.maxKeyLengthWithoutCached} characters, which '
          'cannot be sent');
      return null;
    }
    if (!_answerValid(notification, requestId, arrival)) {
      _refuseRequest(
          notification,
          'an answer to it would have a key the notification service refuses '
          'as malformed, which cannot be sent');
      return null;
    }
    if (enableRequestMutex &&
        !KeyLengthValidation(_mutexKeyName(
                _askerDigest(from, arrival, requestId), notification.to))
            .doValidate()
            .isValid) {
      _refuseRequest(
          notification,
          'its request mutex would have a key longer than '
          '${KeyLengthValidation.maxKeyLengthWithoutCached} characters, which '
          'cannot be taken');
      return null;
    }
    return (requestId, arrival);
  }

  /// The largest request id the new construction takes: the largest
  /// [AtRpcReq.create] draws, 2^53 - 1.
  static const int _maxRequestId = 9007199254740991;

  /// The request id [digits] name, or null when they are more than 16 digits
  /// or name more than [_maxRequestId].
  static int? _boundedId(String digits) {
    final id = digits.length <= 16 ? int.tryParse(digits) : null;
    return id != null && id <= _maxRequestId ? id : null;
  }

  /// Why a request or answer naming request id [digits] is refused.
  static String _idRefusal(String digits) =>
      'its request id ${_quoted(digits)} is longer than 16 digits or larger '
      'than $_maxRequestId';

  /// The name [notification]'s key gives between `<recipient>:` and
  /// `@<sender>`, folded, when the key names [notification]'s recipient and
  /// [sender], each compared in canonical form; otherwise null.
  static String? _nameFrom(AtNotification notification, Atsign sender) {
    final key = notification.key;
    final colon = key.indexOf(':');
    final at = key.lastIndexOf('@');
    if (colon < 0 || at <= colon) return null;
    try {
      if (key.substring(0, colon).toAtsign() != notification.to.toAtsign() ||
          key.substring(at).toAtsign() != sender) {
        return null;
      }
    } on InvalidAtSignException {
      return null;
    }
    return key.substring(colon + 1, at).toLowerCase();
  }

  /// A request's name after `request.`, folded, as an answering half built
  /// with [serveAskersBeneath] takes it: the id, then the one label between
  /// [rpcsNameSpace] and [baseNameSpace].
  late final RegExp _requestBeneath = RegExp('^(\\d+)\\.'
      '${RegExp.escape(domainNameSpace.toLowerCase())}\\.'
      '${RegExp.escape(rpcsNameSpace.toLowerCase())}\\.([^.@]+)\\.'
      '${RegExp.escape(baseNameSpace.toLowerCase())}\$');

  void _refuseRequest(AtNotification notification, String why) =>
      logger.warning('Not handling request ${_quoted(notification.key)} from '
          '${_quoted(notification.from)}: $why');

  /// Whether every answer to request [requestId] from [notification]'s sender
  /// under [arrival] has a key the notification service will send, by the
  /// length check it applies to a notification's key.
  bool _answerFits(AtNotification notification, int requestId, String arrival) {
    for (final type in AtRpcRespType.values) {
      final key = _answerKey(type, requestId, notification.from, arrival);
      if (!KeyLengthValidation(key.toString()).doValidate().isValid) {
        return false;
      }
    }
    return true;
  }

  /// Whether every answer to request [requestId] from [notification]'s sender
  /// under [arrival] has a key that passes the key validation the
  /// notification service applies to a notification's key.
  bool _answerValid(
      AtNotification notification, int requestId, String arrival) {
    for (final type in AtRpcRespType.values) {
      final key = _answerKey(type, requestId, notification.from, arrival);
      final result = AtKeyValidators.get().validate(
          key.toString(),
          ValidationContext()
            ..atSign = key.sharedBy
            ..validateOwnership = true);
      if (!result.isValid) return false;
    }
    return true;
  }

  /// The first label of the request mutex for request [requestId] from
  /// [asker] under [arrival], already folded: the first 32 hexadecimal
  /// characters of the SHA-256 digest of the three, the Atsign folded, each
  /// prefixed with its length.
  static String _askerDigest(String asker, String arrival, int requestId) {
    final fields = [asker.toAtsign(), arrival, '$requestId'];
    final input = [for (final field in fields) '${field.length}:$field'].join();
    return sha256.convert(utf8.encode(input)).toString().substring(0, 32);
  }

  /// How long a request mutex is held, which is also how long its request id
  /// stays claimed.
  static const Duration _requestMutexTtl = Duration(seconds: 30);

  /// The name of the request mutex whose first label is [label], on
  /// [atsign].
  String _mutexKeyName(String label, String atsign) =>
      '$label.session_mutexes.$domainNameSpace.$rpcsNameSpace.$baseNameSpace'
      '$atsign';

  /// Takes the mutex labelled [label] on [atsign] for a request from
  /// [asker], as shown in a log line.
  Future<bool> _tryAcquireSessionMutex(String label, String atsign,
      {required String asker}) async {
    var mutexKey = AtKey.fromString(_mutexKeyName(label, atsign));

    try {
      final lease =
          await atClient.tryAcquireServerMutex(mutexKey, ttl: _requestMutexTtl);
      if (lease == null) {
        logger.info('Will not handle request from $asker'
            '; could not acquire mutex $mutexKey');
        return false;
      }
      logger
          .info('😎 Will handle request from $asker; acquired mutex $mutexKey');
      return true;
    } catch (err) {
      if (err is StoppedException || atClient.isStopped) {
        logger.warning('Not handling request from $asker: the client stopped');
        return false;
      }
      logger.shout(
          '🤷‍♂️ Will not handle; could not acquire mutex $mutexKey : $err');
      return false;
    }
  }

  /// Not part of API, but visibleForTesting.
  /// Receives 'response' notifications, and
  /// - parses and validates, and with [answererNameSpace] drops an answer
  ///   that does not come from the Atsign its request went to
  /// - logs warnings if deserialization or validation fails
  /// - calls [AtRpcCallbacks.handleResponse] otherwise
  @visibleForTesting
  Future<void> handleResponseNotification(AtNotification notification) async {
    if (!allowList.contains(notification.from)) {
      if (allowAll) {
        logger.warning('Will handle response from atSign ${notification.from}'
            ' which is not on allowList (but allowAll is true)'
            ' : ${notification.key}');
        logger
            .finest('Response notification ${notification.key}: $notification');
      } else {
        logger.shout('Ignoring response from atSign ${notification.from}'
            ' which is not on the allowList (and allowAll is false)'
            ' : ${notification.key}');
        logger
            .finest('Response notification ${notification.key}: $notification');
        return;
      }
    }

    int requestId = -1;
    if (answererNameSpace != null) {
      final asked = _askedRequestOf(notification);
      if (asked == null) return;
      requestId = asked;
    } else {
      // response key should be like:
      // @toAtSign:<ack|nack|success|error>.<id>.<domainNameSpace>.<rpcsNameSpace>.<baseNameSpace>@fromAtSign
      // strip off the prefix `@toAtSign:<ack|nack|success|error>.`
      String requestKey = notification.key
          .replaceFirst('${notification.to}:', '')
          .replaceFirst(RegExp(r'(success|error|ack|nack)\.'), '');
      // We should now have something like:
      // <id>.<domainNameSpace>.<rpcsNameSpace>.<baseNameSpace>@fromAtSign
      // We want to keep just the <id> and discard the rest
      requestKey = requestKey.replaceAll(
          '.$domainNameSpace.$rpcsNameSpace.$baseNameSpace${notification.from}',
          '');

      try {
        requestId = int.parse(requestKey);
      } catch (e) {
        logger
            .warning('Failed to get request ID from ${notification.key} - $e');
        return;
      }
    }

    late AtRpcResp response;

    try {
      response = AtRpcResp.fromJson(jsonDecode(notification.value!));
    } catch (e, st) {
      logger.warning('Failed to deserialize AtRpcResp from '
          '${notification.key}: ${_withoutSource(e)}');
      logger.finest('Response notification ${notification.key} value: '
          '${notification.value}');
      logger.warning(st);
      return;
    }

    if (response.reqId != requestId) {
      var message =
          'Ignoring response: requestID from the notification key $requestId'
          ' does not match requestID from the response notification payload ${response.reqId}';
      logger.warning(message);
      return;
    }

    if (answererNameSpace != null && response.respType != AtRpcRespType.ack) {
      _asked.remove((requestId, notification.from.toAtsign()));
    }

    try {
      await callbacks.handleResponse(response);
    } catch (e, st) {
      if (e is StoppedException) {
        logger.warning('Abandoned the ${response.respType.name} response for '
            'request ${response.reqId}: the client stopped');
        return;
      }
      logger.warning('Exception $e from callbacks.handleResponse for the '
          '${response.respType.name} response for request ${response.reqId}');
      logger.warning(st);
    }
  }

  /// The most unanswered requests whose Atsign an asking half built with
  /// [answererNameSpace] remembers; the oldest is forgotten first.
  static const int _maxAskedRequests = 1000;

  /// Each request id an asking half built with [answererNameSpace] has sent
  /// and has had no success, error or nack for, with the Atsign it went to,
  /// oldest first.
  final LinkedHashSet<(int, String)> _asked = LinkedHashSet();

  /// Remembers that request [requestId] went to [toAtSign], given canonical.
  void _rememberRequest(int requestId, String toAtSign) {
    final asked = (requestId, toAtSign);
    _asked
      ..remove(asked)
      ..add(asked);
    while (_asked.length > _maxAskedRequests) {
      _asked.remove(_asked.first);
    }
  }

  /// Forgets that request [requestId] went to [toAtSign], given canonical.
  void _forgetRequest(int requestId, String toAtSign) =>
      _asked.remove((requestId, toAtSign));

  /// The id of the request [notification] answers, when it comes from the
  /// Atsign that request went to, under [baseNameSpace]; otherwise null, after
  /// a warning naming the answer and its sender.
  int? _askedRequestOf(AtNotification notification) {
    final Atsign from;
    try {
      from = notification.from.toAtsign();
    } on InvalidAtSignException {
      _refuseAnswer(notification, 'its sender is not an Atsign');
      return null;
    }
    final name = _nameFrom(notification, from);
    final match = name == null ? null : _answerUnderBase.firstMatch(name);
    if (match == null) {
      _refuseAnswer(notification,
          'it is not an answer under ${baseNameSpace.toLowerCase()}');
      return null;
    }
    final requestId = _boundedId(match.group(1)!);
    if (requestId == null) {
      _refuseAnswer(notification, _idRefusal(match.group(1)!));
      return null;
    }
    if (!_asked.contains((requestId, from))) {
      _refuseAnswer(notification,
          'no request $requestId this client remembers went to $from');
      return null;
    }
    return requestId;
  }

  /// An answer's name between `<to>:` and `@<from>`, folded, as an asking
  /// half built with [answererNameSpace] reads it: the answer type, then the
  /// request id, under [baseNameSpace].
  late final RegExp _answerUnderBase = RegExp(
      '^(?:${AtRpcRespType.values.map((t) => t.name).join('|')})\\.(\\d+)\\.'
      '${RegExp.escape(domainNameSpace.toLowerCase())}\\.'
      '${RegExp.escape(rpcsNameSpace.toLowerCase())}\\.'
      '${RegExp.escape(baseNameSpace.toLowerCase())}\$');

  void _refuseAnswer(AtNotification notification, String why) =>
      logger.warning('Ignoring the answer ${_quoted(notification.key)} from '
          '${_quoted(notification.from)}: $why');

  /// Not part of API, but visibleForTesting.
  /// Sends a response. Note that this is marked as `@visibleForTesting` as it
  /// is only called by [handleRequestNotification] and is not intended to be
  /// used directly by [AtRpc] users.
  ///
  /// Built without [serveAskersBeneath], the response goes out under the
  /// crypto provider [notification] arrived under, when this client can seal
  /// it to the requester with it, and under this client's default otherwise.
  /// A response the
  /// notification service could not seal
  /// counts as an attempt that failed, and is retried like one the atServer
  /// refused; where the failure was in sealing it and the client's preference
  /// allows a legacy fallback, the retry goes out under the default. That
  /// flag is the one place a client says reaching a peer outranks keeping the
  /// crypto provider, so it gates this downgrade as it gates every other
  /// write's.
  ///
  /// With [serveAskersBeneath], the response goes under [request]'s
  /// [AtRpcReq.arrivedUnder], and throws [ArgumentError] when it has none. It
  /// names the crypto provider and `sealToNamespace` that
  /// [serveAskersBeneath] describes, and notify encrypts it as the client's
  /// posture allows. A send notify refuses for a reason
  /// [serveAskersBeneath] lists is logged once at warning and not sent
  /// again; any other failed send is retried.
  @visibleForTesting
  Future<void> sendResponse(
      AtNotification notification, AtRpcReq request, AtRpcResp response) async {
    final String? arrival = serveAskersBeneath
        ? request.arrivedUnder ??
            (throw ArgumentError.value(
                request, 'request', 'names no arrivedUnder to answer under'))
        : null;
    final whom = arrival == null
        ? ''
        : ' to ${_quoted(notification.from)} under ${_quoted(arrival)}';
    String? cryptoProviderId;
    String? sealTo;
    var schemeChosen = false;
    bool sent = false;
    int delayMillis = 200;
    for (int attemptNumber = 1;
        attemptNumber <= maxSendAttempts && !sent;
        attemptNumber++) {
      try {
        if (!schemeChosen) {
          (cryptoProviderId, sealTo) =
              await _answerUnder(notification, arrival);
          schemeChosen = true;
        }
        var responseAtKey = _answerKey(response.respType, request.reqId,
            notification.from, arrival ?? baseNameSpace);

        var responseJson = jsonEncode(response.toJson());

        final shownKey = _shown('$responseAtKey', arrival);
        logger.info('Sending notification $shownKey');
        logger.finest('Notification $shownKey payload: $responseJson');
        final result = await atClient.notificationService.notify(
            NotificationParams.forUpdate(responseAtKey,
                value: responseJson,
                notificationExpiry: defaultNotificationExpiry,
                cryptoProviderId: cryptoProviderId,
                sealToNamespace: sealTo),
            checkForFinalDeliveryStatus: false,
            waitForFinalDeliveryStatus: false);
        // NOTE: notify() reports a failure to seal or send in its result, not
        // by throwing.
        final failure = result.atClientException;
        if (failure != null) {
          // NOTE: only a failure to seal says the scheme is the problem; a
          // timeout or a refusal from the atServer is retried as it is.
          if (arrival == null &&
              cryptoProviderId != null &&
              failure is AtEncryptionException &&
              CryptoRuntime.mayFallBackToLegacy(atClient.getPreferences())) {
            logger.warning('Could not seal the ${response.respType.name} '
                'response for request ${response.reqId} under '
                '$cryptoProviderId, the scheme its request arrived in; the '
                'next attempt answers under this client\'s default');
            cryptoProviderId = null;
          }
          throw failure;
        }
        sent = true;
      } catch (e) {
        if (atClient.isStopped) {
          logger.warning('Not sending the ${response.respType.name} response '
              'for request ${response.reqId}: the client stopped');
          return;
        }
        // NOTE: with an arrival, the failure's text can carry a crypto
        // provider id the asker chose.
        final shownFailure = arrival == null ? '$e' : _quoted('$e');
        if (arrival != null && _isRefusal(e)) {
          logger.warning('Not sending the ${response.respType.name} response '
              'for request ${response.reqId}$whom: notify refused it, so it is '
              'not sent again: $shownFailure');
          return;
        }
        if (attemptNumber < maxSendAttempts) {
          logger.warning(
              'Exception $shownFailure sending the ${response.respType.name} response for request ${response.reqId}$whom on attempt $attemptNumber - will retry in $delayMillis ms');
        } else {
          logger.severe(
              'Exception $shownFailure sending the ${response.respType.name} response for request ${response.reqId}$whom on attempt $attemptNumber - giving up');
        }
        await Future.delayed(Duration(milliseconds: delayMillis));
        if (delayMillis < 5000) {
          delayMillis *= 5;
        }
      }
    }
  }

  /// The key of a [type] answer to request [requestId], shared with [to]
  /// under [namespace].
  AtKey _answerKey(
          AtRpcRespType type, int requestId, String to, String namespace) =>
      AtKey()
        ..key = '${type.name}.$requestId.$domainNameSpace.$rpcsNameSpace'
        ..sharedBy = atClient.getCurrentAtSign()
        ..sharedWith = to
        ..namespace = namespace
        ..metadata = _newMetaData();

  /// The provider to answer [request] under, and the namespace to pin the
  /// answer to, or null for either when there is none.
  ///
  /// With [arrival], as built with [serveAskersBeneath]: for a legacy request,
  /// the legacy crypto provider and no pin; for any other, the crypto provider
  /// the request arrived under, pinned to [arrival] when the requester is
  /// another Atsign. Both are hints: notify encrypts the answer as the
  /// client's posture allows, and refuses what conflicts with it.
  ///
  /// Without it: the provider the request arrived under, or null when this
  /// client cannot answer with it: legacy under a posture that refuses legacy,
  /// a provider this client has not configured, or one that cannot seal to the
  /// requester in [baseNameSpace], as a post-quantum provider cannot when the
  /// requester has published no key there; never pinned. Throws when the
  /// requester's readiness cannot be established, as the provider does; the
  /// caller's retry covers that.
  Future<(String?, String?)> _answerUnder(
      AtNotification request, String? arrival) async {
    final scheme = request.receivedUnder;
    if (arrival != null) {
      final pinned =
          scheme != legacyCryptoProviderId && !_isOwnAtsign(request.from);
      return (scheme, pinned ? arrival : null);
    }
    if (scheme == legacyCryptoProviderId) {
      return (
        atClient.getPreferences()?.disallowLegacyEncryption == true
            ? null
            : scheme,
        null
      );
    }
    if (CryptoConfig.forClient(atClient).lookup(scheme) == null) {
      return (null, null);
    }
    if (!await CryptoRuntime(atClient)
        .isReadyUnder(scheme, request.from, baseNameSpace)) {
      logger.warning('Answering ${request.from} under this client\'s default '
          'rather than $scheme, the scheme its request arrived in: it has '
          'published no key for $baseNameSpace to seal the response to');
      return (null, null);
    }
    return (scheme, null);
  }

  /// Whether [failure], met sending a notification, is one of notify's
  /// refusals that [sendRequest], and [sendResponse] with
  /// [serveAskersBeneath], do not retry: a pin or other argument it
  /// refuses, or any refusal [isNotifyRefusal] names. Any other failure is
  /// retried, a public key the asker's atServer did not return among them.
  static bool _isRefusal(Object failure) =>
      failure is ArgumentError || isNotifyRefusal(failure);

  /// Whether [atSign], an Atsign, is this client's own, both compared
  /// canonical.
  bool _isOwnAtsign(String atSign) =>
      atSign.toAtsign() == atClient.getCurrentAtSign()!.toAtsign();

  /// [text] as a log line shows it: quoted, escaped and clipped when it holds
  /// a label from a request's key name, which [arrival] being given says, and
  /// as it is otherwise.
  static String _shown(String text, String? arrival) =>
      arrival == null ? text : _quoted(text);

  /// [text] quoted for a one-line log message, escaped and clipped.
  static String _quoted(String text) =>
      '"${clipForMessage(text, maxLength: 260, quote: '"')}"';

  /// [literal] as a regex matching it in any case: each character, escaped,
  /// or any of its forms as written, lower case and upper case.
  static String _caseless(String literal) {
    final out = <String>[];
    for (final rune in literal.runes) {
      final char = String.fromCharCode(rune);
      final forms = {char, char.toLowerCase(), char.toUpperCase()};
      out.add(forms.length == 1
          ? RegExp.escape(char)
          : '(?:${forms.map(RegExp.escape).join('|')})');
    }
    return out.join();
  }
}

class _Callbacks implements AtRpcCallbacks {
  final RpcRequestHandler requestHandler;

  _Callbacks(this.requestHandler);

  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) async {
    return requestHandler(request, fromAtSign);
  }

  /// Never called - We are not a client so we don't handle responses
  @override
  Future<void> handleResponse(AtRpcResp response) {
    throw UnimplementedError();
  }
}

/// [e] as a log line may carry it: a [FormatException] by its message alone,
/// since its own text quotes the source it could not parse.
String _withoutSource(Object e) =>
    e is FormatException ? 'FormatException: ${e.message}' : '$e';
