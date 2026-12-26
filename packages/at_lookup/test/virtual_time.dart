import 'dart:async';

import 'package:meta/meta.dart';
import 'package:test/test.dart';

final _clockKey = Object();

/// A clock that moves only when a test moves it: every one-shot [Timer] made in
/// the zone of [timed] waits on it instead of the wall clock.
///
/// Periodic timers, [DateTime.now] and [Stopwatch] stay on the wall clock.
//
// NOTE: imports only dart:async, package:meta and package:test, so that it also
// runs under dart2js.
class VirtualTime {
  Duration now = Duration.zero;
  final _timers = <FakeTimer>[];
  var _created = 0;

  /// The clock of the current zone, or null off the virtual clock.
  static VirtualTime? get current => Zone.current[_clockKey] as VirtualTime?;

  /// The zone that makes every timer a virtual one.
  late final spec =
      ZoneSpecification(createTimer: (self, parent, zone, duration, callback) {
    final timer = FakeTimer(now + duration, _created++,
        zone.bindCallbackGuarded(callback), _timers.remove);
    _timers.add(timer);
    return timer;
  });

  /// For `openWithRetry`'s `startClock`: a clock that starts at zero when the
  /// open begins and reads this virtual time.
  Duration Function() Function() get clock => slowClock(1 << 30);

  /// A [clock] that reads true for [exactReads] reads and 5 ms behind after
  /// them, as when the timer of a wait fires early.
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
        .fold<FakeTimer?>(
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

/// A [Timer] that waits on a [VirtualTime].
class FakeTimer implements Timer {
  FakeTimer(this.due, this.order, this._callback, this._forget);

  final Duration due;
  final int order;
  final void Function() _callback;
  final void Function(FakeTimer) _forget;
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

/// Waits [duration] on the current zone's clock, or really when it has none.
Future<void> pause(Duration duration) =>
    VirtualTime.current?.elapse(duration) ?? Future<void>.delayed(duration);

/// A test whose timers run on a [VirtualTime].
@isTest
void timed(String name, Future<void> Function(VirtualTime time) body,
    {Timeout? timeout}) {
  test(name, () {
    final time = VirtualTime();
    return runZoned(() => body(time),
        zoneValues: {_clockKey: time}, zoneSpecification: time.spec);
  }, timeout: timeout);
}
