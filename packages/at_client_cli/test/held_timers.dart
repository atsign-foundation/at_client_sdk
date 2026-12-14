import 'dart:async';

/// Holds the timers made inside [run] that last exactly [duration], so each
/// runs only when the test calls [HeldTimer.fire]; every other timer runs as
/// usual.
class HeldTimers {
  HeldTimers(this.duration);

  final Duration duration;

  /// Every timer held so far, in the order it was made.
  final List<HeldTimer> held = [];

  /// Runs [body] in a zone that holds its timers of [duration].
  T run<T>(T Function() body) =>
      runZoned(body, zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
        if (duration != this.duration) {
          return parent.createTimer(zone, duration, callback);
        }
        final timer = HeldTimer._(callback);
        held.add(timer);
        return timer;
      }));
}

/// A timer [HeldTimers] holds.
class HeldTimer implements Timer {
  HeldTimer._(this._callback);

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
