import 'dart:async';

import 'package:at_client/at_client_io.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/service/notification_service_impl.dart';
import 'package:at_lookup/at_lookup.dart' show AtLookUpException;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'support/lookup_fakes.dart';
import 'support/notify_rig.dart';
import 'test_utils/mocks.dart';
import 'test_utils/test_crypto_provider.dart';
import 'test_utils/transport.dart';
import 'test_utils/virtual_timers.dart';

/// A provider whose sealing is refused with [refusal].
class _RefusingProvider extends CipherProvider {
  _RefusingProvider(this.refusal) : super('refusing');

  final AtClientException refusal;

  @override
  Future<String> encrypt(CryptoContext context, AtKey atKey, String value) =>
      throw refusal;
}

/// What NotificationResult.thrown holds after NotificationService.notify.
/// Each notify goes through a real RemoteSecondary whose lookup answers as
/// the test scripts it, and each notify:status is answered by the test.
///
/// Catalogue: features/at_client/notify_result_thrown.feature
void main() {
  const t1 = 'A failure notify reports as a plain AtClientException keeps what '
      'was thrown';
  const t2 = 'A failure raised as an AtClientException is what thrown holds';
  const t3 = 'A result with no failure has no thrown';
  const t4 = 'A notify that stopped asking for the final status reports a '
      'timeout in atClientException and thrown';
  const t5 = 'A send whose reply timed out does not look like the stop';

  final client = NotifyingClient();
  final finder = MockSecondaryAddressFinder();
  final monitor = IdleMonitor();
  final services = <NotificationServiceImpl>[];

  setUpAll(() {
    when(() => finder.findSecondary(any()))
        .thenAnswer((_) async => SecondaryAddress('127.0.0.1', 1));
  });

  tearDown(() async {
    for (final service in services) {
      await service.stop();
    }
    services.clear();
  });

  AtKey phone() => (AtKey.shared('phone', namespace: 'wavi', sharedBy: '@alice')
        ..sharedWith('@bob'))
      .build();

  /// The calls to `notify:status` the client makes from now on, each
  /// answered by [answer].
  List<String> statusAnswers(Future<String> Function() answer) {
    final asked = <String>[];
    when(() => client.notifyStatus(any())).thenAnswer((i) {
      asked.add(i.positionalArguments.single as String);
      return answer();
    });
    return asked;
  }

  /// A service sealing with [provider] whose atServer answers each `notify:`
  /// with [notifyReply], or whose lookup throws [notifyThrows] for it,
  /// recording each command sent in [commands], and whose recipient is
  /// looked up through [addressFinder].
  Future<NotificationServiceImpl> serviceReplying(
      {String notifyReply = 'data:ok',
      Object? notifyThrows,
      CryptoProvider? provider,
      List<String>? commands,
      SecondaryAddressFinder? addressFinder}) async {
    final sealing = provider ?? CipherProvider();
    when(() => client.getPreferences()).thenAnswer((_) => AtClientPreference()
      ..namespace = 'wavi'
      ..crypto =
          CryptoConfig(defaultProviderId: sealing.id, providers: [sealing]));
    when(() => client.getRemoteSecondary()).thenReturn(
        RemoteSecondary('@alice', loopbackPreference(),
            atLookUp: ScriptedAtLookUp((command) async {
      commands?.add(command);
      if (!command.startsWith('notify:')) return 'data:ok';
      if (notifyThrows != null) throw notifyThrows;
      return notifyReply;
    }), lookUps: loopbackLookUps()));
    final service = await NotificationServiceImpl.create(client,
            monitor: monitor, secondaryAddressFinder: addressFinder ?? finder)
        as NotificationServiceImpl;
    services.add(service);
    return service;
  }

  test(t1, () async {
    final timeout = AtTimeoutException('the atDirectory did not answer');
    final timingOut = MockSecondaryAddressFinder();
    when(() => timingOut.findSecondary(any())).thenThrow(timeout);
    final asked = statusAnswers(() async => 'data:null');
    final commands = <String>[];
    final service =
        await serviceReplying(commands: commands, addressFinder: timingOut);

    final result =
        await service.notify(NotificationParams.forUpdate(phone(), value: 'v'));

    expect(result.atClientException.runtimeType, AtClientException,
        reason: 'the timeout is reported as a plain AtClientException');
    expect(result.thrown, same(timeout),
        reason: "the result's thrown is the AtTimeoutException");
    expect(commands, isNot(contains(startsWith('notify:'))),
        reason: 'notify: is not sent');
    expect(asked, hasLength(1),
        reason: 'notify:status is asked, as for any failure but a refusal');
  });

  test(t2, () async {
    final refusal =
        LegacyEncryptionRefusedException('phone.wavi', 'no namespace key');
    final commands = <String>[];
    final service = await serviceReplying(
        provider: _RefusingProvider(refusal), commands: commands);

    final result =
        await service.notify(NotificationParams.forUpdate(phone(), value: 'v'));

    expect(result.atClientException, same(refusal),
        reason: 'the control: the refusal is the result\'s exception');
    expect(result.thrown, same(result.atClientException),
        reason: "the result's thrown is its atClientException");
  });

  test(t3, () async {
    final asked = statusAnswers(() async => 'data:delivered');
    final service = await serviceReplying(notifyReply: '');

    final result = await service.notify(
        NotificationParams.forUpdate(phone(), value: 'v'),
        checkForFinalDeliveryStatus: true);

    expect(asked, hasLength(1), reason: 'the control: the poll asked');
    expect(result.notificationStatusEnum, NotificationStatusEnum.delivered);
    expect(result.atClientException, isNull);
    expect(result.thrown, isNull,
        reason: 'a result with no failure has no thrown');
  });

  test(t4, () async {
    statusAnswers(() async => 'data:queued');
    final service = await serviceReplying();
    service.finalStatusWaitLimit = const Duration(seconds: 1);

    final result = await service
        .notify(NotificationParams.forUpdate(phone(), value: 'v'))
        .timeout(const Duration(seconds: 10));

    expect(result.atClientException?.message, contains('was not known'),
        reason: 'the control: notify stopped asking');
    expect(result.atClientException, isA<AtTimeoutException>(),
        reason: "the result's atClientException is an AtTimeoutException");
    expect(result.thrown, same(result.atClientException),
        reason: "and its thrown is that same exception");
  });

  test(t5, () async {
    final asked = statusAnswers(() async => 'data:null');
    final service = await serviceReplying(
        notifyThrows: AtLookUpException(
            'AT0023', 'Waited for 10000 millis. No response',
            cause: AtTimeoutException('no response')));

    final result = await service
        .notify(NotificationParams.forUpdate(phone(), value: 'v'))
        .timeout(const Duration(seconds: 10));

    expect(result.thrown, isA<AtTimeoutException>(),
        reason: 'the control: the send timed out, as a lost reply does');
    expect(asked, hasLength(1), reason: 'and its final status was asked');
    expect(result.atClientException, isNotNull);
    expect(result.atClientException, isNot(isA<AtTimeoutException>()),
        reason: "only the stop leaves an AtTimeoutException in the result's "
            'atClientException');
  });

  group(
      'thrown is set only beside atClientException, and is null where notify '
      'made the failure itself, except when it stops asking for a final '
      'status', () {
    /// Checks that [result]'s thrown is set only when its atClientException
    /// is.
    void expectPaired(NotificationResult result) {
      if (result.thrown != null) {
        expect(result.atClientException, isNotNull,
            reason: 'thrown != null implies atClientException != null');
      }
    }

    test('a lost reply, with no poll', () async {
      final clock = VirtualTimers();
      final asked = statusAnswers(() async => 'data:null');
      final service = await serviceReplying(notifyReply: '');

      final result = await clock
          .run(() => service.notify(
              NotificationParams.forUpdate(phone(), value: 'v'),
              checkForFinalDeliveryStatus: false))
          .timeout(const Duration(seconds: 10),
              onTimeout: () => fail('notify has not returned, and has made '
                  '${clock.held.length} timers'));
      await pumpEventQueue();
      expect(clock.held, isEmpty,
          reason: 'no pause was begun, so nothing is left that could ask');

      expectPaired(result);
      expect(result.atClientException, isNotNull);
      expect(result.thrown?.message, result.atClientException!.message,
          reason: 'thrown is what the lost reply threw');
      expect(asked, isEmpty, reason: 'notify:status is not asked');
    });

    test('a lost reply, then the atServer reports it undelivered', () async {
      statusAnswers(() async => 'data:undelivered');
      final service = await serviceReplying(notifyReply: '');

      final result = await service
          .notify(NotificationParams.forUpdate(phone(), value: 'v'));

      expectPaired(result);
      expect(result.atClientException?.message,
          'Unable to connect to secondary server',
          reason: 'the control: notify made this failure itself');
      expect(result.thrown, isNull,
          reason: 'notify made the failure, so nothing was thrown');
    });

    test('a lost reply, then the service stops while it polls', () async {
      final asking = Completer<void>();
      statusAnswers(() async {
        if (!asking.isCompleted) asking.complete();
        return 'data:queued';
      });
      final service = await serviceReplying(notifyReply: '');

      final outcome =
          service.notify(NotificationParams.forUpdate(phone(), value: 'v'));
      await asking.future.timeout(const Duration(seconds: 5));
      service.stopAllSubscriptions();
      final result = await outcome.timeout(const Duration(seconds: 5));

      expectPaired(result);
      expect(result.atClientException?.message, startsWith('Stopped before'),
          reason: 'the control: notify made this failure itself');
      expect(result.thrown, isNull,
          reason: 'notify made the failure, so nothing was thrown');
    });

    final AtException clientFailure =
        AtClientException.message('the status call failed');
    final AtException connectFailure = SecondaryConnectException('unreachable');
    for (final (name, failure, expected) in [
      ('an AtClientException', clientFailure, same(clientFailure)),
      ('another AtException', connectFailure, same(connectFailure)),
      ('a StateError', StateError('broken'), isNull),
    ]) {
      test('a poll nobody awaits fails with $name', () async {
        statusAnswers(() async => throw failure);
        final service = await serviceReplying();
        final reported = Completer<void>();

        final result = await service.notify(
            NotificationParams.forUpdate(phone(), value: 'v'),
            waitForFinalDeliveryStatus: false,
            onError: (_) => reported.complete());
        await reported.future.timeout(const Duration(seconds: 5));

        expectPaired(result);
        expect(result.atClientException, isNotNull);
        expect(result.thrown, expected,
            reason: 'thrown is what the poll threw, when it was an '
                'AtException');
      });
    }
  });
}
