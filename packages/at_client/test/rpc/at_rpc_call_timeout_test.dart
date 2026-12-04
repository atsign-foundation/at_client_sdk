import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/mocks.dart';

const _alice = '@alice';
const _plant = '@plant';
const _role = 'dev.x.atsc';
const _pump = 'pump.dev.x.atsc';
const _domain = 'auth_check';

/// Stands in for the scenarios' 1 second, shortened so the suite does not
/// wait it out.
const _timeout = Duration(milliseconds: 300);

/// Stands in for the scenarios' 1.5 seconds: longer than [_timeout].
const _wellPastTimeout = Duration(milliseconds: 450);

/// How late after its due time a timer may fire here and still count as on
/// time.
const _late = Duration(milliseconds: 500);

/// How early a timer may appear to fire, measured against a [Stopwatch].
const _early = Duration(milliseconds: 2);

/// `@plant`'s client asking `@alice`, as askers built with and without
/// `answererNameSpace` do.
///
/// Catalogue: features/at_client/rpc_call_timeout.feature
void main() {
  const s1 = 'A call whose answer never comes throws when its timeout passes';
  const s2 = 'A call given no timeout waits as before';
  const s3 = 'A call answered within its timeout completes with the answer';
  const s4 = 'An answer that arrives after the timeout is not taken';
  const s5 = 'The timeout starts once the request has been sent';
  const s6 =
      "A request that cannot be sent throws the send's failure, not a timeout";
  const s7 = 'A call whose listener never comes up throws once '
      'listenerReadyTimeout has passed';
  const s8 = 'Timed-out calls do not pile up among the 1000 an asking half '
      'remembers';
  const s9 = 'A call given a zero or negative answerTimeout throws once the '
      'request is sent';
  const s10 = 'A request whose every send fails is forgotten';

  /// Every line either RPC logger emits at warning or above.
  final warnings = <String>[];

  late MockAtClient atClient;
  late MockNotificationService notifications;
  late StreamController<NotificationListenerState> states;
  late StreamController<AtNotification> responses;
  late Stopwatch clock;

  /// What each notify was asked to send, in order.
  late List<NotificationParams> sent;

  /// When each notify returned, read from [clock], in order.
  late List<Duration> returnedAt;

  /// What the next notify returns.
  late Future<NotificationResult> Function() notify;

  setUpAll(() {
    registerFallbackValue(NotificationParams());
    for (final logger in [AtRpc.logger, AtRpcClient.logger]) {
      logger.level = 'warning';
      logger.logger.onRecord.listen((r) => warnings.add(r.message));
    }
  });

  setUp(() {
    warnings.clear();
    atClient = MockAtClient(posture: PqPosture.legacy);
    notifications = MockNotificationService();
    states = StreamController<NotificationListenerState>.broadcast();
    responses = StreamController<AtNotification>.broadcast();
    clock = Stopwatch()..start();
    sent = [];
    returnedAt = [];
    notify = () async => NotificationResult()..notificationID = 'n';

    when(() => atClient.getCurrentAtSign()).thenReturn(_plant);
    when(() => atClient.isStopped).thenReturn(false);
    when(() => atClient.notificationService).thenReturn(notifications);
    when(() => notifications.currentListenerState)
        .thenReturn(NotificationListenerState.listening);
    when(() => notifications.currentListenerStateStream)
        .thenAnswer((_) => states.stream);
    when(
      () => notifications.subscribe(
        regex: any(named: 'regex'),
        shouldDecrypt: any(named: 'shouldDecrypt'),
      ),
    ).thenAnswer((_) {
      return responses.stream;
    });
    when(
      () => notifications.notify(
        any(),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'),
        onSentToSecondary: any(named: 'onSentToSecondary'),
      ),
    ).thenAnswer((inv) async {
      sent.add(inv.positionalArguments.first as NotificationParams);
      final result = await notify();
      returnedAt.add(clock.elapsed);
      return result;
    });
  });

  /// `@plant`'s client in [_pump] asking `@alice`, built with
  /// [answererNameSpace] when it is given.
  AtRpcClient asker({String? answererNameSpace}) => AtRpcClient(
        serverAtsign: _alice,
        atClient: atClient,
        baseNameSpace: _pump,
        domainNameSpace: _domain,
        answererNameSpace: answererNameSpace,
      );

  /// The request id of the notification sent [index]th.
  int idSent([int index = -1]) {
    final params = index < 0 ? sent.last : sent[index];
    return jsonDecode(params.value!)['reqId'] as int;
  }

  /// `@alice`'s success answer to request [id].
  AtNotification answerTo(int id) => AtNotification.empty()
    ..id = 'a-$id'
    ..key = '$_plant:success.$id.$_domain.__rpcs.$_pump$_alice'
    ..from = _alice
    ..to = _plant
    ..value = '{"reqId":$id,"respType":"success","payload":{"allowed":true},'
        '"message":null}';

  Iterable<String> warningsNaming(String text) =>
      warnings.where((w) => w.contains(text));

  /// When [call] ended, read from [clock], and what it threw; a call still
  /// waiting 5 seconds on throws a [TestFailure] saying so.
  Future<({Duration at, Object? thrown})> outcomeOf(
    Future<Object?> call,
  ) async {
    try {
      await call.timeout(
        Duration(seconds: 5),
        onTimeout: () => fail('the call was still waiting 5 seconds on'),
      );
      return (at: clock.elapsed, thrown: null);
    } catch (e) {
      return (at: clock.elapsed, thrown: e);
    }
  }

  /// Expects [client] to hold nothing for request [id]: no completer, and,
  /// for one built with `answererNameSpace`, no memory of the request, so an
  /// answer to it is dropped before it reaches the client.
  Future<void> expectHoldsNothing(AtRpcClient client, int id) async {
    expect(
      client.completerMap.keys,
      isNot(contains(id)),
      reason: 'the call no longer waits, so the client holds no completer '
          'for request $id',
    );
    await client.rpc.handleResponseNotification(answerTo(id));
    if (client.rpc.answererNameSpace == null) {
      expect(
        warningsNaming('request $id: no completer found'),
        hasLength(1),
        reason: 'an answer to request $id finds no call waiting for it',
      );
    } else {
      expect(
        warningsNaming(
          'no request $id this client remembers went to '
          '$_alice',
        ),
        hasLength(1),
        reason: 'the asking half forgot request $id, so an answer to it is '
            'dropped as an answer to a request not asked',
      );
      expect(
        warningsNaming('request $id: no completer found'),
        isEmpty,
        reason: 'the answer to request $id must stop at the asking half',
      );
    }
  }

  test(s1, () async {
    for (final answerer in [null, _role]) {
      final client = asker(answererNameSpace: answerer);

      final ended =
          await outcomeOf(client.call({'q': 1}, answerTimeout: _timeout));

      final id = idSent();
      expect(
        ended.thrown,
        isA<AtTimeoutException>(),
        reason: 'a call given a timeout ends with AtTimeoutException when '
            'no answer comes (answererNameSpace $answerer)',
      );
      expect(
        (ended.thrown as AtTimeoutException).message,
        'No answer to request $id from $_alice in $_timeout',
      );
      expect(
        ended.at - returnedAt.last,
        greaterThan(_timeout - _early),
        reason: 'the call waits the whole timeout after the send',
      );
      expect(
        ended.at - returnedAt.last,
        lessThan(_timeout + _late),
        reason: 'the call ends once the timeout has passed',
      );
      await expectHoldsNothing(client, id);
    }
  });

  test(s2, () async {
    final client = asker(answererNameSpace: _role);
    var settled = false;

    final call = client.call({'q': 2});
    unawaited(call.then((_) => settled = true, onError: (_) => settled = true));
    await Future<void>.delayed(_wellPastTimeout);

    expect(
      settled,
      isFalse,
      reason: 'a call given no timeout still waits for its answer',
    );
    final id = idSent();
    expect(client.completerMap.keys, contains(id));
    await client.rpc.handleResponseNotification(answerTo(id));
    expect(
        await call.timeout(Duration(seconds: 5)),
        {
          'allowed': true,
        },
        reason: 'and the answer, when it comes, completes it');
  });

  test(s3, () async {
    final client = asker(answererNameSpace: _role);

    final call = client.call({'q': 3}, answerTimeout: _timeout);
    await Future<void>.delayed(Duration.zero);
    final id = idSent();
    await Future<void>.delayed(Duration(milliseconds: 100));
    await client.rpc.handleResponseNotification(answerTo(id));

    expect(
        await call,
        {
          'allowed': true,
        },
        reason: 'an answer inside the timeout completes the call');
    await Future<void>.delayed(_timeout + Duration(milliseconds: 100));
    expect(client.completerMap, isEmpty);
    expect(
      warnings,
      isEmpty,
      reason: 'nothing is reported when the timeout passes after the '
          'answer',
    );
  });

  test(s4, () async {
    for (final answerer in [null, _role]) {
      final client = asker(answererNameSpace: answerer);
      final ended =
          await outcomeOf(client.call({'q': 4}, answerTimeout: _timeout));
      expect(
        ended.thrown,
        isA<AtTimeoutException>(),
        reason: 'the call has timed out (answererNameSpace $answerer)',
      );

      await expectHoldsNothing(client, idSent());
    }
  });

  test(s5, () async {
    var attempts = 0;
    notify = () async => NotificationResult()
      ..notificationID = 'n'
      ..atClientException = ++attempts == 1
          ? AtClientException.message('the first attempt was not confirmed')
          : null;
    final client = asker(answererNameSpace: _role);
    var sentWhenEnded = 0;

    final ended = await outcomeOf(
      client.call({'q': 5},
          answerTimeout:
              Duration(milliseconds: 100)).whenComplete(
          () => sentWhenEnded = sent.length),
    );

    expect(
      ended.thrown,
      isA<AtTimeoutException>(),
      reason: 'the call times out, since no answer comes',
    );
    expect(
      sentWhenEnded,
      2,
      reason: 'the call ends only after the retry has sent the request',
    );
    expect(
      ended.at - returnedAt.last,
      greaterThan(Duration(milliseconds: 100) - _early),
      reason: 'the clock starts once the request has been sent, so it '
          'runs its whole 100 milliseconds after the second attempt',
    );
    expect(
      ended.at - returnedAt.last,
      lessThan(Duration(milliseconds: 100) + _late),
    );
    await expectHoldsNothing(client, idSent());
  });

  test(s6, () async {
    final failures = <AtClientException>[];
    notify = () async {
      final failure = AtClientException.message(
        'attempt ${failures.length + 1} failed',
      );
      failures.add(failure);
      return NotificationResult()
        ..notificationID = 'n'
        ..atClientException = failure;
    };
    final client = asker(answererNameSpace: _role);
    client.rpc.maxSendAttempts = 2;

    final ended = await outcomeOf(
      client.call({'q': 6}, answerTimeout: Duration(milliseconds: 100)),
    );

    expect(failures, hasLength(2));
    expect(
      ended.thrown,
      same(failures.last),
      reason: 'a request that cannot be sent throws what its last attempt '
          'reported, not a timeout',
    );
    expect(client.completerMap, isEmpty);
  });

  test(s7, () async {
    const listenerReadyTimeout = Duration(milliseconds: 300);
    for (final timeout in [Duration(milliseconds: 100), null]) {
      when(() => notifications.currentListenerState)
          .thenReturn(NotificationListenerState.notConnected);
      sent.clear();
      final client = asker(answererNameSpace: _role);
      client.rpc.listenerReadyTimeout = listenerReadyTimeout;
      final began = clock.elapsed;

      final call = client.call({'q': 7}, answerTimeout: timeout);
      final id = client.completerMap.keys.single;
      final ended = await outcomeOf(call);

      if (timeout == null) {
        expect(
          ended.thrown,
          isA<TimeoutException>(),
          reason: 'a call given no timeout throws TimeoutException, as '
              'before, when the listener never comes up',
        );
      } else {
        expect(
          ended.thrown,
          isA<AtTimeoutException>(),
          reason: 'a call given a timeout throws AtTimeoutException when the '
              'listener never comes up',
        );
        expect(
          (ended.thrown as AtTimeoutException).message,
          allOf(contains(_plant), contains('$listenerReadyTimeout')),
          reason: 'it names the Atsign and the wait',
        );
      }
      expect(
        ended.at - began,
        greaterThan(listenerReadyTimeout - _early),
        reason: 'the call timeout does not shorten the wait for the '
            'listener (timeout $timeout)',
      );
      expect(ended.at - began, lessThan(listenerReadyTimeout + _late));
      expect(sent, isEmpty, reason: 'nothing is sent');

      when(() => notifications.currentListenerState)
          .thenReturn(NotificationListenerState.listening);
      await client.rpc.sendRequest(
        toAtSign: _alice,
        request: AtRpcReq.create({'q': 'next'}),
      );
      await expectHoldsNothing(client, id);
    }
  });

  test('$s7: a listener up for the call is not waited for again', () async {
    var reads = 0;
    when(() => notifications.currentListenerState).thenAnswer((_) =>
        ++reads == 1
            ? NotificationListenerState.listening
            : NotificationListenerState.notConnected);
    final client = asker(answererNameSpace: _role);
    client.rpc.listenerReadyTimeout = Duration(milliseconds: 300);

    final ended = await outcomeOf(
        client.call({'q': 7}, answerTimeout: Duration(milliseconds: 100)));

    expect(reads, 1, reason: 'the listener is waited for once');
    expect(ended.thrown, isA<AtTimeoutException>(),
        reason: 'a call given a timeout throws AtTimeoutException, never '
            'TimeoutException');
    expect(sent, hasLength(1),
        reason: 'the control: the request was sent once the listener was up');
  });

  test(s8, () async {
    final client = asker(answererNameSpace: _role);
    final first = client.call({'q': 8});
    await Future<void>.delayed(Duration.zero);
    final firstId = idSent(0);

    for (var i = 0; i < 1000; i++) {
      final ended = await outcomeOf(
        client.call({'q': i}, answerTimeout: Duration(milliseconds: 1)),
      );
      expect(ended.thrown, isA<AtTimeoutException>(),
          reason: 'each call given a timeout ends with AtTimeoutException');
    }
    await client.rpc.handleResponseNotification(answerTo(firstId));

    expect(
      warningsNaming('this client remembers'),
      isEmpty,
      reason: 'timed-out requests are forgotten, so 1000 of them do not '
          'push out the one still waiting',
    );
    expect(warningsNaming('no completer found'), isEmpty);
    expect(
        await first.timeout(Duration(seconds: 5)),
        {
          'allowed': true,
        },
        reason: 'the first call completes when its answer arrives');
  });

  test(s10, () async {
    final failures = <AtClientException>[];
    notify = () async {
      final failure = AtClientException.message(
        'attempt ${failures.length + 1} failed',
      );
      failures.add(failure);
      return NotificationResult()
        ..notificationID = 'n'
        ..atClientException = failure;
    };
    final client = asker(answererNameSpace: _role);
    client.rpc.maxSendAttempts = 2;

    final ended = await outcomeOf(client.call({'q': 10}));

    expect(failures, hasLength(2),
        reason: 'the control: both attempts were made');
    expect(ended.thrown, same(failures.last),
        reason: "it throws the last send's exception");
    await expectHoldsNothing(client, idSent());
  });
}
