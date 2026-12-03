import 'dart:async';

import 'package:at_client/at_client.dart';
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

/// What AtRpc.sendRequest does when notify fails: the asker is told, whether
/// or not it was built with answererNameSpace. The two arms differ in
/// answererNameSpace alone.
void main() {
  const key = '@bob:request.17.auth_check.__rpcs.pump.dev.x.atsc@alice';
  const arms = {
    'an asker built without answererNameSpace': null,
    'an asker built with answererNameSpace': 'dev.x.atsc',
  };

  final logged = <String>[];

  late MockAtClient atClient;
  late MockNotificationService notifications;
  late int attempts;

  setUpAll(() {
    AtRpc.logger.level = 'info';
    AtRpc.logger.logger.onRecord.listen((r) => logged.add(r.message));
    registerFallbackValue(NotificationParams());
  });

  setUp(() {
    logged.clear();
    attempts = 0;
    atClient = MockAtClient(posture: PqPosture.legacy);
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
  });

  /// Has every notify do [fail] with the attempt's number.
  void notifyFails(Future<NotificationResult> Function(int attempt) fail) {
    when(() => notifications.notify(any(),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'),
        onSentToSecondary: any(
            named: 'onSentToSecondary'))).thenAnswer((_) => fail(++attempts));
  }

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
    test(
        '$arm: a request whose notify result carries the atServer\'s refusal '
        'throws that refusal and is not logged as sent', () async {
      final refusal = AtExceptionManager.createException(UnAuthorizedException(
          'UnAuthorized client in request : Connection with enrollment ID e-1 '
          'is not authorized to notify key: $key'));
      notifyFails((_) async => NotificationResult()
        ..notificationID = 'n-$attempts'
        ..notificationStatusEnum = NotificationStatusEnum.undelivered
        ..atClientException = refusal);
      final rpc = asker(answererNameSpace)..maxSendAttempts = 1;

      final thrown = await thrownBySend(rpc);

      expect(attempts, 1, reason: 'the control: notify was called');
      expect(thrown, same(refusal),
          reason: 'sendRequest must not return normally when notify reports '
              'a failure: it throws the refusal notify reported');
      expect(logged, isNot(contains('Notification $key sent')),
          reason: 'a request notify refused is not logged as sent');
    });

    test(
        '$arm: a request whose every send attempt throws throws the last '
        'attempt\'s exception once the attempts run out', () async {
      final failures = <AtTimeoutException>[];
      notifyFails((attempt) async {
        final failure = AtTimeoutException('attempt $attempt timed out');
        failures.add(failure);
        throw failure;
      });
      final rpc = asker(answererNameSpace)..maxSendAttempts = 2;

      final thrown = await thrownBySend(rpc);

      expect(attempts, 2, reason: 'the control: both attempts were made');
      expect(thrown, same(failures.last),
          reason: 'sendRequest must not return normally when every attempt '
              'fails: it throws the last attempt\'s exception');
      expect(logged, isNot(contains('Notification $key sent')),
          reason: 'a request no attempt sent is not logged as sent');
    });
  }
}
