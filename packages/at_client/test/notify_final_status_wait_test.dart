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

/// How long NotificationService.notify waits for a queued notification's
/// final status, how often it asks, and when it calls onError. Each notify
/// goes through a real RemoteSecondary whose atServer takes the notify:, and
/// each notify:status is answered by the test.
///
/// Catalogue: features/at_client/notify_final_status_wait.feature
void main() {
  const w1 = 'An awaited notify whose notification stays queued throws at the '
      'limit';
  const w2 = 'A notification delivered before the limit is reported delivered';
  const w3 = 'A notify that is not awaited asks less often after the limit';
  const w4 = 'A notify that is not awaited is told of a delivery made after '
      'the limit';
  const w5 = 'A notification the atServer reports expired or errored, or no '
      'longer holds, is reported to onError';
  const w6 = 'A notify whose failure was already reported calls onError once';
  const w7 = 'getStatus reports a notification still queued as undelivered';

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

  /// The times since [clock] started at which `notify:status` was asked,
  /// each ask answered by [answer].
  List<Duration> statusAnswers(
      Stopwatch clock, Future<String> Function() answer) {
    final asked = <Duration>[];
    when(() => client.notifyStatus(any())).thenAnswer((_) {
      asked.add(clock.elapsed);
      return answer();
    });
    return asked;
  }

  /// A service whose atServer answers each `notify:` with [notifyReply].
  Future<NotificationServiceImpl> serviceReplying(
      {String notifyReply = 'data:ok'}) async {
    final sealing = CipherProvider();
    when(() => client.getPreferences()).thenAnswer((_) => AtClientPreference()
      ..namespace = 'wavi'
      ..crypto =
          CryptoConfig(defaultProviderId: sealing.id, providers: [sealing]));
    when(() => client.getRemoteSecondary()).thenReturn(RemoteSecondary(
        '@alice', loopbackPreference(),
        atLookUp: ScriptedAtLookUp((command) async =>
            command.startsWith('notify:') ? notifyReply : 'data:ok'),
        lookUps: loopbackLookUps()));
    final service = await NotificationServiceImpl.create(client,
        monitor: monitor,
        secondaryAddressFinder: finder) as NotificationServiceImpl;
    services.add(service);
    return service;
  }

  /// The gaps between consecutive [times].
  List<Duration> gaps(List<Duration> times) =>
      [for (var i = 1; i < times.length; i++) times[i] - times[i - 1]];

  test(w1, () async {
    const limit = Duration(seconds: 1);
    final clock = Stopwatch()..start();
    final asked = statusAnswers(clock, () async => 'data:queued');
    final service = await serviceReplying();
    service.finalStatusWaitLimit = limit;
    var successes = 0, errors = 0;

    await expectLater(
        service
            .notify(NotificationParams.forUpdate(phone(), value: 'v'),
                onSuccess: (_) => successes++, onError: (_) => errors++)
            .timeout(const Duration(seconds: 10)),
        throwsA(isA<AtTimeoutException>().having(
            (e) => e.message,
            'message',
            allOf(contains('still queued'),
                contains('final status is not known')))),
        reason: 'an awaited notify whose notification is still queued at the '
            'limit throws AtTimeoutException saying so');
    expect(clock.elapsed, greaterThanOrEqualTo(limit),
        reason: 'it throws once it has waited the limit');
    expect(asked, isNotEmpty, reason: 'the control: the atServer was asked');
    expect(successes, 0, reason: 'onSuccess is not called');
    expect(errors, 0, reason: 'onError is not called');
  });

  test(w2, () async {
    final answers = ['data:queued', 'data:queued', 'data:delivered'];
    final asked =
        statusAnswers(Stopwatch()..start(), () async => answers.removeAt(0));
    final service = await serviceReplying();
    var successes = 0, errors = 0;

    final result = await service.notify(
        NotificationParams.forUpdate(phone(), value: 'v'),
        onSuccess: (_) => successes++,
        onError: (_) => errors++);

    expect(asked, hasLength(3),
        reason: 'the control: the atServer was asked until it answered '
            'delivered');
    expect(result.notificationStatusEnum, NotificationStatusEnum.delivered,
        reason: 'a notification delivered before the limit is reported '
            'delivered');
    expect(successes, 1, reason: 'onSuccess is called once');
    expect(errors, 0, reason: 'onError is not called');
  });

  test(w3, () async {
    const limit = Duration(seconds: 3);
    final clock = Stopwatch()..start();
    final fifthAsk = Completer<void>();
    late final List<Duration> asked;
    asked = statusAnswers(clock, () async {
      if (asked.length == 5 && !fifthAsk.isCompleted) fifthAsk.complete();
      return 'data:queued';
    });
    final service = await serviceReplying();
    service.finalStatusWaitLimit = limit;
    var successes = 0, errors = 0;

    await service.notify(NotificationParams.forUpdate(phone(), value: 'v'),
        waitForFinalDeliveryStatus: false,
        onSuccess: (_) => successes++,
        onError: (_) => errors++);
    await fifthAsk.future
        .timeout(const Duration(seconds: 20), onTimeout: () {});

    expect(asked.length, greaterThanOrEqualTo(5),
        reason: 'the poll nobody awaits goes on asking after the limit: '
            '$asked');

    final between = gaps(asked.take(5).toList());
    expect(asked[1], lessThan(limit),
        reason: 'the control: the second ask came before the limit');
    for (final gap in between.take(2)) {
      expect(gap.inMilliseconds, inInclusiveRange(1900, 2600),
          reason: 'notify:status is asked every 2 seconds until the limit: '
              '$between');
    }
    for (final gap in between.skip(2)) {
      expect(
          gap.inMilliseconds,
          inInclusiveRange(
              limit.inMilliseconds - 100, limit.inMilliseconds + 600),
          reason: "notify:status is asked once for each limit's length after "
              'the limit: $between');
    }
    expect(successes, 0, reason: 'onSuccess is not called');
    expect(errors, 0, reason: 'onError is not called');
  });

  test(w4, () async {
    const limit = Duration(seconds: 1);
    final clock = Stopwatch()..start();
    final delivered = Completer<int>();
    late final List<Duration> asked;
    asked = statusAnswers(
        clock, () async => asked.length > 3 ? 'data:delivered' : 'data:queued');
    final service = await serviceReplying();
    service.finalStatusWaitLimit = limit;
    var successes = 0, errors = 0;

    await service.notify(NotificationParams.forUpdate(phone(), value: 'v'),
        waitForFinalDeliveryStatus: false,
        onSuccess: (_) {
          successes++;
          if (!delivered.isCompleted) delivered.complete(asked.length);
        },
        onError: (_) => errors++);
    final asksWhenTold = await delivered.future
        .timeout(const Duration(seconds: 10), onTimeout: () => -1);
    await Future.delayed(const Duration(milliseconds: 1500));

    expect(asked.length, greaterThanOrEqualTo(3),
        reason: 'the poll nobody awaits goes on asking after the limit');
    expect(asked[2], greaterThan(limit),
        reason: 'the control: the notification was still queued after the '
            'limit had passed');
    expect(asksWhenTold, 4,
        reason: 'onSuccess is called at the first ask after the delivery');
    expect(successes, 1, reason: 'onSuccess is called once');
    expect(errors, 0, reason: 'onError is not called');
    expect(asked, hasLength(4), reason: 'nothing is asked once delivered');
  });

  group(w5, () {
    for (final status in ['expired', 'errored', 'null']) {
      for (final wait in [true, false]) {
        test('$status, waitForFinalDeliveryStatus $wait', () async {
          final asked =
              statusAnswers(Stopwatch()..start(), () async => 'data:$status');
          final service = await serviceReplying();
          final reported = Completer<void>();
          var successes = 0, errors = 0;

          final result = await service.notify(
              NotificationParams.forUpdate(phone(), value: 'v'),
              waitForFinalDeliveryStatus: wait,
              onSuccess: (_) => successes++,
              onError: (_) {
                errors++;
                if (!reported.isCompleted) reported.complete();
              });
          await Future.any([
            reported.future,
            Future.delayed(const Duration(seconds: 3)),
          ]);
          await Future.delayed(const Duration(milliseconds: 300));

          expect(asked, hasLength(1),
              reason: 'the control: the atServer was asked once');
          expect(errors, 1,
              reason: 'onError is called once for a notification the '
                  'atServer reports $status');
          expect(successes, 0, reason: 'onSuccess is not called');
          expect(result.notificationStatusEnum,
              NotificationStatusEnum.undelivered);
          expect(result.atClientException, isNull,
              reason: 'the result carries no exception');
        });
      }
    }
  });

  group(w6, () {
    for (final status in ['expired', 'null']) {
      test(status, () async {
        final asked =
            statusAnswers(Stopwatch()..start(), () async => 'data:$status');
        final service = await serviceReplying(notifyReply: '');
        var errors = 0;

        final result = await service.notify(
            NotificationParams.forUpdate(phone(), value: 'v'),
            onError: (_) => errors++);
        await Future.delayed(const Duration(milliseconds: 300));

        expect(result.atClientException, isNotNull,
            reason: 'the control: the lost reply is the failure reported');
        expect(asked, hasLength(1),
            reason: 'the control: the atServer was asked');
        expect(errors, 1, reason: 'onError has been called once in all');
      });
    }
  });

  test(w7, () async {
    statusAnswers(Stopwatch()..start(), () async => 'data:queued');
    final service = await serviceReplying();

    final result = await service.getStatus('a-notification-id');

    expect(result.notificationStatusEnum, NotificationStatusEnum.undelivered,
        reason: 'from getStatus, undelivered means not reported delivered');
    expect(result.atClientException, isNull,
        reason: 'a queued answer carries no exception');
  });
}
