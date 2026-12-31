import 'dart:async';

/// Holds the timers made inside [run] whose duration [holds] accepts, so each
/// runs only when the test calls [VirtualTimer.fire], on a clock that firing
/// moves, rather than on the wall clock.
///
/// Every other timer, a zero-length one among them, runs as usual, and so do
/// microtasks and I/O. A test waits for each held timer with [next], so it
/// never depends on how long the code under test takes to make one.
class VirtualTimers {
  VirtualTimers({bool Function(Duration duration)? holds})
      : _holds = holds ?? ((duration) => duration > Duration.zero);

  final bool Function(Duration duration) _holds;
  Duration _now = Duration.zero;
  int _answered = 0;
  final List<Completer<VirtualTimer>> _waiting = [];

  /// Every timer held so far, in the order it was made.
  final List<VirtualTimer> held = [];

  /// The latest due time of a timer fired so far.
  Duration get now => _now;

  /// Starts a clock that reads how far [now] has moved since.
  Duration Function() Function() get startClock => () {
        final started = _now;
        return () => _now - started;
      };

  /// Runs [body] in a zone whose held timers wait on this clock.
  T run<T>(T Function() body) =>
      runZoned(body, zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
        if (!_holds(duration)) {
          return parent.createTimer(zone, duration, callback);
        }
        final timer = VirtualTimer._(this, _now + duration, duration, callback);
        held.add(timer);
        if (_waiting.isNotEmpty) {
          _answered++;
          _waiting.removeAt(0).complete(timer);
        }
        return timer;
      }));

  /// The first held timer [next] has not answered yet, once it has been
  /// made.
  Future<VirtualTimer> next() {
    if (_answered < held.length) return Future.value(held[_answered++]);
    final made = Completer<VirtualTimer>();
    _waiting.add(made);
    return made.future;
  }
}

/// A timer [VirtualTimers] holds.
class VirtualTimer implements Timer {
  VirtualTimer._(this._clock, this.dueAt, this.duration, this._callback);

  final VirtualTimers _clock;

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

  /// Runs it now, as its duration passing would, moving the clock on to
  /// [dueAt], unless it was cancelled or has already run.
  void fire() {
    if (!_active) return;
    _active = false;
    if (dueAt > _clock._now) _clock._now = dueAt;
    _callback();
  }
}
