import 'dart:async';

import 'package:at_client/at_client_io.dart';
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

/// How NotificationService.notify asks for a queued notification's final
/// status, when it stops asking, and when it calls onError. Each notify goes
/// through a real RemoteSecondary whose atServer takes the notify:, and each
/// notify:status is answered by the test.
///
/// Catalogue: features/at_client/notify_final_status_wait.feature
void main() {
  const s1 = 'A notify with the flags left at their defaults stops asking at '
      'the limit';
  const s2 = 'notify:status is asked after half a second, then after pauses '
      'of 2, 3, 5, 8, 13, 20 and 30 seconds, then every 30 seconds';
  const s3 = 'The last ask is made at the limit, and none after it';
  const s4 = 'An ask answered after the limit is the last';
  const s5 = 'A notification delivered before the limit is reported delivered';
  const s6 = 'A notification the last ask finds delivered is reported '
      'delivered';
  const s7 = 'A poll that stops at the limit calls onError once, whether or '
      'not the caller waits';
  const s8 = 'A notification the atServer reports expired or errored, or no '
      'longer holds, is reported to onError';
  const s9 = 'A notify whose failure was already reported calls onError once';
  const s10 = 'getStatus reports a notification still queued as undelivered';

  /// What the result of a notify that stopped asking says.
  final saysNotKnown = isA<AtClientException>().having(
      (e) => e.message,
      'message',
      allOf(contains('was not known'), contains('may still be delivered')));

  final logs = RecordedLogs();
  final client = NotifyingClient();
  final finder = MockSecondaryAddressFinder();
  final monitor = IdleMonitor();
  final services = <NotificationServiceImpl>[];

  setUpAll(() {
    logs.installOn(level: 'info');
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

  test(s1, () async {
    const limit = Duration(seconds: 1);
    final clock = Stopwatch()..start();
    final asked = statusAnswers(clock, () async => 'data:queued');
    final service = await serviceReplying();
    service.finalStatusWaitLimit = limit;

    final result = await service
        .notify(NotificationParams.forUpdate(phone(), value: 'v'))
        .timeout(const Duration(seconds: 10));
    final returnedAt = clock.elapsed;
    final asksWhenReturned = asked.length;
    await Future.delayed(const Duration(milliseconds: 2500));

    expect(returnedAt, greaterThanOrEqualTo(limit),
        reason: 'notify returns once it has waited the limit');
    expect(returnedAt, lessThan(limit + const Duration(milliseconds: 600)),
        reason: 'and not long after it');
    expect(result.notificationStatusEnum, NotificationStatusEnum.undelivered);
    expect(result.atClientException, saysNotKnown,
        reason: 'the result says the final status was not known and that '
            'the notification may still be delivered');
    expect(asked, hasLength(asksWhenReturned),
        reason: 'nothing is asked once notify has stopped asking');
  });

  group(s2, () {
    test('the pause before each ask', () {
      expect([
        for (var asks = 0; asks < 10; asks++)
          NotificationServiceImpl.statusPause(asks)
      ], [
        const Duration(milliseconds: 500),
        for (final seconds in [2, 3, 5, 8, 13, 20, 30, 30, 30])
          Duration(seconds: seconds),
      ]);
      expect(
          NotificationServiceImpl.statusPause(100), const Duration(seconds: 30),
          reason: 'every 30 seconds from then on');
    });

    test('the poll keeps to it', () async {
      const limit = Duration(seconds: 7);
      final clock = Stopwatch()..start();
      final asked = statusAnswers(clock, () async => 'data:queued');
      final service = await serviceReplying();
      service.finalStatusWaitLimit = limit;

      await service
          .notify(NotificationParams.forUpdate(phone(), value: 'v'))
          .timeout(const Duration(seconds: 15));

      expect(asked.length, greaterThanOrEqualTo(3),
          reason: 'the control: the atServer was asked: $asked');
      expect(asked.first.inMilliseconds, inInclusiveRange(450, 1000),
          reason: 'the first ask is half a second after the send: $asked');
      final between = gaps(asked);
      expect(between[0].inMilliseconds, inInclusiveRange(1950, 2450),
          reason: 'then after 2 seconds: $between');
      expect(between[1].inMilliseconds, inInclusiveRange(2950, 3450),
          reason: 'then after 3 seconds: $between');
    });

    test('the poll keeps to it past its third ask', () async {
      var asks = 0;
      when(() => client.notifyStatus(any())).thenAnswer(
          (_) async => ++asks < 10 ? 'data:queued' : 'data:delivered');
      final service = await serviceReplying();
      final timers = <Duration>[];

      final result = await runZoned(
          () =>
              service.notify(NotificationParams.forUpdate(phone(), value: 'v')),
          zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, duration, callback) {
        timers.add(duration);
        return parent.createTimer(zone, duration ~/ 100, callback);
      }));

      expect(asks, 10, reason: 'the control: the atServer was asked ten times');
      expect(result.notificationStatusEnum, NotificationStatusEnum.delivered,
          reason: 'the control: the tenth ask found it delivered');
      expect(
          timers,
          [
            for (var asked = 0; asked < 10; asked++)
              NotificationServiceImpl.statusPause(asked)
          ],
          reason: 'each pause before an ask, the fourth and later included, '
              'is the one statusPause gives');
      expect(
          timers.sublist(3, 7),
          [
            for (final seconds in [5, 8, 13, 20]) Duration(seconds: seconds)
          ],
          reason: 'the control: the later pauses are not the third');
    });
  });

  test('$s1: the limit is 5 minutes unless changed, and the message says so',
      () async {
    statusAnswers(Stopwatch()..start(), () async => 'data:queued');
    final service = await serviceReplying();

    expect(service.finalStatusWaitLimit, const Duration(minutes: 5));
    service.finalStatusWaitLimit = const Duration(seconds: 1);
    final result = await service
        .notify(NotificationParams.forUpdate(phone(), value: 'v'))
        .timeout(const Duration(seconds: 10));

    expect(
        result.atClientException?.message,
        'The final status of notification ${result.notificationID} was not '
        'known within 5 minutes; it may still be delivered');
  });

  test('$s3, even when a pause ends early', () async {
    const limit = Duration(seconds: 1);
    final clock = Stopwatch()..start();
    final asked = statusAnswers(clock, () async => 'data:queued');
    final service = await serviceReplying();
    service.finalStatusWaitLimit = limit;
    const early = Duration(milliseconds: 100);

    await runZoned(
        () => service
            .notify(NotificationParams.forUpdate(phone(), value: 'v'))
            .timeout(const Duration(seconds: 15)),
        zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) =>
                parent.createTimer(
                    zone,
                    duration > early ? duration - early : Duration.zero,
                    callback)));
    await Future.delayed(const Duration(seconds: 1));

    expect(asked, hasLength(2),
        reason: 'asked after the first pause and after the pause cut to the '
            'time left, and not again, though that pause ended early: '
            '$asked');
  });

  test(s3, () async {
    const limit = Duration(seconds: 3);
    final clock = Stopwatch()..start();
    final asked = statusAnswers(clock, () async => 'data:queued');
    final service = await serviceReplying();
    service.finalStatusWaitLimit = limit;

    await service
        .notify(NotificationParams.forUpdate(phone(), value: 'v'))
        .timeout(const Duration(seconds: 15));
    await Future.delayed(const Duration(seconds: 3));

    expect(asked, hasLength(3),
        reason: 'asked at half a second, 2.5 seconds and the limit, and not '
            'again: $asked');
    expect(asked[1], lessThan(limit),
        reason: 'the control: the limit falls inside the 3-second pause');
    expect(asked.last.inMilliseconds,
        inInclusiveRange(limit.inMilliseconds - 50, limit.inMilliseconds + 450),
        reason: 'the pause ends at the limit and notify:status is asked then: '
            '$asked');
  });

  test(s4, () async {
    const limit = Duration(seconds: 1);
    final clock = Stopwatch()..start();
    final asked = statusAnswers(clock, () async {
      await Future.delayed(const Duration(milliseconds: 1200));
      return 'data:queued';
    });
    final service = await serviceReplying();
    service.finalStatusWaitLimit = limit;

    final result = await service
        .notify(NotificationParams.forUpdate(phone(), value: 'v'))
        .timeout(const Duration(seconds: 10));
    await Future.delayed(const Duration(milliseconds: 2500));

    expect(asked, hasLength(1),
        reason: 'an ask answered after the limit is the last: $asked');
    expect(clock.elapsed, greaterThan(limit),
        reason: 'the control: the answer came after the limit');
    expect(result.atClientException, saysNotKnown);
  });

  test(
      'A final status word notify does not name ends the poll, with one '
      'warning naming it', () async {
    final asked =
        statusAnswers(Stopwatch()..start(), () async => 'data:mystery');
    final service = await serviceReplying();
    logs.records.clear();
    var successes = 0, errors = 0;

    final result = await service.notify(
        NotificationParams.forUpdate(phone(), value: 'v'),
        onSuccess: (_) => successes++,
        onError: (_) => errors++);
    await Future.delayed(const Duration(seconds: 3));

    expect(asked, hasLength(1),
        reason: 'the poll ends at the first answer, as before');
    expect(successes + errors, 0, reason: 'neither callback is called');
    expect(
        logs.at('WARNING').where((m) =>
            m.contains('"mystery"') && m.contains(result.notificationID)),
        hasLength(1),
        reason: 'one warning names the word and the notification: '
            '${logs.records}');
  });

  test(s5, () async {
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

  test(s6, () async {
    const limit = Duration(seconds: 3);
    final clock = Stopwatch()..start();
    final answers = ['data:queued', 'data:queued', 'data:delivered'];
    final asked = statusAnswers(clock, () async => answers.removeAt(0));
    final service = await serviceReplying();
    service.finalStatusWaitLimit = limit;
    var successes = 0, errors = 0;

    final result = await service
        .notify(NotificationParams.forUpdate(phone(), value: 'v'),
            onSuccess: (_) => successes++, onError: (_) => errors++)
        .timeout(const Duration(seconds: 15));

    expect(asked, hasLength(3), reason: 'the control: $asked');
    expect(asked.last.inMilliseconds,
        greaterThanOrEqualTo(limit.inMilliseconds - 50),
        reason: 'the control: delivered was the answer to the ask made at '
            'the limit');
    expect(result.notificationStatusEnum, NotificationStatusEnum.delivered,
        reason: 'a notification the last ask finds delivered is reported '
            'delivered');
    expect(result.atClientException, isNull);
    expect(successes, 1, reason: 'onSuccess is called once');
    expect(errors, 0, reason: 'onError is not called');
  });

  group(s7, () {
    for (final wait in [true, false]) {
      test('waitForFinalDeliveryStatus $wait', () async {
        const limit = Duration(seconds: 1);
        statusAnswers(Stopwatch()..start(), () async => 'data:queued');
        final service = await serviceReplying();
        service.finalStatusWaitLimit = limit;
        final reported = Completer<NotificationResult>();
        var successes = 0, errors = 0;

        final result = await service
            .notify(NotificationParams.forUpdate(phone(), value: 'v'),
                waitForFinalDeliveryStatus: wait,
                onSuccess: (_) => successes++,
                onError: (r) {
                  errors++;
                  if (!reported.isCompleted) reported.complete(r);
                })
            .timeout(const Duration(seconds: 10));
        final heard = await reported.future.timeout(const Duration(seconds: 5));
        await Future.delayed(const Duration(milliseconds: 300));

        expect(errors, 1, reason: 'onError is called once at the stop');
        expect(successes, 0, reason: 'onSuccess is not called');
        expect(heard, same(result),
            reason: 'onError is given the result notify returned');
        expect(heard.atClientException, saysNotKnown);
      });
    }
  });

  group(s8, () {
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

    for (final wait in [true, false]) {
      test(
          'an onError that throws is called once, waitForFinalDeliveryStatus '
          '$wait', () async {
        statusAnswers(Stopwatch()..start(), () async => 'data:errored');
        final service = await serviceReplying();
        final bug = StateError('handler bug');
        final uncaught = <Object>[];
        var errors = 0;
        Object? thrown;

        await runZonedGuarded(() async {
          try {
            await service.notify(
                NotificationParams.forUpdate(phone(), value: 'v'),
                waitForFinalDeliveryStatus: wait, onError: (_) {
              errors++;
              throw bug;
            });
          } catch (e) {
            thrown = e;
          }
          await Future.delayed(const Duration(milliseconds: 1500));
        }, (e, _) => uncaught.add(e));

        expect(errors, 1, reason: 'onError has been called once');
        expect(uncaught, isEmpty,
            reason: "onError's error does not escape into the zone");
        expect(thrown, wait ? same(bug) : isNull,
            reason: wait
                ? 'an awaited notify throws what onError threw, as in 4.1.0'
                : 'a notify nobody awaits throws nothing');
      });
    }

    for (final status in ['expired', 'errored', 'null', 'undelivered']) {
      for (final wait in [true, false]) {
        test('$status with no onError, waitForFinalDeliveryStatus $wait',
            () async {
          final asked =
              statusAnswers(Stopwatch()..start(), () async => 'data:$status');
          final service = await serviceReplying();
          final uncaught = <Object>[];

          await runZonedGuarded(() async {
            await service.notify(
                NotificationParams.forUpdate(phone(), value: 'v'),
                waitForFinalDeliveryStatus: wait);
            await Future.delayed(const Duration(milliseconds: 1500));
          }, (e, _) => uncaught.add(e));

          expect(asked, hasLength(1),
              reason: 'the control: the atServer was asked');
          expect(uncaught, isEmpty,
              reason: 'a notify given no onError is not failed by its poll');
        });
      }
    }
  });

  for (final wait in [true, false]) {
    test(
        'an onSuccess that throws is called once, and onError not at all, '
        'waitForFinalDeliveryStatus $wait', () async {
      statusAnswers(Stopwatch()..start(), () async => 'data:delivered');
      final service = await serviceReplying();
      final bug = StateError('handler bug');
      final uncaught = <Object>[];
      var successes = 0, errors = 0;
      Object? thrown;
      NotificationResult? result;

      await runZonedGuarded(() async {
        try {
          result = await service.notify(
              NotificationParams.forUpdate(phone(), value: 'v'),
              waitForFinalDeliveryStatus: wait,
              onError: (_) => errors++,
              onSuccess: (_) {
                successes++;
                throw bug;
              });
        } catch (e) {
          thrown = e;
        }
        await Future.delayed(const Duration(milliseconds: 1500));
      }, (e, _) => uncaught.add(e));

      expect(successes, 1, reason: 'onSuccess has been called once');
      expect(errors, 0,
          reason: "onSuccess's error is not taken for a failure to learn the "
              'final status');
      expect(uncaught, isEmpty,
          reason: "onSuccess's error does not escape into the zone");
      expect(thrown, wait ? same(bug) : isNull,
          reason: wait
              ? 'an awaited notify throws what onSuccess threw, as in 4.1.0'
              : 'a notify nobody awaits throws nothing');
      if (!wait) {
        expect(
            result?.notificationStatusEnum, NotificationStatusEnum.delivered);
        expect(result?.atClientException, isNull);
      }
    });
  }

  group(s9, () {
    /// The two failures reported before the poll: a lost reply, and a code
    /// the atServer may have stored the notification under.
    const failures = {'a lost reply': '', 'AT0024': 'error:AT0024-paused'};

    for (final MapEntry(key: failure, value: reply) in failures.entries) {
      for (final status in ['expired', 'null', 'undelivered', 'queued']) {
        test('$failure, then $status', () async {
          final asked =
              statusAnswers(Stopwatch()..start(), () async => 'data:$status');
          final service = await serviceReplying(notifyReply: reply);
          service.finalStatusWaitLimit = const Duration(seconds: 1);
          var errors = 0;

          final result = await service
              .notify(NotificationParams.forUpdate(phone(), value: 'v'),
                  onError: (_) => errors++)
              .timeout(const Duration(seconds: 10));
          await Future.delayed(const Duration(milliseconds: 300));

          expect(result.atClientException, isNotNull,
              reason: 'the control: the send failed');
          expect(asked, isNotEmpty,
              reason: 'the control: the atServer was asked');
          expect(errors, 1, reason: 'onError has been called once in all');
          if (status == 'queued') {
            expect(result.atClientException, saysNotKnown,
                reason: 'after queued until the limit the result says the '
                    'final status was not known');
          }
        });
      }

      for (final wait in [true, false]) {
        test(
            '$failure, then the notify:status call throws, '
            'waitForFinalDeliveryStatus $wait', () async {
          final asked = statusAnswers(Stopwatch()..start(),
              () async => throw SecondaryConnectException('unreachable'));
          final service = await serviceReplying(notifyReply: reply);
          var errors = 0;

          final sent = service
              .notify(NotificationParams.forUpdate(phone(), value: 'v'),
                  waitForFinalDeliveryStatus: wait, onError: (_) => errors++)
              .timeout(const Duration(seconds: 10));
          if (wait) {
            await expectLater(sent, throwsA(isA<SecondaryConnectException>()),
                reason: 'an awaited poll throws the failure, as in 4.1.0');
          } else {
            await sent;
          }
          await Future.delayed(const Duration(milliseconds: 1500));

          expect(asked, isNotEmpty,
              reason: 'the control: the atServer was asked');
          expect(errors, 1, reason: 'onError has been called once in all');
        });

        test(
            '$failure, then the service stops, '
            'waitForFinalDeliveryStatus $wait', () async {
          final asking = Completer<void>();
          statusAnswers(Stopwatch()..start(), () async {
            if (!asking.isCompleted) asking.complete();
            return 'data:queued';
          });
          final service = await serviceReplying(notifyReply: reply);
          var errors = 0;

          final outcome = service.notify(
              NotificationParams.forUpdate(phone(), value: 'v'),
              waitForFinalDeliveryStatus: wait,
              onError: (_) => errors++);
          await asking.future.timeout(const Duration(seconds: 5));
          await service.stop();
          await outcome.timeout(const Duration(seconds: 5));
          await Future.delayed(const Duration(milliseconds: 300));

          expect(errors, 1, reason: 'onError has been called once in all');
        });
      }
    }

    group('the controls: a send whose reply arrived reports the poll once', () {
      Future<int> errorsAfter(Future<String> Function() answer,
          {bool wait = true, bool stop = false}) async {
        final asking = Completer<void>();
        statusAnswers(Stopwatch()..start(), () {
          if (!asking.isCompleted) asking.complete();
          return answer();
        });
        final service = await serviceReplying();
        var errors = 0;
        final outcome = service.notify(
            NotificationParams.forUpdate(phone(), value: 'v'),
            waitForFinalDeliveryStatus: wait,
            onError: (_) => errors++);
        if (stop) {
          await asking.future.timeout(const Duration(seconds: 5));
          await service.stop();
        }
        await outcome.timeout(const Duration(seconds: 10));
        await Future.delayed(const Duration(milliseconds: 1500));
        return errors;
      }

      test('undelivered', () async {
        expect(await errorsAfter(() async => 'data:undelivered'), 1);
      });

      test('the notify:status call throws, not awaited', () async {
        expect(
            await errorsAfter(
                () async => throw SecondaryConnectException('unreachable'),
                wait: false),
            1);
      });

      test('the service stops', () async {
        expect(await errorsAfter(() async => 'data:queued', stop: true), 1);
      });
    });
  });

  test(s10, () async {
    statusAnswers(Stopwatch()..start(), () async => 'data:queued');
    final service = await serviceReplying();

    final result = await service.getStatus('a-notification-id');

    expect(result.notificationStatusEnum, NotificationStatusEnum.undelivered,
        reason: 'from getStatus, undelivered means not reported delivered');
    expect(result.atClientException, isNull,
        reason: 'a queued answer carries no exception');
  });
}
