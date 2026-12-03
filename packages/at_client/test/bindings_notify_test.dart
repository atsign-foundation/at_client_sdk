import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'support/lookup_fakes.dart';
import 'support/notify_rig.dart';
import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';
import 'test_utils/test_crypto_provider.dart';
import 'test_utils/transport.dart';

/// A client of [AtClientBindings], to drive its `notify`.
class _Bound with AtClientBindings {
  @override
  final AtClient atClient;
  @override
  final AtSignLogger logger = AtSignLogger('bindings_notify_test');
  _Bound(this.atClient);
}

/// How many times AtClientBindings.notify sends a notification whose every
/// try fails, by what the failure is.
///
/// Catalogue: features/at_client/bindings_notify.feature, and the
/// AtClientBindings arm of "A notify the poll finds delivered carries no
/// exception" in features/at_client/notify_error_reply.feature.
void main() {
  const b1 = 'A notify the atServer refuses for good is sent once';
  const b2 = 'An error reply a resend may change is sent again';
  const b3 = 'Any other failed notify is sent again up to maxTries';
  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn(level: 'warning');
    registerFallbackValue(NotificationParams.forUpdate(AtKey()));
  });

  setUp(logs.records.clear);

  final atKey = (AtKey.shared('phone', namespace: 'wavi', sharedBy: '@alice')
        ..sharedWith('@bob'))
      .build();

  /// Calls notify on a client whose every send's result carries the next
  /// exception [failure] makes, with [maxTries] when given, and returns the
  /// result and every exception handed out, in order.
  Future<(NotificationResult, List<AtClientException>)> notifyFailing(
      AtClientException Function() failure,
      {int? maxTries}) async {
    final client = MockAtClient();
    final notifications = MockNotificationService();
    when(() => client.notificationService).thenReturn(notifications);
    when(() => client.isStopped).thenReturn(false);
    final failures = <AtClientException>[];
    when(() => notifications.notify(any(),
            checkForFinalDeliveryStatus:
                any(named: 'checkForFinalDeliveryStatus'),
            waitForFinalDeliveryStatus:
                any(named: 'waitForFinalDeliveryStatus'),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError')))
        .thenAnswer((_) async {
      final made = failure();
      failures.add(made);
      return NotificationResult()..atClientException = made;
    });
    final bound = _Bound(client);
    final result = maxTries == null
        ? await bound.notify(atKey, 'v',
            checkForFinalDeliveryStatus: false,
            waitForFinalDeliveryStatus: false,
            ttln: const Duration(minutes: 1))
        : await bound.notify(atKey, 'v',
            checkForFinalDeliveryStatus: false,
            waitForFinalDeliveryStatus: false,
            ttln: const Duration(minutes: 1),
            maxTries: maxTries);
    return (result, failures);
  }

  test(b1, () async {
    final (result, sent) = await notifyFailing(() =>
        AtNotifyErrorReplyException('not authorised', errorCode: 'AT0009'));

    expect(sent, hasLength(1),
        reason: 'a notify the atServer refuses for good is sent once');
    expect(result.atClientException, same(sent.single));
    expect(logs.at('WARNING').where((m) => m.contains('phone')), [
      allOf(contains('the atServer refused it'),
          contains('not sent again'))
    ], reason: 'one warning says the atServer refused it and it was not sent '
        'again');
  });

  test(b2, () async {
    final (result, sent) = await notifyFailing(() =>
        AtNotifyErrorReplyException('Server is paused', errorCode: 'AT0024'));

    expect(sent, hasLength(3),
        reason: 'a paused atServer may answer a resend differently');
    expect(result.atClientException, same(sent.last));
  });

  test(b3, () async {
    final (result, sent) = await notifyFailing(
        () => AtClientException.message('Request timed out'),
        maxTries: 2);

    expect(sent, hasLength(2), reason: 'a timeout is sent maxTries times');
    expect(result.atClientException, same(sent.last));
  });

  group('A notify the poll finds delivered carries no exception', () {
    /// The `notify:` commands AtClientBindings.notify sends, asking for the
    /// final status, through a real notification service whose atServer
    /// takes each notify but whose reply is lost, and whose status call
    /// answers [status]; with the result it returns.
    Future<(NotificationResult, List<String>)> notifyReplyLost(
        String status) async {
      final client = NotifyingClient();
      final finder = MockSecondaryAddressFinder();
      when(() => finder.findSecondary(any()))
          .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1));
      final sealing = CipherProvider();
      when(() => client.getPreferences()).thenAnswer((_) =>
          AtClientPreference()
            ..namespace = 'wavi'
            ..crypto = CryptoConfig(
                defaultProviderId: sealing.id, providers: [sealing]));
      final notifies = <String>[];
      when(() => client.getRemoteSecondary()).thenReturn(RemoteSecondary(
          '@alice', loopbackPreference(),
          atLookUp: ScriptedAtLookUp((command) async {
            if (!command.startsWith('notify:')) return 'data:ok';
            notifies.add(command);
            return '';
          }),
          lookUps: loopbackLookUps()));
      when(() => client.notifyStatus(any())).thenAnswer((_) async => status);
      when(() => client.isStopped).thenReturn(false);
      final service = await NotificationServiceImpl.create(client,
          monitor: IdleMonitor(), secondaryAddressFinder: finder);
      when(() => client.notificationService).thenReturn(service);

      final result = await _Bound(client).notify(atKey, 'v',
          checkForFinalDeliveryStatus: true,
          waitForFinalDeliveryStatus: true,
          ttln: const Duration(minutes: 1));
      return (result, notifies);
    }

    test('through AtClientBindings.notify', () async {
      final (result, notifies) = await notifyReplyLost('data:delivered');

      expect(notifies, hasLength(1),
          reason: 'a notify the poll finds delivered is sent once');
      expect(result.notificationStatusEnum, NotificationStatusEnum.delivered);
      expect(result.atClientException, isNull);
    });

    test('the control: a lost reply the poll does not find delivered',
        () async {
      final (result, notifies) = await notifyReplyLost('data:null');

      expect(notifies, hasLength(3),
          reason: 'a send nothing says was delivered is sent maxTries times');
      expect(result.atClientException, isNotNull);
    });
  });
}
