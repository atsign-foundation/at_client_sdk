import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_commons/at_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/mocks.dart';

class _Callbacks implements AtRpcCallbacks {
  final List<(AtRpcReq, String)> requests = [];
  final List<AtRpcResp> responses = [];

  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) async {
    requests.add((request, fromAtSign));
    return AtRpcResp(
        reqId: request.reqId,
        respType: AtRpcRespType.success,
        payload: {'answer': 42});
  }

  @override
  Future<void> handleResponse(AtRpcResp response) async =>
      responses.add(response);
}

/// AtRpc built with baseNameSpace, domainNameSpace and the default `__rpcs`
/// alone: the key names, subscription patterns and seals it uses, what it
/// hands its handler, the mutex it takes and which answers it matches.
///
/// Every expected value is written out, never built from anything AtRpc
/// exposes, and nothing here uses a parameter beyond those, so the file also
/// runs against an AtRpc that has no others.
///
/// Catalogue: features/at_client/rpc_narrow_asker.feature
void main() {
  const title = 'AtRpc built without the new parameters is unchanged';

  /// Every line either RPC logger emits at warning or above.
  final warnings = <String>[];

  late MockAtClient atClient;
  late MockNotificationService notifications;
  late List<String> subscribed;
  late List<NotificationParams> sent;
  late List<String> locks;
  late _Callbacks callbacks;

  setUpAll(() {
    for (final logger in [AtRpc.logger, AtRpcClient.logger]) {
      logger.level = 'warning';
      logger.logger.onRecord.listen((r) => warnings.add(r.message));
    }
    registerFallbackValue(NotificationParams());
    registerFallbackValue(FakeUpdateVerbBuilder());
  });

  setUp(() {
    warnings.clear();
    atClient = MockAtClient(posture: PqPosture.legacy);
    notifications = MockNotificationService();
    final remote = MockRemoteSecondary();
    subscribed = [];
    sent = [];
    locks = [];
    callbacks = _Callbacks();
    when(() => atClient.getCurrentAtSign()).thenReturn('@alice');
    when(() => atClient.enrollmentId).thenReturn('e-1');
    when(() => atClient.getRemoteSecondary()).thenReturn(remote);
    when(() => atClient.notificationService).thenReturn(notifications);
    when(() => atClient.isStopped).thenReturn(false);
    when(() => notifications.currentListenerState)
        .thenReturn(NotificationListenerState.listening);
    when(() => notifications.currentListenerStateStream)
        .thenAnswer((_) => const Stream.empty());
    when(() => notifications.subscribe(
        regex: any(named: 'regex'),
        shouldDecrypt: any(named: 'shouldDecrypt'))).thenAnswer((inv) {
      subscribed.add(inv.namedArguments[#regex] as String);
      // NOTE: never done, or a caller's listener would end and fail its call.
      return StreamController<AtNotification>().stream;
    });
    when(() => notifications.notify(any(),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'),
        onSentToSecondary:
            any(named: 'onSentToSecondary'))).thenAnswer((inv) async {
      sent.add(inv.positionalArguments[0] as NotificationParams);
      return NotificationResult();
    });
    when(() => remote.executeVerb(any())).thenAnswer((inv) async {
      locks.add((inv.positionalArguments[0] as VerbBuilder).buildCommand());
      return 'data:-1';
    });
  });

  AtRpc asker() => AtRpc(
      atClient: atClient,
      baseNameSpace: 'testing',
      domainNameSpace: 'old',
      callbacks: callbacks,
      allowList: {},
      isClient: true,
      isServer: false);

  AtRpc answerer({bool enableRequestMutex = false}) => AtRpc(
      atClient: atClient,
      baseNameSpace: 'testing',
      domainNameSpace: 'old',
      callbacks: callbacks,
      allowList: {'@bob'},
      isClient: false,
      isServer: true,
      enableRequestMutex: enableRequestMutex);

  AtNotification requestFromBob(String key, int id) => AtNotification.empty()
    ..id = 'n-$id'
    ..key = key
    ..from = '@bob'
    ..to = '@alice'
    ..value = '{"reqId":$id,"payload":{"q":1}}';

  AtNotification answerFrom(String from, String key, int id) =>
      AtNotification.empty()
        ..id = 'a-$id'
        ..key = key
        ..from = from
        ..to = '@alice'
        ..value = '{"reqId":$id,"respType":"success","payload":{"a":1},'
            '"message":null}';

  test('$title: a request\'s key name and the namespace it is sealed to',
      () async {
    await asker().sendRequest(
        toAtSign: '@bob', request: AtRpcReq(reqId: 42, payload: {'q': 1}));

    final request = sent.single;
    expect(
        request.atKey.toString(), '@bob:request.42.old.__rpcs.testing@alice');
    expect(request.atKey.key, 'request.42.old.__rpcs');
    expect(request.atKey.namespace, 'testing');
    expect(request.sealToNamespace, isNull,
        reason: 'a request is sealed to no namespace of its own choosing');
    expect(request.cryptoProviderId, isNull);
    expect(request.value, '{"reqId":42,"payload":{"q":1}}');
  });

  test('$title: the subscription patterns', () {
    AtRpc(
        atClient: atClient,
        baseNameSpace: 'testing',
        domainNameSpace: 'old',
        callbacks: callbacks,
        allowList: {}).start();

    expect(subscribed, [
      r'request.\d+.old.__rpcs.testing@',
      r'(success|error|ack|nack).\d+.old.__rpcs.testing@'
    ]);
  });

  test(
      '$title: the answer\'s key names, the namespace sealed to and what the '
      'handler is given', () async {
    await answerer().handleRequestNotification(
        requestFromBob('@alice:request.42.old.__rpcs.testing@bob', 42));

    final (request, from) = callbacks.requests.single;
    expect(from, '@bob');
    expect(request.reqId, 42);
    expect(request.payload, {'q': 1});
    expect(request.toJson(), {
      'reqId': 42,
      'payload': {'q': 1}
    });
    expect('$request', '{"reqId":42,"payload":{"q":1}}');
    expect(sent.map((p) => p.atKey.toString()), [
      '@bob:ack.42.old.__rpcs.testing@alice',
      '@bob:success.42.old.__rpcs.testing@alice'
    ]);
    expect(sent.map((p) => p.sealToNamespace), [null, null]);
    expect(sent.last.value,
        '{"reqId":42,"respType":"success","payload":{"answer":42},"message":null}');
  });

  test('$title: a handler written as a function is given the same', () async {
    final handled = <(int, String)>[];
    await AtRpc.server(
            atClient: atClient,
            baseNameSpace: 'testing',
            domainNameSpace: 'old',
            requestHandler: (request, fromAtSign) async {
              handled.add((request.reqId, fromAtSign));
              return AtRpcResp.ack(request: request);
            },
            allowList: {'@bob'.toAtsign()},
            allowAll: false,
            enableRequestMutex: false)
        .handleRequestNotification(
            requestFromBob('@alice:request.43.old.__rpcs.testing@bob', 43));

    expect(handled, [(43, '@bob')]);
  });

  test('$title: the request mutex key', () async {
    await answerer(enableRequestMutex: true).handleRequestNotification(
        requestFromBob('@alice:request.44.old.__rpcs.testing@bob', 44));

    expect(locks, [
      matches(RegExp(r'^update:nc:ttl:30000:isEncrypted:false:immutable:true:'
          r'44\.session_mutexes\.old\.__rpcs\.testing@alice e-1:[0-9a-f]{32}\n$'))
    ]);
    expect(callbacks.requests, hasLength(1));
  });

  test('$title: a request named beneath the base namespace is not taken',
      () async {
    final rpc = AtRpc(
        atClient: atClient,
        baseNameSpace: 'dev.x.atsc',
        domainNameSpace: 'auth_check',
        callbacks: callbacks,
        allowList: {'@bob'},
        isClient: false,
        isServer: true);

    await rpc.handleRequestNotification(requestFromBob(
        '@alice:request.17.auth_check.__rpcs.pump.dev.x.atsc@bob', 17));

    expect(callbacks.requests, isEmpty);
    expect(sent, isEmpty);
    expect(
        warnings.where((m) => m.startsWith('Failed to get request ID from '
            '@alice:request.17.auth_check.__rpcs.pump.dev.x.atsc@bob')),
        hasLength(1));
  });

  test(
      '$title: a request whose payload does not parse is logged with its key '
      'as received', () async {
    await answerer().handleRequestNotification(
        requestFromBob('@alice:request.45.old.__rpcs.testing@bob', 45)
          ..value = 'not json');

    expect(callbacks.requests, isEmpty);
    expect(
        warnings.where((m) => m.startsWith('Failed to deserialize AtRpcReq '
            'from @alice:request.45.old.__rpcs.testing@bob: ')),
        hasLength(1));
  });

  test(
      '$title: which answers complete a request: any from an Atsign it has '
      'asked, matched by id alone', () async {
    final rpc = asker();
    await rpc.sendRequest(
        toAtSign: '@bob', request: AtRpcReq(reqId: 17, payload: {}));
    await rpc.sendRequest(
        toAtSign: '@carol', request: AtRpcReq(reqId: 18, payload: {}));

    await rpc.handleResponseNotification(
        answerFrom('@carol', '@alice:success.17.old.__rpcs.testing@carol', 17));
    await rpc.handleResponseNotification(
        answerFrom('@bob', '@alice:success.17.old.__rpcs.testing@bob', 17));
    await rpc.handleResponseNotification(
        answerFrom('@bob', '@alice:success.17.old.__rpcs.testing@bob', 17));
    await rpc.handleResponseNotification(
        answerFrom('@dave', '@alice:success.17.old.__rpcs.testing@dave', 17));

    expect(callbacks.responses.map((r) => r.reqId), [17, 17, 17],
        reason: "@carol's answer to the request that went to @bob, and both "
            "of @bob's, are handed on; only @dave, never asked, is not");
  });

  test(
      '$title: a request from a sender not on the allow list is ignored, '
      'logged with its key as received', () async {
    final request =
        requestFromBob('@alice:request.47.old.__rpcs.testing@carol', 47)
          ..from = '@carol';
    AtRpc.logger.level = 'finest';
    try {
      await answerer().handleRequestNotification(request);
    } finally {
      AtRpc.logger.level = 'warning';
    }

    expect(callbacks.requests, isEmpty);
    expect(
        warnings.where((m) =>
            m ==
            'Ignoring request from atSign @carol which is not on the '
                'allowList (and allowAll is false) : '
                '@alice:request.47.old.__rpcs.testing@carol'),
        hasLength(1));
    expect(
        warnings.where((m) =>
            m ==
            'Request notification @alice:request.47.old.__rpcs.testing@carol: '
                '$request'),
        hasLength(1),
        reason: 'the detail line names the key as received and the whole '
            'notification');
  });

  test(
      '$title: a request whose every send attempt throws returns once the '
      'attempts run out, without throwing', () async {
    var attempts = 0;
    when(() => notifications.notify(any(),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'),
        onSentToSecondary:
            any(named: 'onSentToSecondary'))).thenAnswer((_) async {
      attempts++;
      throw AtTimeoutException('the atServer did not answer');
    });
    final rpc = asker()..maxSendAttempts = 2;

    await rpc.sendRequest(
        toAtSign: '@bob', request: AtRpcReq(reqId: 46, payload: {}));

    expect(attempts, 2, reason: 'both attempts were made');
    expect(
        warnings.where(
            (m) => m.contains('sending request 46 on attempt 2 - giving up')),
        hasLength(1),
        reason: 'the control: the last attempt failed');
  });

  test('$title: AtRpcClient\'s request and the answers that complete it',
      () async {
    final client = AtRpcClient(
        serverAtsign: '@bob',
        atClient: atClient,
        baseNameSpace: 'testing',
        domainNameSpace: 'old');
    final call = client.call({'q': 2});
    await Future<void>.delayed(Duration.zero);
    final request = sent.single;
    final id = jsonDecode(request.value!)['reqId'] as int;

    await client.rpc.handleResponseNotification(
        answerFrom('@bob', '@alice:success.$id.old.__rpcs.testing@bob', id));
    await client.rpc.handleResponseNotification(
        answerFrom('@bob', '@alice:success.$id.old.__rpcs.testing@bob', id));

    expect(
        request.atKey.toString(), '@bob:request.$id.old.__rpcs.testing@alice');
    expect(request.sealToNamespace, isNull);
    expect(subscribed, [r'(success|error|ack|nack).\d+.old.__rpcs.testing@']);
    expect(await call.timeout(Duration(seconds: 5)), {'a': 1});
    expect(
        warnings.where((m) =>
            m.contains('Ignoring the success response for request $id: no '
                'completer found')),
        hasLength(1),
        reason: 'the repeat is recognised as one');
  });
}
