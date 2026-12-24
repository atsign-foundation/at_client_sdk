import 'dart:async';

import 'package:at_client/src/client/data_event.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';
import 'package:at_utils/at_utils.dart';

class KeystoreTimers {
  KeystoreTimers({
    required LocalSecondary localSecondary,
    required bool Function() isStopped,
    required Stream<DataEvent> dataEvents,
    required void Function(DataEvent) emitDataEvent,
    required AtSignLogger logger,
  })  : _localSecondary = localSecondary,
        _isStopped = isStopped,
        _dataEvents = dataEvents,
        _emitDataEvent = emitDataEvent,
        _logger = logger;

  final LocalSecondary? _localSecondary;
  final bool Function() _isStopped;
  final Stream<DataEvent> _dataEvents;
  final void Function(DataEvent) _emitDataEvent;
  final AtSignLogger _logger;

  // ---------------------------------------------------------------------------
  // Event-driven expiry timer. Arms a one-shot Timer at
  // LocalSecondary.nextExpiryAt(); on fire, drives a sweep via
  // LocalSecondary.deleteExpiredKeys (whose deletes go through _delete
  // and emit DataDeleted events). _expirySweepInFlight suppresses
  // re-arms triggered by the sweep's own emissions — one re-arm at the
  // end picks up the post-sweep state including any mid-sweep writes.
  Timer? _expiryTimer;
  StreamSubscription<DataEvent>? _expirySub;
  bool _expirySweepInFlight = false;

  // Monotonic guard for the async `armExpiryTimer`. Each arm claims a
  // generation; after its `await` it bails if a newer arm has started (or the
  // client has stopped), so concurrent listener-driven arms can't orphan each
  // other's one-shot timer and an in-flight arm can't re-arm after stop().
  int _expiryArmGen = 0;

  /// Floor on the expiry timer's delay after a sweep that removed nothing.
  ///
  /// `nextExpiryAt()` reports expiries already past as well as future ones, so
  /// a record the client cannot delete arms `Duration.zero` again on every
  /// pass and the timer spins at event-loop speed. The floor keeps the retry —
  /// a refusal can be transient — at one pass per interval.
  static const Duration _fruitlessExpirySweepBackoff = Duration(seconds: 30);

  // ---------------------------------------------------------------------------
  // Event-driven availability timer. Symmetric counterpart to the
  // expiry timer above — arms at LocalSecondary.nextAvailableAt(); on
  // fire, walks every key whose availableAt has crossed now, emits
  // DataUpdated for each, and re-arms at the next pending availableAt.
  // Drives the visibility-onset event for records whose availableAt
  // is set in the future at write time. _availableSweepInFlight
  // suppresses re-arms during the sweep's own emissions.
  Timer? _availableTimer;
  StreamSubscription<DataEvent>? _availableSub;
  bool _availableSweepInFlight = false;

  // Monotonic guard for the async `armAvailableTimer` — see `_expiryArmGen`.
  int _availableArmGen = 0;

  Future<void> start() async {
    // Wire the event-driven expiry timer to the data-events stream.
    // Re-arms on every keystore mutation; first arm uses the current
    // cache state (no-op when nothing has TTL).
    _expirySub = _dataEvents.listen((_) {
      if (_expirySweepInFlight) return;
      unawaited(armExpiryTimer());
    });
    await armExpiryTimer();

    // Symmetric wire-up for the availability timer. SEED the
    // already-fired set BEFORE arming the timer: every cached
    // record whose `availableAt` is in the past at startup gets
    // marked as already-emitted so the first sweep doesn't replay
    // it. Without this, restarting the AtClient against an
    // existing storage-dir would re-emit `DataUpdated` for every
    // such record, which AtCollection forwards as
    // CSubItemUpdated / CItemUpdated — making listeners see a
    // fresh stream of "arrivals" when nothing has actually
    // arrived. The semantic of `onAvailableFire` is "fire when
    // availableAt JUST CROSSED" — past crossings observed by an
    // earlier process run shouldn't replay on a later one.
    await _localSecondary?.seedAvailabilityFiredAsOf(DateTime.timestamp());
    _availableSub = _dataEvents.listen((_) {
      if (_availableSweepInFlight) return;
      unawaited(armAvailableTimer());
    });
    await armAvailableTimer();
  }

  Future<void> stop() async {
    _expiryTimer?.cancel();
    _expiryTimer = null;
    await _expirySub?.cancel();
    _expirySub = null;
    _availableTimer?.cancel();
    _availableTimer = null;
    await _availableSub?.cancel();
    _availableSub = null;
  }

