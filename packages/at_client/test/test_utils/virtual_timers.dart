import 'dart:async';

import 'package:test/test.dart';

/// Holds the timers made inside [run] whose duration [holds] accepts, so they
/// fall due on a clock the test moves with [elapse] or run when the test calls
/// [VirtualTimer.fire], rather than on the wall clock.
///
/// Every other timer, a zero-length one among them, runs as usual, and so do
/// microtasks and I/O.
class VirtualTimers {
  VirtualTimers({bool Function(Duration duration)? holds})
      : _holds = holds ?? ((duration) => duration > Duration.zero);

  final bool Function(Duration duration) _holds;
  Duration _now = Duration.zero;

  /// Every timer held so far, in the order it was made.
  final List<VirtualTimer> held = [];

  /// How far [elapse] has moved the clock.
  Duration get now => _now;

  /// Runs [body] in a zone whose held timers wait on this clock.
  T run<T>(T Function() body) =>
      runZoned(body, zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
        if (!_holds(duration)) {
          return parent.createTimer(zone, duration, callback);
        }
        final timer = VirtualTimer._(_now + duration, duration, callback);
        held.add(timer);
        return timer;
      }));

  /// Moves the clock on by [by], running each held timer that falls due on
  /// the way in the order they fall due, the one made first among those due
  /// at once, and letting the event queue settle after each.
  Future<void> elapse(Duration by) async {
    final until = _now + by;
    await pumpEventQueue();
    while (true) {
      VirtualTimer? next;
      for (final timer in held) {
        if (!timer.isActive || timer.dueAt > until) continue;
        if (next == null || timer.dueAt < next.dueAt) next = timer;
      }
      if (next == null) break;
      _now = next.dueAt;
      next.fire();
      await pumpEventQueue();
    }
    _now = until;
  }
}

/// A timer [VirtualTimers] holds.
class VirtualTimer implements Timer {
  VirtualTimer._(this.dueAt, this.duration, this._callback);

  /// When it falls due on the [VirtualTimers] clock.
  final Duration dueAt;
  final Duration duration;
  final void Function() _callback;
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => _active ? 0 : 1;

  @override
  void cancel() => _active = false;

  /// Runs it now, as its duration passing would, unless it was cancelled or
  /// has already run.
  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }
}
