import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/src/transformer/request_transformer/notify_request_transformer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/mocks.dart';

class _Callbacks implements AtRpcCallbacks {
  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) =>
      throw UnimplementedError();

  @override
  Future<void> handleResponse(AtRpcResp response) async {}
}

/// What AtRpc.sendRequest and AtRpcClient.call do when a request cannot be
/// sent. The first three scenarios run in two arms that differ in
/// answererNameSpace alone; the arm with it is the control.
///
/// Catalogue: features/at_client/rpc_send_failure.feature
void main() {
  const s1 = 'A failure notify reports is thrown once the attempts run out';
  const s2 = 'A request notify refuses to encrypt is thrown at once';
  const s3 = 'A request whose every attempt throws is thrown once the attempts '
      'run out';
  const s4 = 'An AtRpcClient call completes with the error when its request '
      'cannot be sent';
  const s5 = 'A request the atServer refuses for good is thrown at once';
  const s6 = 'An error reply a resend may change is thrown once the attempts '
      'run out';
  const key = '@bob:request.17.auth_check.__rpcs.pump.dev.x.atsc@alice';
  const arms = {
    'without answererNameSpace': null,
    'with answererNameSpace (the control)': 'dev.x.atsc',
  };

  final logged = <String>[];

  late MockAtClient atClient;
  late MockNotificationService notifications;
  late int attempts;

  setUpAll(() {
    for (final logger in [AtRpc.logger, AtRpcClient.logger]) {
      logger.level = 'info';
      logger.logger.onRecord.listen((r) => logged.add(r.message));
    }
    registerFallbackValue(NotificationParams());
  });

  /// A client at [posture]; at pqActive it seals under the post-quantum
  /// providers over a key ring holding no key.
  void client({PqPosture posture = PqPosture.legacy}) {
    atClient = MockAtClient(posture: posture);
    if (posture == PqPosture.pqActive) {
      final ring = InMemoryNskeyKeyRing();
      final cache = ContentKeyCache();
      final data = SymmetricAesGcmProvider(
          cache: cache, ckManager: CkManager(cache: cache, keyRing: ring));
      atClient.getPreferences().crypto = CryptoConfig(
          defaultProviderId: data.id,
          providers: [data, NskeyProvider(keyRing: ring, cache: cache)],
          keyRing: ring);
    }
    notifications = MockNotificationService();
    when(() => atClient.getCurrentAtSign()).thenReturn('@alice');
    when(() => atClient.notificationService).thenReturn(notifications);
    when(() => atClient.isStopped).thenReturn(false);
    when(() => notifications.currentListenerState)
        .thenReturn(NotificationListenerState.listening);
    when(() => notifications.currentListenerStateStream)
        .thenAnswer((_) => const Stream.empty());
    when(() => notifications.subscribe(
            regex: any(named: 'regex'),
            shouldDecrypt: any(named: 'shouldDecrypt')))
        .thenAnswer((_) => StreamController<AtNotification>().stream);
  }

  setUp(() {
    logged.clear();
    attempts = 0;
    client();
  });

  /// Has every notify answer with [answer], given the attempt's number and
  /// what was notified.
  void notifyAnswers(
      Future<NotificationResult> Function(int attempt, NotificationParams p)
          answer) {
    when(() => notifications.notify(any(),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'),
        onSentToSecondary:
            any(named: 'onSentToSecondary'))).thenAnswer((inv) => answer(
        ++attempts, inv.positionalArguments.first as NotificationParams));
  }

  /// Has notify seal each notification as the notification service does,
  /// reporting what sealing threw in the result as it does.
  void notifySeals() => notifyAnswers((_, params) async {
        final result = NotificationResult()..notificationID = params.id;
        try {
          await NotificationRequestTransformer(atClient).transform(params);
        } on AtException catch (e) {
          result.atClientException = AtExceptionManager.createException(e);
        }
        return result;
      });

  AtRpc asker(String? answererNameSpace) => AtRpc(
      atClient: atClient,
      baseNameSpace: 'pump.dev.x.atsc',
      domainNameSpace: 'auth_check',
      answererNameSpace: answererNameSpace,
      callbacks: _Callbacks(),
      allowList: {},
      isClient: true,
      isServer: false);

  /// What [rpc]'s request 17 to @bob threw, or null when it returned.
  Future<Object?> thrownBySend(AtRpc rpc) async {
    try {
      await rpc.sendRequest(
          toAtSign: '@bob', request: AtRpcReq(reqId: 17, payload: {}));
    } catch (e) {
      return e;
    }
    return null;
  }

  for (final MapEntry(key: arm, value: answererNameSpace) in arms.entries) {
    test('$s1, $arm', () async {
      final reported = <AtClientException>[];
      notifyAnswers((attempt, params) async {
        final failure = AtExceptionManager.createException(
            AtTimeoutException('attempt $attempt timed out'));
        reported.add(failure);
        return NotificationResult()
          ..notificationID = params.id
          ..atClientException = failure;
      });
      final rpc = asker(answererNameSpace)..maxSendAttempts = 2;

      final thrown = await thrownBySend(rpc);

      expect(attempts, 2,
          reason: 'a failure notify reports is retried like one it throws');
      expect(thrown, same(reported.last),
          reason: 'sendRequest throws the failure the last attempt reported '
              'rather than returning normally');
      expect(logged, isNot(contains('Notification $key sent')),
          reason: 'a request notify reported a failure for is not logged as '
              'sent');
      expect(
          logged,
          contains('Exception "Exception: attempt 2 timed out" sending '
              'request 17 on attempt 2 - giving up'),
          reason: "the failure's text is logged quoted");
    });

    test('$s2, $arm', () async {
      client(posture: PqPosture.pqActive);
      notifySeals();
      final rpc = asker(answererNameSpace)..maxSendAttempts = 2;

      final thrown = await thrownBySend(rpc);

      expect(attempts, 1, reason: 'a refusal notify gives is not retried');
      expect(thrown, isA<NamespaceKeyUnavailableException>(),
          reason: 'sendRequest throws the refusal notify gave rather than '
              'returning normally');
      expect(logged, isNot(contains('Notification $key sent')),
          reason: 'a request notify refused is not logged as sent');
    });

    test('$s3, $arm', () async {
      final failures = <AtTimeoutException>[];
      notifyAnswers((attempt, _) async {
        final failure = AtTimeoutException('attempt $attempt timed out');
        failures.add(failure);
        throw failure;
      });
      final rpc = asker(answererNameSpace)..maxSendAttempts = 2;

      final thrown = await thrownBySend(rpc);

      expect(attempts, 2, reason: 'a failure that throws is retried');
      expect(thrown, same(failures.last),
          reason: "sendRequest throws the last attempt's exception rather "
              'than returning normally');
    });

    /// Has every notify report the atServer's error reply with [code].
    List<AtNotifyErrorReplyException> notifyRepliedWith(String code) {
      final reported = <AtNotifyErrorReplyException>[];
      notifyAnswers((attempt, params) async {
        final failure = AtNotifyErrorReplyException(
            'reply $attempt to the notify',
            errorCode: code);
        reported.add(failure);
        return NotificationResult()
          ..notificationID = params.id
          ..atClientException = failure;
      });
      return reported;
    }

    test('$s5, $arm', () async {
      final reported = notifyRepliedWith('AT0009');
      final rpc = asker(answererNameSpace)..maxSendAttempts = 2;

      final thrown = await thrownBySend(rpc);

      expect(attempts, 1,
          reason: 'a request the atServer refuses for good is not sent again');
      expect(thrown, same(reported.single),
          reason: 'sendRequest throws the refusal notify reported');
      expect(logged, isNot(contains('Notification $key sent')),
          reason: 'a request the atServer refused is not logged as sent');
    });

    test('$s6, $arm', () async {
      final reported = notifyRepliedWith('AT0024');
      final rpc = asker(answererNameSpace)..maxSendAttempts = 2;

      final thrown = await thrownBySend(rpc);

      expect(attempts, 2,
          reason: 'an error reply a resend may change is sent again');
      expect(thrown, same(reported.last),
          reason: 'sendRequest throws the failure the last attempt reported');
      expect(logged, isNot(contains('Notification $key sent')),
          reason: 'a request the atServer refused is not logged as sent');
    });
  }

  test(s4, () async {
    client(posture: PqPosture.pqActive);
    notifySeals();
    final rpcClient = AtRpcClient(
        serverAtsign: '@bob',
        atClient: atClient,
        baseNameSpace: 'pump.dev.x.atsc',
        domainNameSpace: 'auth_check');

    await expectLater(
        rpcClient.call({'device': 'pump'}).timeout(const Duration(seconds: 5),
            onTimeout: () => fail('the call waited for an answer')),
        throwsA(isA<NamespaceKeyUnavailableException>()),
        reason: 'the call completes with the refusal notify gave');
    expect(rpcClient.completerMap, isEmpty, reason: 'no answer is waited for');
  });

  test(
      'An AtRpcClient call whose answer arrives while its send is still '
      'failing completes with the answer', () async {
    final rpcClient = AtRpcClient(
        serverAtsign: '@bob',
        atClient: atClient,
        baseNameSpace: 'pump.dev.x.atsc',
        domainNameSpace: 'auth_check')
      ..rpc.maxSendAttempts = 2;
    notifyAnswers((attempt, params) async {
      if (attempt == 2) {
        final id = jsonDecode(params.value!)['reqId'] as int;
        await rpcClient.rpc.handleResponseNotification(AtNotification.empty()
          ..id = 'a-$id'
          ..key = '@alice:success.$id.auth_check.__rpcs.pump.dev.x.atsc@bob'
          ..from = '@bob'
          ..to = '@alice'
          ..value = '{"reqId":$id,"respType":"success","payload":{"a":42},'
              '"message":null}');
      }
      return NotificationResult()
        ..notificationID = params.id
        ..atClientException = AtExceptionManager.createException(
            AtTimeoutException('attempt $attempt timed out'));
    });

    Object? outcome;
    try {
      outcome = await rpcClient
          .call({'device': 'pump'}).timeout(const Duration(seconds: 5));
    } catch (e) {
      outcome = e;
    }

    expect(attempts, 2, reason: 'the control: both attempts failed');
    expect(outcome, {'a': 42},
        reason: 'an answer that arrived while the send was failing is the '
            "call's result, not the send's error");
  });
}
