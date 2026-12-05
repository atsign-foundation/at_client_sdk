import 'dart:async';

import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/src/util/abandonment.dart';
import 'package:at_lookup/src/web/web_socket_open.dart';
import 'package:test/test.dart';

class _OpeningSocket implements OpeningWebSocket {
  final open = StreamController<void>.broadcast(sync: true);
  final error = StreamController<void>.broadcast(sync: true);
  final closed = StreamController<void>.broadcast(sync: true);
  int closes = 0;

  @override
  Stream<void> get onOpen => open.stream;

  @override
  Stream<void> get onError => error.stream;

  @override
  Stream<void> get onClose => closed.stream;

  @override
  void close() => closes++;
}

/// A clock that moves only when a test moves it.
///
/// Every [Timer] made in the zone of [_timed] waits on this clock instead of
/// the wall clock, so an attempt bound, a pause or a pre-flight wait takes no
/// real time and a measured interval is exact on a loaded host. It is plain
/// `dart:async`, so it runs under dart2js as it does in the VM.
class _VirtualTime {
  Duration now = Duration.zero;
  final _timers = <_FakeTimer>[];
  var _created = 0;

  /// The zone that makes every timer a virtual one.
  late final spec =
      ZoneSpecification(createTimer: (self, parent, zone, duration, callback) {
    final timer = _FakeTimer(now + duration, _created++,
        zone.bindCallbackGuarded(callback), _timers.remove);
    _timers.add(timer);
    return timer;
  });

  /// For `openWithRetry`'s `startClock`: a clock that starts at zero when the
  /// open begins and reads this virtual time.
  Duration Function() Function() get clock => slowClock(1 << 30);

  // A timer can fire a millisecond before the stopwatch reaches the cap.
  // This clock reads true for [exactReads] reads, so the wait is cut to the
  // true remainder, then runs 5 ms behind, so that wait ends with budget
  // apparently left.
  Duration Function() Function() slowClock(int exactReads) => () {
        final started = now;
        var reads = 0;
        return () => ++reads <= exactReads
            ? now - started
            : now - started - const Duration(milliseconds: 5);
      };

  /// Lets every microtask run, which needs a real turn of the event loop and
  /// no real time.
  Future<void> settle() =>
      Zone.root.run(() => Future<void>.delayed(Duration.zero));

  Future<void> _fireNext(Duration? limit) async {
    final due = _timers
        .where((t) => limit == null || t.due <= limit)
        .fold<_FakeTimer?>(
            null,
            (first, t) => first == null ||
                    t.due < first.due ||
                    (t.due == first.due && t.order < first.order)
                ? t
                : first);
    if (due == null) return;
    _timers.remove(due);
    if (due.due > now) now = due.due;
    due.fire();
    await settle();
  }

  /// Moves the clock on by [by], firing each timer that falls due, in order.
  Future<void> elapse(Duration by) async {
    final target = now + by;
    await settle();
    while (_timers.any((t) => t.due <= target)) {
      await _fireNext(target);
    }
    now = target;
  }

  /// Moves the clock on, timer by timer, until [done] has completed with a
  /// value or an error. Throws when it never would.
  Future<void> elapseUntil(Future<Object?> done) async {
    var complete = false;
    unawaited(
        done.then((_) => complete = true, onError: (_) => complete = true));
    await settle();
    while (!complete) {
      if (_timers.isEmpty) throw StateError('nothing left to wait for');
      await _fireNext(null);
    }
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this.due, this.order, this._callback, this._forget);

  final Duration due;
  final int order;
  final void Function() _callback;
  final void Function(_FakeTimer) _forget;
  var _active = true;

  void fire() {
    _active = false;
    _callback();
  }

