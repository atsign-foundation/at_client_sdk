import 'dart:async';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'support/lookup_fakes.dart';
import 'support/notify_rig.dart';
import 'test_utils/mocks.dart';
import 'test_utils/test_crypto_provider.dart';
import 'test_utils/transport.dart';
import 'test_utils/virtual_timers.dart';

class _Callbacks implements AtRpcCallbacks {
  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) =>
      throw UnimplementedError();

  @override
  Future<void> handleResponse(AtRpcResp response) async {}
}

/// A monitor that says it is listening, which AtRpc waits for before it asks.
class _ListeningMonitor extends IdleMonitor {
  @override
  NotificationListenerState get currentState =>
      NotificationListenerState.listening;
  @override
  Stream<NotificationListenerState> get currentStateStream =>
      const Stream.empty();
}

/// What a client does when a gate refuses what it sends. Each send goes
/// through a real NotificationServiceImpl and RemoteSecondary, whose atServer
/// is scripted.
///
/// Catalogue: features/at_client/gate_refusals.feature
void main() {
  const s1 = "A notification the client's own atServer refuses is reported "
      'once, and not sent again';
  const s2 = 'A request AtRpc sends to an Atsign the gate refuses is not '
      'retried';
  const s3 = 'A notification a gate refuses at delivery reaches the '
      'application as a failure';

  final client = NotifyingClient();
  final finder = MockSecondaryAddressFinder();
  final services = <NotificationServiceImpl>[];
  late List<String> notified;
  late int statusAsks;

  setUpAll(() => when(() => finder.findSecondary(any()))
      .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1)));

  setUp(() {
    notified = [];
    statusAsks = 0;
  });

  tearDown(() async {
    for (final service in services) {
      await service.stop();
    }
    services.clear();
  });

  /// A service whose atServer answers each `notify:` with [notifyReply] and
  /// each `notify:status` with [status].
  Future<NotificationServiceImpl> serviceReplying(String notifyReply,
      {String status = 'data:delivered'}) async {
    final sealing = CipherProvider();
    when(() => client.getPreferences()).thenAnswer((_) => AtClientPreference()
      ..namespace = 'wavi'
      ..crypto =
          CryptoConfig(defaultProviderId: sealing.id, providers: [sealing]));
    when(() => client.notifyStatus(any())).thenAnswer((_) async {
      statusAsks++;
      return status;
    });
    when(() => client.getRemoteSecondary()).thenReturn(
        RemoteSecondary('@alice', loopbackPreference(),
            atLookUp: ScriptedAtLookUp((command) async {
      if (!command.startsWith('notify:')) return 'data:ok';
      notified.add(command);
      return notifyReply;
    }), lookUps: loopbackLookUps()));
    final service = await NotificationServiceImpl.create(client,
        monitor: _ListeningMonitor(),
        secondaryAddressFinder: finder) as NotificationServiceImpl;
    services.add(service);
    return service;
  }

  NotificationParams toChuck() => NotificationParams.forUpdate(
      (AtKey.shared('phone', namespace: 'wavi', sharedBy: '@alice')
            ..sharedWith('@chuck'))
          .build(),
      value: 'v');

  const refused = 'error:AT0033-Not accepted : chat is closed to @chuck';

  for (final wait in [true, false]) {
    test('$s1, waitForFinalDeliveryStatus $wait', () async {
      final service = await serviceReplying(refused);
      final clock = VirtualTimers();
      var errors = 0;

      final result = await clock
          .run(() => service.notify(toChuck(),
              waitForFinalDeliveryStatus: wait, onError: (_) => errors++))
          .timeout(const Duration(seconds: 10),
              onTimeout: () => fail('notify is waiting for a final status'));
      await pumpEventQueue();

      expect(notified, hasLength(1), reason: 'the notification is sent once');
      expect(result.notificationStatusEnum, NotificationStatusEnum.undelivered);
      expect(
          result.atClientException,
          isA<AtNotifyErrorReplyException>()
              .having((e) => e.errorCode, 'errorCode', 'AT0033')
              .having((e) => e.isRefusedForGood, 'isRefusedForGood', isTrue));
      expect(errors, 1, reason: 'onError is called once');
      expect(clock.held, isEmpty,
          reason: 'no pause was begun, so nothing is left that could ask');
      expect(statusAsks, 0, reason: 'the final status is not asked for');
    });
  }

  test(s2, () async {
    final service = await serviceReplying(refused);
    when(() => client.notificationService).thenReturn(service);
    when(() => client.isStopped).thenReturn(false);
    final rpc = AtRpc(
        atClient: client,
        baseNameSpace: 'wavi',
        domainNameSpace: 'auth_check',
        callbacks: _Callbacks(),
        allowList: {'@chuck'},
        isClient: true,
        isServer: false)
      ..maxSendAttempts = 2;

    await expectLater(
        rpc.sendRequest(
            toAtSign: '@chuck',
            request: AtRpcReq(reqId: 17, payload: const {'ask': 1})),
        throwsA(isA<AtNotifyErrorReplyException>()
            .having((e) => e.errorCode, 'errorCode', 'AT0033')));

    expect(notified, hasLength(1), reason: 'one notify is sent');
  });

  for (final wait in [true, false]) {
    test('$s3, waitForFinalDeliveryStatus $wait', () async {
      final service = await serviceReplying('data:ok', status: 'data:refused');
      final clock = VirtualTimers();
      var errors = 0, successes = 0;

      final sent = clock.run(() => service.notify(toChuck(),
          waitForFinalDeliveryStatus: wait,
          onSuccess: (_) => successes++,
          onError: (_) => errors++));
      (await clock.next().timeout(const Duration(seconds: 10),
              onTimeout: () => fail('notify asks for no final status')))
          .fire();
      final result = await sent;
      await pumpEventQueue();

      expect(statusAsks, 1, reason: 'the control: the status was asked for');
      expect(errors, 1, reason: 'onError is called once');
      expect(successes, 0, reason: 'onSuccess is not called');
      expect(result.notificationStatusEnum, NotificationStatusEnum.undelivered);
      expect(
          result.atClientException,
          isA<AtClientException>()
              .having((e) => e.message, 'message', contains('a gate refused')));
    });
  }
}
