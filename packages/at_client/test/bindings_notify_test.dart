import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_commons/at_builders.dart';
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

/// A provider that, before sealing, looks up the recipient's public key
/// through the client's atServer, as sealing to a recipient does.
class _LookingUpProvider extends CipherProvider {
  _LookingUpProvider() : super('looking-up');

  @override
  Future<String> encrypt(
      CryptoContext context, AtKey atKey, String value) async {
    await context.atClient
        .getRemoteSecondary()!
        .executeVerb(PLookupVerbBuilder()
          ..atKey = (AtKey()
            ..key = 'publickey'
            ..sharedBy = atKey.sharedWith));
    return super.encrypt(context, atKey, value);
  }
}

/// A notification service that counts the calls to its notify before
/// handing each to [inner].
class _Counting extends Fake implements NotificationService {
  _Counting(this.inner);

  final NotificationService inner;
  int calls = 0;

  @override
  Future<NotificationResult> notify(NotificationParams notificationParams,
      {bool waitForFinalDeliveryStatus = true,
      bool checkForFinalDeliveryStatus = true,
      bool encryptValue = true,
      Function(NotificationResult)? onSuccess,
      Function(NotificationResult)? onError,
      Function(NotificationResult)? onSentToSecondary}) {
    calls++;
    return inner.notify(notificationParams,
        waitForFinalDeliveryStatus: waitForFinalDeliveryStatus,
        checkForFinalDeliveryStatus: checkForFinalDeliveryStatus,
        encryptValue: encryptValue,
        onSuccess: onSuccess,
        onError: onError,
        onSentToSecondary: onSentToSecondary);
  }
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
  const b4 = 'A notify refused while sealing is tried once';
  const b5 = 'A notify whose sealed value is longer than maxDataSize is tried '
      'once';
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
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'))).thenAnswer((_) async {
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
    expect(
        logs.at('WARNING').where((m) => m.contains('phone')),
        [
          allOf(contains('the atServer refused it'), contains('not sent again'))
        ],
        reason: 'one warning says the atServer refused it and it was not sent '
            'again');
  });

  group(b4, () {
    final refusals = <AtClientException Function()>[
      () => LegacyEncryptionRefusedException('phone.wavi', 'no namespace key'),
      () => CryptoProviderNotRegistered('no provider is registered for "pq-1"'),
      () => NamespaceKeyUnavailableException('@bob', 'wavi'),
      () => ContentKeyFilingRefusedException(
          '@bob', 'wavi', 'no grant lets this enrollment file it'),
    ];
    for (final refusal in refusals) {
      test('${refusal().runtimeType}', () async {
        final (result, sent) = await notifyFailing(refusal);

        expect(sent, hasLength(1),
            reason: 'a notify refused while sealing is tried once');
        expect(result.atClientException, same(sent.single));
        expect(logs.at('WARNING').where((m) => m.contains('phone')),
            [allOf(contains('notify refused it'), contains('not sent again'))],
            reason: 'one warning says notify refused it and it was not sent '
                'again');
      });
    }
  });

  /// Calls notify through a real notification service that seals [value] with
  /// [provider] under [maxDataSize], whose atServer answers each command with
  /// [reply]; returns the result, the calls to notify and the commands sent.
  Future<(NotificationResult, int, List<String>)> notifyThroughService(
      {required CryptoProvider provider,
      required String value,
      int? maxDataSize,
      Future<String?> Function(String command)? reply}) async {
    final client = NotifyingClient();
    final finder = MockSecondaryAddressFinder();
    when(() => finder.findSecondary(any()))
        .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1));
    final defaults = AtClientPreference();
    when(() => client.getPreferences()).thenAnswer((_) => AtClientPreference()
      ..namespace = 'wavi'
      ..maxDataSize = maxDataSize ?? defaults.maxDataSize
      ..crypto =
          CryptoConfig(defaultProviderId: provider.id, providers: [provider]));
    final commands = <String>[];
    when(() => client.getRemoteSecondary()).thenReturn(
        RemoteSecondary('@alice', loopbackPreference(),
            atLookUp: ScriptedAtLookUp((command) async {
      commands.add(command);
      return reply == null ? 'data:ok' : reply(command);
    }), lookUps: loopbackLookUps()));
    when(() => client.isStopped).thenReturn(false);
    final service = _Counting(await NotificationServiceImpl.create(client,
        monitor: IdleMonitor(), secondaryAddressFinder: finder));
    when(() => client.notificationService).thenReturn(service);

    final result = await _Bound(client).notify(atKey, value,
        checkForFinalDeliveryStatus: false,
        waitForFinalDeliveryStatus: false,
        ttln: const Duration(minutes: 1));
    return (result, service.calls, commands);
  }

  test(b5, () async {
    final (result, calls, commands) = await notifyThroughService(
        provider: CipherProvider(),
        value: 'a value of more than four',
        maxDataSize: 4);

    expect(calls, 1, reason: 'a value too long to send is tried once');
    expect(commands, isNot(contains(startsWith('notify:'))),
        reason: 'the control: no notify: was sent');
    expect(result.atClientException?.message,
        contains('exceeds the maximum allowed length'));
    expect(logs.at('WARNING').where((m) => m.contains('phone')),
        [allOf(contains('notify refused it'), contains('not sent again'))],
        reason: 'one warning says notify refused it and it was not sent '
            'again');
  });

  test(
      'the control: a key lookup answered with the code of a value too large '
      'is tried maxTries times', () async {
    final provider = _LookingUpProvider();
    final (result, calls, commands) = await notifyThroughService(
        provider: provider,
        value: 'v',
        reply: (command) async => command.startsWith('plookup:')
            ? 'error:AT0005-The length of value exceeds the maximum allowed '
                'length'
            : 'data:ok');

    expect(result.atClientException, isNotNull,
        reason: 'the control: the lookup failed');
    expect(calls, 3,
        reason: "another Atsign's atServer cannot make a lookup's error pass "
            'for a value too large');
    expect(commands.where((c) => c.startsWith('plookup:')), hasLength(3));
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
      when(() => client.getPreferences()).thenAnswer((_) => AtClientPreference()
        ..namespace = 'wavi'
        ..crypto =
            CryptoConfig(defaultProviderId: sealing.id, providers: [sealing]));
      final notifies = <String>[];
      when(() => client.getRemoteSecondary()).thenReturn(
          RemoteSecondary('@alice', loopbackPreference(),
              atLookUp: ScriptedAtLookUp((command) async {
        if (!command.startsWith('notify:')) return 'data:ok';
        notifies.add(command);
        return '';
      }), lookUps: loopbackLookUps()));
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