  @override
  void cancel() {
    _active = false;
    _forget(this);
  }

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

/// A test whose timers run on a [_VirtualTime].
void _timed(String name, Future<void> Function(_VirtualTime time) body,
    {Timeout? timeout}) {
  test(name, () {
    final time = _VirtualTime();
    return runZoned(() => body(time), zoneSpecification: time.spec);
  }, timeout: timeout);
}

/// How a browser WebSocket's opening is waited for, which the browser glue
/// around it cannot be tested for in the VM.
///
/// Catalogue: features/at_lookup/web_socket_open_retry.feature
void main() {
  late _OpeningSocket socket;
  setUp(() => socket = _OpeningSocket());

  Matcher refused(String cause) =>
      throwsA(isA<SecondaryConnectException>().having((e) => e.message,
          'message', allOf(contains('atserver.example:443'), contains(cause))));

  /// One attempt at [socket]: a ladder with no pause, run to its first outcome.
  Future<_OpeningSocket> attempt(
          {Duration attemptTimeout = const Duration(seconds: 30)}) =>
      openWithRetry(() => socket, 'atserver.example', '443',
          attemptTimeout: attemptTimeout,
          backoff: const [Duration.zero, Duration.zero]);

  test('completes once the socket opens, and leaves it open', () async {
    final opening = attempt();
    socket.open.add(null);

    expect(await opening, same(socket));
    expect(socket.closes, 0);
  });

  _timed('a socket that never opens is given up on after attemptTimeout',
      (time) async {
    final opening = attempt(attemptTimeout: const Duration(milliseconds: 20));
    await time.elapseUntil(opening);
    await expectLater(opening, refused('no answer within'));
    expect(socket.closes, 3,
        reason: 'one close per attempt on the same socket');
  });

  test('a close of the lookup it opens for ends the wait at once', () async {
    final abandonment = Abandonment();
    final opening = abandonment.run(attempt);
    abandonment.abandon();

    await expectLater(opening, refused('abandoned'));
    expect(socket.closes, 1);
  }, timeout: const Timeout(Duration(seconds: 5)));

  test('begun after its lookup was closed, it opens no socket', () async {
    final abandonment = Abandonment()..abandon();
    var opened = 0;

    await expectLater(
        abandonment.run(() => openWithRetry(() {
              opened++;
              return socket;
            }, 'atserver.example', '443')),
        refused('abandoned'));
    expect(opened, 0);
  }, timeout: const Timeout(Duration(seconds: 5)));

  group('openWithRetry', () {
    Matcher gaveUp(String cause) =>
        throwsA(isA<SecondaryConnectException>().having(
            (e) => e.message,
            'message',
            allOf(contains('atserver.example:443'), contains(cause))));

    _OpeningSocket farm(List<_OpeningSocket> sockets) {
      final socket = _OpeningSocket();
      sockets.add(socket);
      return socket;
    }

    test(
        'an open retries a socket that closed before open, on a fresh '
        'socket each time', () async {
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          attemptTimeout: const Duration(seconds: 30),
          backoff: const [Duration.zero, Duration.zero]);
      expect(sockets, hasLength(1), reason: 'the first attempt starts at once');

      sockets[0].closed.add(null);
      await pumpEventQueue();
      expect(sockets, hasLength(2));
      sockets[1].closed.add(null);
      await pumpEventQueue();
      expect(sockets, hasLength(3));

      sockets[2].open.add(null);

      expect(await opening, same(sockets[2]));
      expect(sockets[0].closes, 1);
      expect(sockets[1].closes, 1);
      expect(sockets[2].closes, 0);
    });

    _timed('an open waits half a second then one second between attempts',
        (time) async {
      expect(webSocketOpenAttempts, 3);
      expect(webSocketAttemptTimeout, const Duration(seconds: 3));
      expect(webSocketRetryBackoff,
          [const Duration(milliseconds: 500), const Duration(seconds: 1)],
          reason:
              'attempts = backoff + 1, so the attempts and pauses take 10.5 s, plus up to 2 s of '
              'pre-flight: a dead server fails within 12.5 s');

      const attempt = Duration(milliseconds: 20);
      const first = Duration(milliseconds: 30);
      const second = Duration(milliseconds: 40);
      final starts = <Duration>[];
      final opening = openWithRetry(() {
        starts.add(time.now);
        return _OpeningSocket();
      }, 'atserver.example', '443',
          attemptTimeout: attempt, backoff: const [first, second]);

      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('no answer within'));
      final ended = time.now;

      expect(starts, hasLength(3));
      expect(starts[0], Duration.zero);
      expect(starts[1] - starts[0], attempt + first,
          reason: 'one attempt bound of $attempt then a pause of $first');
      expect(starts[2] - starts[1], attempt + second,
          reason: 'one attempt bound of $attempt then a pause of $second');
      expect(ended, attempt * 3 + first + second,
          reason: 'three bounded attempts and both pauses');
    });

    _timed(
        'an open with the shipped defaults starts attempts at 0, 3.5 and 7.5 s',
        (time) async {
      Future<List<Duration>> deadServer(
          {Future<void> Function()? prepare}) async {
        final starts = <Duration>[];
        final opening = openWithRetry(() {
          starts.add(time.now);
          return _OpeningSocket();
        }, 'atserver.example', '443', prepare: prepare);
        await time.elapseUntil(opening);
        await expectLater(opening, gaveUp('no answer within'));
        return starts;
      }

      final begun = time.now;
      final starts = await deadServer();
      expect(
          starts.map((s) => s - begun),
          [
            Duration.zero,
            const Duration(milliseconds: 3500),
            const Duration(milliseconds: 7500),
          ],
          reason:
              'a 3 s attempt then a 0.5 s pause, then a 3 s attempt then 1 s');
      expect(time.now - begun, const Duration(milliseconds: 10500),
          reason: 'with no pre-flight, three attempts and both pauses');

      final waited = time.now;
      final withPreflight =
          await deadServer(prepare: () => Completer<void>().future);
      expect(withPreflight.first - waited, const Duration(seconds: 2),
          reason: 'a pre-flight that never answers is waited on for 2 s');
      expect(time.now - waited, const Duration(milliseconds: 12500),
          reason: 'a dead server fails within 12.5 s');
    });

    test('an open gives up after three failed attempts with the last cause',
        () async {
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          attemptTimeout: const Duration(seconds: 30),
          backoff: const [Duration.zero, Duration.zero]);
      final failure = expectLater(
          opening,
          throwsA(isA<SecondaryConnectException>().having(
              (e) => e.message,
              'message',
              allOf(contains('closed before open'), contains('3 attempts')))));

      for (var i = 0; i < 3; i++) {
        await pumpEventQueue();
        sockets[i].closed.add(null);
      }

      await failure;
      expect(sockets, hasLength(3));
      expect(sockets.map((s) => s.closes), [1, 1, 1]);
    });

