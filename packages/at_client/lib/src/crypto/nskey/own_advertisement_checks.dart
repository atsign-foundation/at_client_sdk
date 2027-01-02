import 'dart:async' show Timer, unawaited;

import 'package:at_client/src/client/server_mutex.dart' show maxServerMutexTtl;
import 'package:at_commons/at_commons.dart' show StoppedException;
import 'package:at_utils/at_logger.dart' show AtSignLogger;
import 'package:meta/meta.dart' show internal, visibleForTesting;

final _logger = AtSignLogger('OwnAdvertisementChecks');

/// Decides when a client asks its atServer which namespace key of its own
/// Atsign is current: on each sign that it may have changed, each [refresh]
/// while the client uses the namespace, and again until the atServer answers.
///
/// One check runs at a time in a namespace. A sign that arrives during one
/// causes another after it, since the first may have been answered before
/// the change.
@internal
class OwnAdvertisementChecks {
  /// [check] asks the atServer about a namespace, and returns the ids of the
  /// keys its answer names; it throws when there was no answer.
  OwnAdvertisementChecks(this._check,
      {required this.refresh,
      this.firstRetry = const Duration(seconds: 1),
      this.longestRetry = const Duration(minutes: 1),
      this.announcementLifetime = maxServerMutexTtl});

  final Future<Set<String>> Function(String namespace) _check;

  /// The wait between an answer and the next check of a namespace in use.
  final Duration refresh;

  /// The wait before the first retry, which doubles up to [longestRetry].
  final Duration firstRetry;
  final Duration longestRetry;

  /// How long a key announced by its private half is looked for. Its publish
  /// happens under a mint lock, so none can follow later than that.
  final Duration announcementLifetime;

  final Map<String, _NamespaceChecks> _byNamespace = {};
  bool _stopped = false;

  /// Whether a check of [namespace] is running, or its last one is to be made
  /// again because it settled nothing.
  @visibleForTesting
  bool isOwed(String namespace) =>
      _byNamespace[namespace.toLowerCase()]?.isOwed ?? false;

  /// The client uses the key of [namespace], from now until [stop].
  void inUse(String namespace) {
    if (_stopped || _of(namespace).inUse) return;
    _of(namespace).inUse = true;
    _ask(namespace);
  }

  /// The key of [namespace] may have changed.
  void mayHaveChanged(String namespace) => _ask(namespace);

  /// The private half of the key [kid] arrived, which is sent before the
  /// public half is published: checks until the atServer names [kid], for at
  /// most [announcementLifetime].
  void announced(String namespace, String kid) {
    if (_stopped) return;
    final checks = _of(namespace);
    checks.awaited[kid]?.cancel();
    checks.awaited[kid] = Timer(announcementLifetime, () {
      checks.awaited.remove(kid);
      _logger.info('Stopped looking for key $kid of $namespace: its private '
          'half arrived, and the atServer has not named it as current');
    });
    _ask(namespace);
  }

  /// Ends every check. None starts afterwards.
  void stop() {
    _stopped = true;
    for (final checks in _byNamespace.values) {
      checks.cancel();
    }
    _byNamespace.clear();
  }

  _NamespaceChecks _of(String namespace) =>
      _byNamespace.putIfAbsent(namespace.toLowerCase(), _NamespaceChecks.new);

  void _ask(String namespace) {
    if (_stopped) return;
    final checks = _of(namespace);
    checks
      ..next?.cancel()
      ..next = null
      ..retries = 0;
    if (checks.running) {
      checks.again = true;
      return;
    }
    unawaited(_run(namespace, checks));
  }

  Future<void> _run(String namespace, _NamespaceChecks checks) async {
    checks.running = true;
    var answered = false;
    do {
      checks.again = false;
      try {
        final kids = await _check(namespace);
        answered = true;
        checks.awaited.removeWhere((kid, giveUp) {
          if (!kids.contains(kid)) return false;
          giveUp.cancel();
          return true;
        });
      } on StoppedException {
        stop();
      } on Object catch (e) {
        answered = false;
        _logger.info('Could not ask the atServer which key of $namespace is '
            'current, so the last one it gave stays in use and it is asked '
            'again: $e');
      }
    } while (checks.again && !_stopped);
    checks.running = false;
    if (_stopped) return;
    checks.unsettled = !answered || checks.awaited.isNotEmpty;
    if (!checks.unsettled) checks.retries = 0;
    if (!checks.unsettled && !checks.inUse) return;
    checks.next = Timer(checks.unsettled ? _backOff(checks) : refresh,
        () => unawaited(_run(namespace, checks)));
  }

  Duration _backOff(_NamespaceChecks checks) {
    final wait = firstRetry * (1 << checks.retries.clamp(0, 10));
    checks.retries++;
    return wait < longestRetry ? wait : longestRetry;
  }
}

/// The checks of one namespace.
class _NamespaceChecks {
  bool running = false;
  bool again = false;
  bool inUse = false;

  /// Whether the last check settled nothing: it had no answer, or an announced
  /// key is not published yet.
  bool unsettled = false;
  int retries = 0;

  /// Starts the next check.
  Timer? next;

  /// The announced keys not yet published, each with the timer that gives up
  /// on it.
  final Map<String, Timer> awaited = {};

  bool get isOwed => running || unsettled;

  void cancel() {
    next?.cancel();
    for (final giveUp in awaited.values) {
      giveUp.cancel();
    }
    awaited.clear();
  }
}