  /// Arms (or re-arms) the one-shot expiry [Timer] at the
  /// LocalSecondary's earliest pending expiration. No-op when the
  /// LocalSecondary's event cache reports no TTL'd keys.
  ///
  /// A timestamp in the past arms a `Duration.zero` timer that fires
  /// on the next microtask — effectively immediate.
  /// [afterFruitlessSweep] is set by [onExpiryFire] when the sweep it just
  /// ran removed no keys. A past expiry then cannot be cleared by firing
  /// again immediately, so the delay is floored at
  /// [_fruitlessExpirySweepBackoff] rather than zero.
  Future<void> armExpiryTimer({bool afterFruitlessSweep = false}) async {
    final gen = ++_expiryArmGen;
    _expiryTimer?.cancel();
    _expiryTimer = null;
    final ls = _localSecondary;
    if (ls == null || _isStopped()) return;
    final DateTime? when;
    try {
      when = await ls.nextExpiryAt();
    } catch (_) {
      // NOTE: a stop landing during the await closes the store under it, and
      // there is nobody left to hand that failure to.
      if (_isStopped()) return;
      rethrow;
    }
    // Bail if a newer arm superseded us across the await, or we stopped.
    if (gen != _expiryArmGen || _isStopped()) return;
    if (when == null) return;
    final wait = when.difference(DateTime.timestamp());
    _expiryTimer = Timer(
        expiryTimerDelay(wait, afterFruitlessSweep: afterFruitlessSweep),
        onExpiryFire);
  }

  /// How long to wait before the next expiry sweep, given [untilNextExpiry]
  /// (negative when the earliest expiry is already past).
  ///
  /// A past expiry normally means "sweep now", and the sweep clears the
  /// record so the next one is in the future. When the sweep removed nothing
  /// ([afterFruitlessSweep]) that reasoning does not hold: firing again
  /// immediately re-runs the same computation over the same state, forever.
  /// See [_fruitlessExpirySweepBackoff].
  static Duration expiryTimerDelay(Duration untilNextExpiry,
      {required bool afterFruitlessSweep}) {
    if (!untilNextExpiry.isNegative) return untilNextExpiry;
    return afterFruitlessSweep ? _fruitlessExpirySweepBackoff : Duration.zero;
  }

  Future<void> onExpiryFire() async {
    _expirySweepInFlight = true;
    // NOTE: a throwing sweep counts as fruitless too — it cannot have moved
    // the earliest expiry. See [_fruitlessExpirySweepBackoff].
    var removed = 0;
    try {
      removed = await _localSecondary?.deleteExpiredKeys() ?? 0;
    } on StoppedException {
      _logger.warning('Abandoned the expiry sweep: the client stopped');
    } catch (e, st) {
      _logger.warning('Expiry sweep failed: $e\n$st');
    } finally {
      _expirySweepInFlight = false;
      await armExpiryTimer(afterFruitlessSweep: removed == 0);
    }
  }

  /// Arms (or re-arms) the one-shot availability [Timer] at the
  /// LocalSecondary's earliest pending availableAt. No-op when no
  /// cached key has TTB.
  ///
  /// A timestamp in the past arms a `Duration.zero` timer that fires
  /// on the next microtask — covers the rare race where a record's
  /// availableAt slid into the past between the previous re-arm and
  /// this one.
  Future<void> armAvailableTimer() async {
    final gen = ++_availableArmGen;
    _availableTimer?.cancel();
    _availableTimer = null;
    final ls = _localSecondary;
    if (ls == null || _isStopped()) return;
    final DateTime? when;
    try {
      when = await ls.nextAvailableAt();
    } catch (_) {
      if (_isStopped()) return;
      rethrow;
    }
    // Bail if a newer arm superseded us across the await, or we stopped.
    if (gen != _availableArmGen || _isStopped()) return;
    if (when == null) return;
    final wait = when.difference(DateTime.timestamp());
    _availableTimer = Timer(
      wait.isNegative ? Duration.zero : wait,
      onAvailableFire,
    );
  }

  /// Drives one availability sweep and re-arms the timer for the
  /// next. Walks every key whose `availableAt <= now`, emits a
  /// [DataUpdated] for each, and re-arms in `finally` so a mid-sweep
  /// error doesn't leave the timer disarmed.
  Future<void> onAvailableFire() async {
    _availableSweepInFlight = true;
    try {
      final ls = _localSecondary;
      if (ls == null) return;
      final now = DateTime.timestamp();
      for (final keyStr in await ls.keysWithAvailableAtAtOrBefore(now)) {
        try {
          final atKey = AtKey.fromString(keyStr);
          AtMetaData? meta;
          try {
            meta = await ls.keyStore!.getMeta(keyStr);
          } on StoppedException {
            rethrow;
          } on Exception {
            meta = null;
          }
          if (meta == null) continue;
          _emitDataEvent(DataUpdated(atKey, metadata: meta));
          // Drop from the availability cache so it won't fire again.
          await ls.dropAvailabilityCacheEntry(keyStr);
        } on StoppedException {
          rethrow;
        } on Exception catch (e) {
          _logger.warning('availability sweep failed for $keyStr: $e');
        }
      }
    } on StoppedException {
      _logger.warning('Abandoned the availability sweep: the client stopped');
    } catch (e, st) {
      _logger.warning('Availability sweep failed: $e\n$st');
    } finally {
      _availableSweepInFlight = false;
      await armAvailableTimer();
    }
  }
}