    test('an open whose sockets all error gives up naming that cause',
        () async {
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          attemptTimeout: const Duration(seconds: 30),
          backoff: const [Duration.zero, Duration.zero]);
      final failure = expectLater(
          opening,
          throwsA(isA<SecondaryConnectException>().having(
              (e) => e.message,
              'message',
              allOf(
                  contains('WebSocket error'), contains('after 3 attempts')))));

      for (var i = 0; i < 3; i++) {
        await pumpEventQueue();
        sockets[i].error.add(null);
      }

      await failure;
      expect(sockets, hasLength(3));
      expect(sockets.map((s) => s.closes), [1, 1, 1]);
    });

    _timed('an open abandoned during a backoff opens no further socket',
        (time) async {
      final sockets = <_OpeningSocket>[];
      final abandonment = Abandonment();
      final opening = abandonment.run(() => openWithRetry(
              () => farm(sockets), 'atserver.example', '443',
              attemptTimeout: const Duration(milliseconds: 20),
              backoff: const [
                Duration(milliseconds: 200),
                Duration(milliseconds: 200),
              ]));

      await time.elapse(const Duration(milliseconds: 60));
      abandonment.abandon();
      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('abandoned'));
      expect(time.now, const Duration(milliseconds: 60),
          reason: 'the pause ends at once rather than after its 200 ms');
      await time.elapse(const Duration(milliseconds: 250));
      expect(sockets, hasLength(1),
          reason: 'the ladder ended at the abandonment');
      expect(sockets.single.closes, 1);
    });

    _timed('an open abandoned while connecting is not retried', (time) async {
      final sockets = <_OpeningSocket>[];
      final abandonment = Abandonment();
      final opening = abandonment.run(() => openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          attemptTimeout: const Duration(seconds: 5),
          backoff: const [Duration.zero, Duration.zero]));

      await time.elapse(const Duration(milliseconds: 20));
      abandonment.abandon();
      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('abandoned'));
      await time.settle();
      expect(sockets, hasLength(1));
      expect(sockets.single.closes, 1);
    });

    _timed('a caller timeout caps the whole retry ladder', (time) async {
      const timeout = Duration(milliseconds: 130);
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          timeout: timeout,
          startClock: time.clock,
          attemptTimeout: const Duration(milliseconds: 50),
          backoff: const [
            Duration(milliseconds: 50),
            Duration(milliseconds: 50),
          ]);

      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('no answer within $timeout'));
      // 50 ms attempt, 50 ms pause, then 30 ms of budget for a second.
      expect(time.now, timeout);
      expect(sockets, hasLength(2));
      expect(sockets.map((s) => s.closes), [1, 1]);
    });

    _timed('a cap that ends an attempt as it ends opens no further socket',
        (time) async {
      const timeout = Duration(milliseconds: 100);
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          timeout: timeout,
          startClock: time.clock,
          attemptTimeout: const Duration(milliseconds: 50),
          backoff: const [Duration.zero, Duration.zero]);

      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('no answer within $timeout'));
      // The second attempt takes exactly what is left, so the budget is spent
      // when it times out; a third socket would be one the caller never waits
      // for.
      expect(sockets, hasLength(2));
      expect(sockets.every((s) => s.closes == 1), isTrue);
    });

    _timed('an attempt cut to the cap that times out has spent the budget',
        (time) async {
      const timeout = Duration(milliseconds: 80);
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          timeout: timeout,
          startClock: time.slowClock(3),
          attemptTimeout: const Duration(milliseconds: 50),
          backoff: const [Duration.zero, Duration.zero]);

      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('no answer within $timeout'));
      expect(sockets, hasLength(2));
      expect(sockets.map((s) => s.closes), [1, 1]);
    });

    _timed('a pause cut to the cap that ends has spent the budget',
        (time) async {
      const timeout = Duration(milliseconds: 80);
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          timeout: timeout,
          startClock: time.slowClock(2),
          attemptTimeout: const Duration(milliseconds: 50),
          backoff: const [Duration(seconds: 5), Duration(seconds: 5)]);

      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('no answer within $timeout'));
      expect(sockets, hasLength(1));
    });

    _timed('a cap that ends a pause opens no further socket', (time) async {
      const timeout = Duration(milliseconds: 80);
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          timeout: timeout,
          startClock: time.clock,
          attemptTimeout: const Duration(milliseconds: 50),
          backoff: const [Duration(seconds: 5), Duration(seconds: 5)]);

      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('no answer within $timeout'));
      expect(sockets, hasLength(1));
      expect(sockets.single.closes, 1);
    });

    test('an open whose socket constructor throws is not retried', () async {
      var calls = 0;
      _OpeningSocket open() {
        calls++;
        throw StateError('refused URL');
      }

      final opening = openWithRetry(open, 'atserver.example', '443');

      await expectLater(opening, throwsA(isA<StateError>()));
      expect(calls, 1);
    });

    test('an open retries an attempt that errored before open', () async {
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          attemptTimeout: const Duration(seconds: 30),
          backoff: const [Duration.zero, Duration.zero]);

      sockets[0].error.add(null);
      await pumpEventQueue();
      expect(sockets, hasLength(2));

      sockets[1].open.add(null);
      expect(await opening, same(sockets[1]));
      expect(sockets[0].closes, 1);
    });

    // The pre-flight seam: a caller may give the ladder a probe to run once,
    // before its first socket, waiting no longer than `preflightWait` (capped
    // by half of what a caller timeout leaves) for it to answer.

    _timed('a connect prepares once, before its first socket', (time) async {
      expect(webSocketPreflightWait, const Duration(seconds: 2),
          reason: 'the pre-flight wait a caller gets without saying otherwise');
      final events = <String>[];
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () {
            events.add('open');
            return farm(sockets);
          },
          'atserver.example',
          '443',
          attemptTimeout: const Duration(milliseconds: 20),
          backoff: const [Duration.zero, Duration.zero],
          prepare: () {
            events.add('prepare');
            return Future<void>.value();
          },
          preflightWait: const Duration(milliseconds: 50));

      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('no answer within'));
      expect(sockets, hasLength(3));
      expect(events.first, 'prepare',
          reason: 'the pre-flight comes before any socket is opened');
      expect(events.where((event) => event == 'prepare'), hasLength(1),
          reason: 'called once, not again before attempts 2 and 3');
    });

    test('a prepare that fails does not stop the open', () async {
      final events = <String>[];
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () {
            events.add('open');
            return farm(sockets);
          },
          'atserver.example',
          '443',
          attemptTimeout: const Duration(seconds: 30),
          backoff: const [Duration.zero, Duration.zero],
          prepare: () {
            events.add('prepare');
            throw StateError('the pre-flight refused');
          },
          preflightWait: const Duration(milliseconds: 50));

      await pumpEventQueue();
      expect(events, ['prepare', 'open'],
          reason: 'the throw from the pre-flight is caught, and ends it');
      sockets.single.open.add(null);
      expect(await opening, same(sockets.single));
    });

    test('a prepare that rejects does not stop the open', () async {
      final sockets = <_OpeningSocket>[];
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          attemptTimeout: const Duration(seconds: 30),
          backoff: const [Duration.zero, Duration.zero],
          prepare: () async => throw StateError('the pre-flight refused'),
          preflightWait: const Duration(milliseconds: 50));

      await pumpEventQueue();
      expect(sockets, hasLength(1),
          reason:
              'a rejected pre-flight ends the wait without ending the ladder');
      sockets.single.open.add(null);
      expect(await opening, same(sockets.single));
    });

    _timed(
        'a prepare that never answers is waited on for at most the '
        'pre-flight wait', (time) async {
      final starts = <Duration>[];
      final sockets = <_OpeningSocket>[];
      final preflight = Completer<void>();
      var settled = 0;
      final opening = openWithRetry(
          () {
            starts.add(time.now);
            return farm(sockets);
          },
          'atserver.example',
          '443',
          attemptTimeout: const Duration(seconds: 2),
          backoff: const [Duration.zero, Duration.zero],
          prepare: () {
            // A Future cannot be cancelled, so anything that settles it shows
            // here; the ladder must leave it pending rather than end it.
            unawaited(preflight.future
                .then((_) => settled++, onError: (_) => settled++));
            return preflight.future;
          },
          preflightWait: const Duration(milliseconds: 150));

      await time.elapse(const Duration(milliseconds: 400));
      expect(starts, hasLength(1));
      expect(starts.single, const Duration(milliseconds: 150),
          reason: 'the ladder waited out the whole pre-flight wait, and no '
              'longer than it');
      expect(preflight.isCompleted, isFalse,
          reason: 'the ladder abandoned its wait, it did not answer for it');
      expect(settled, 0, reason: 'nothing cancelled the pre-flight');

      sockets.single.open.add(null);
      expect(await opening, same(sockets.single));
    }, timeout: const Timeout(Duration(seconds: 5)));

    _timed(
        'a prepare that fails after the ladder stopped waiting raises no '
        'uncaught error', (time) async {
      final uncaught = <Object>[];
      final starts = <Duration>[];
      final sockets = <_OpeningSocket>[];

      final opened = await runZonedGuarded(() async {
        final opening = openWithRetry(() {
          starts.add(time.now);
          return farm(sockets);
        }, 'atserver.example', '443',
            attemptTimeout: const Duration(seconds: 2),
            backoff: const [Duration.zero, Duration.zero],
            prepare: () => Future<void>.delayed(
                const Duration(milliseconds: 300),
                () => throw StateError('the pre-flight failed late')),
            preflightWait: const Duration(milliseconds: 100));

        await time.elapse(const Duration(milliseconds: 150));
        if (sockets.isNotEmpty) sockets.first.open.add(null);
        final socket = await opening;
        await time.elapse(const Duration(milliseconds: 300));
        return socket;
      }, (error, stackTrace) => uncaught.add(error));

      expect(uncaught, isEmpty,
          reason: 'a handler is attached to the pre-flight future');
      expect(starts, hasLength(1));
      expect(starts.single, const Duration(milliseconds: 100),
          reason: 'attempt 1 starts at the 100 ms pre-flight wait, not at the '
              '300 ms rejection');
      expect(opened, same(sockets.single),
          reason: 'the ladder opens as it would with no pre-flight at all');
    }, timeout: const Timeout(Duration(seconds: 10)));

    _timed('a prepare that settles during the backoff is not awaited again',
        (time) async {
      const pause = Duration(milliseconds: 200);
      final starts = <Duration>[];
      final sockets = <_OpeningSocket>[];
      var prepares = 0;

      final opening = openWithRetry(
          () {
            starts.add(time.now);
            return farm(sockets);
          },
          'atserver.example',
          '443',
          attemptTimeout: const Duration(seconds: 2),
          backoff: const [pause, pause],
          prepare: () {
            prepares++;
            return Future<void>.delayed(const Duration(milliseconds: 150));
          },
          preflightWait: const Duration(milliseconds: 50));

      await time.elapse(const Duration(milliseconds: 100));
      expect(sockets, hasLength(1),
          reason: 'attempt 1 starts at the 50 ms pre-flight wait');
      expect(prepares, 1);
      final first = starts.single;

      // The pre-flight settles at ~150 ms, inside the pause before attempt 2.
      sockets.single.error.add(null);
      await time.elapse(const Duration(milliseconds: 80));
      expect(starts, hasLength(1), reason: 'still inside the pause');

      await time.elapse(const Duration(milliseconds: 250));
      expect(starts, hasLength(2));
      expect(starts[1] - first, const Duration(milliseconds: 250),
          reason: 'attempt 2 starts when the $pause pause ends, not later');

      sockets.last.open.add(null);
      expect(await opening, same(sockets.last));
      expect(prepares, 1, reason: 'the pre-flight is not awaited again');
    });

    _timed('an abandonment during prepare opens no socket', (time) async {
      var opens = 0;
      final preflight = Completer<void>();
      final abandonment = Abandonment();
      final opening = abandonment.run(() => openWithRetry(() {
            opens++;
            return _OpeningSocket();
          }, 'atserver.example', '443',
              attemptTimeout: const Duration(seconds: 30),
              backoff: const [Duration.zero, Duration.zero],
              prepare: () => preflight.future,
              preflightWait: const Duration(seconds: 5)));

      await time.elapse(const Duration(milliseconds: 50));
      abandonment.abandon();
      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('abandoned'));
      expect(time.now, const Duration(milliseconds: 50),
          reason: 'the wait for the pre-flight ends at once');
      expect(opens, 0, reason: 'no socket is opened after the abandonment');
    }, timeout: const Timeout(Duration(seconds: 5)));

    _timed('prepare time counts against the ladder budget', (time) async {
      const timeout = Duration(milliseconds: 400);
      final starts = <Duration>[];
      final preflight = Completer<void>();
      final opening = openWithRetry(() {
        starts.add(time.now);
        return _OpeningSocket();
      }, 'atserver.example', '443',
          timeout: timeout,
          startClock: time.clock,
          attemptTimeout: const Duration(seconds: 5),
          backoff: const [
            Duration(milliseconds: 10),
            Duration(milliseconds: 10),
          ],
          prepare: () => preflight.future,
          preflightWait: const Duration(seconds: 10));

      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('no answer within'));
      expect(time.now, timeout,
          reason: 'the caller timeout caps the ladder and the pre-flight');
      expect(starts, isNotEmpty, reason: 'at least one attempt is made');
      expect(starts.first, const Duration(milliseconds: 200),
          reason: 'half the $timeout budget, not the 10 s pre-flight wait');
      expect(preflight.isCompleted, isFalse);
    }, timeout: const Timeout(Duration(seconds: 10)));

    _timed('a budget too small to wait on the pre-flight opens without waiting',
        (time) async {
      const timeout = Duration(milliseconds: 4);
      final sockets = <_OpeningSocket>[];
      final preflight = Completer<void>();
      var prepares = 0;
      final opening = openWithRetry(
          () => farm(sockets), 'atserver.example', '443',
          timeout: timeout,
          startClock: time.clock,
          attemptTimeout: const Duration(seconds: 5),
          backoff: const [Duration.zero, Duration.zero], prepare: () {
        prepares++;
        return preflight.future;
      }, preflightWait: const Duration(seconds: 10));

      await time.elapseUntil(opening);
      await expectLater(opening, gaveUp('no answer within'));
      expect(time.now, timeout,
          reason: 'the $timeout budget ends the ladder, not the 10 s wait');
      expect(prepares, 1, reason: 'the pre-flight is called exactly once');
      expect(preflight.isCompleted, isFalse,
          reason: 'the ladder stopped waiting; it did not answer for it');
      for (final socket in sockets) {
        expect(socket.closes, 1,
            reason: 'every socket the ladder did open was closed');
      }
    }, timeout: const Timeout(Duration(seconds: 5)));
  });

  group('preflightUri', () {
    test('a wss URL pre-flights the https origin', () {
      expect(preflightUri('wss', 'h', '1'), 'https://h:1/');
    });

    test('a ws URL has no pre-flight', () {
      expect(preflightUri('ws', 'h', '1'), isNull);
    });

    test('an IPv6 literal host is bracketed', () {
      expect(preflightUri('wss', '::1', '443'), 'https://[::1]:443/');
    });
  });

  group('preflightStep', () {
    test('a ws connect has no pre-flight', () {
      expect(preflightStep('ws', 'h', '1', (_) async {}), isNull);
    });

    test('a wss connect fetches its origin exactly once, when run', () async {
      final fetched = <String>[];
      final step =
          preflightStep('wss', 'h', '1', (origin) async => fetched.add(origin));
      expect(step, isNotNull);
      expect(fetched, isEmpty, reason: 'nothing is fetched until it is run');
      await step!();
      expect(fetched, ['https://h:1/']);
    });
  });
}
