import 'dart:async';

import 'package:at_client/src/client/data_event.dart';
import 'package:at_client/src/client/local_secondary.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';
import 'package:at_utils/at_utils.dart';

/// The timers that delete a client's records as they expire and emit
/// [DataUpdated] for them as they become available.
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

  final LocalSecondary _localSecondary;
  final bool Function() _isStopped;
  final Stream<DataEvent> _dataEvents;
  final void Function(DataEvent) _emitDataEvent;
  final AtSignLogger _logger;

  Timer? _expiryTimer;
  StreamSubscription<DataEvent>? _expirySub;
  bool _expirySweepInFlight = false;

  int _expiryArmGen = 0;

  // NOTE: stays above zero: `nextExpiryAt()` reports past expiries too, so a
  // record that cannot be deleted would otherwise be swept again at once.
  static const Duration _fruitlessExpirySweepBackoff = Duration(seconds: 30);

  Timer? _availableTimer;
  StreamSubscription<DataEvent>? _availableSub;
  DateTime? _availableDueAt;
  bool _availableSweepInFlight = false;

  int _availableArmGen = 0;

  /// Arms both timers from what the keystore holds, and re-arms them at each
  /// data event. A record already available at the start is not announced.
  Future<void> start() async {
    _expirySub = _dataEvents.listen((_) {
      if (_expirySweepInFlight) return;
      unawaited(armExpiryTimer());
    });
    await armExpiryTimer();

    // NOTE: seeded before the availability timer is armed, so that a start does
    // not announce records that were already available.
    await _localSecondary.seedAvailabilityFiredAsOf(DateTime.timestamp());
    _availableSub = _dataEvents.listen((_) => rearmAvailableTimer());
    await armAvailableTimer();
  }

  /// Arms the availability timer again, unless a sweep is under way, which
  /// arms it as it ends.
  void rearmAvailableTimer() {
    if (_availableSweepInFlight) return;
    unawaited(armAvailableTimer());
  }

  /// Cancels both timers and stops listening for data events. Call it once
  /// `isStopped` answers true, so that an arm or a sweep in flight arms
  /// nothing.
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

  /// Arms the expiry timer for the keystore's earliest expiry, replacing any
  /// already armed, or none when there is no expiry or the client has stopped.
  /// [afterFruitlessSweep] is passed to [expiryTimerDelay].
  Future<void> armExpiryTimer({bool afterFruitlessSweep = false}) async {
    final gen = ++_expiryArmGen;
    _expiryTimer?.cancel();
    _expiryTimer = null;
    if (_isStopped()) return;
    final DateTime? when;
    try {
      when = await _localSecondary.nextExpiryAt();
    } catch (_) {
      // NOTE: a stop landing during the await closes the store under it, and
      // there is nobody left to hand that failure to.
      if (_isStopped()) return;
      rethrow;
    }
    // NOTE: rechecked after the await, so that concurrent arms leave one timer
    // and an arm in flight at a stop leaves none.
    if (gen != _expiryArmGen || _isStopped()) return;
    if (when == null) return;
    final wait = when.difference(DateTime.timestamp());
    _expiryTimer = Timer(
        expiryTimerDelay(wait, afterFruitlessSweep: afterFruitlessSweep),
        onExpiryFire);
  }

  /// How long to wait before the next expiry sweep, given [untilNextExpiry]
  /// (negative when the earliest expiry is already past). A past expiry is
  /// swept at once, or after a back-off when [afterFruitlessSweep].
  static Duration expiryTimerDelay(Duration untilNextExpiry,
      {required bool afterFruitlessSweep}) {
    if (!untilNextExpiry.isNegative) return untilNextExpiry;
    return afterFruitlessSweep ? _fruitlessExpirySweepBackoff : Duration.zero;
  }

  /// Drives one expiry sweep and re-arms the timer for the next. Data events
  /// arriving during the sweep do not re-arm it: the re-arm at its end covers
  /// them.
  Future<void> onExpiryFire() async {
    _expirySweepInFlight = true;
    // NOTE: stays 0 when the sweep throws, so that a failing sweep backs off.
    var removed = 0;
    try {
      removed = await _localSecondary.deleteExpiredKeys();
    } on StoppedException {
      _logger.warning('Abandoned the expiry sweep: the client stopped');
    } catch (e, st) {
      _logger.warning('Expiry sweep failed: $e\n$st');
    } finally {
      _expirySweepInFlight = false;
      // NOTE: a record is in the store before its data event is emitted, so
      // this re-arm sees every write whose event arrived during the sweep.
      await armExpiryTimer(afterFruitlessSweep: removed == 0);
    }
  }

  /// Arms the availability timer for the keystore's next `availableAt`. A
  /// pending timer for an earlier time is kept, as is any pending timer when
  /// there is no next time. A stopped client arms none.
  Future<void> armAvailableTimer() async {
    final gen = ++_availableArmGen;
    if (_isStopped()) return;
    final DateTime? when;
    try {
      when = await _localSecondary.nextAvailableAt();
    } catch (_) {
      if (_isStopped()) return;
      rethrow;
    }
    // NOTE: rechecked after the await, so that concurrent arms leave one timer
    // and an arm in flight at a stop leaves none.
    if (gen != _availableArmGen || _isStopped()) return;
    if (when == null) return;
    // NOTE: a pending timer for an earlier time stays: it may be due already,
    // for a record the store no longer reports as upcoming.
    if (_availableTimer?.isActive == true && _availableDueAt!.isBefore(when)) {
      return;
    }
    _availableTimer?.cancel();
    _availableDueAt = when;
    final wait = when.difference(DateTime.timestamp());
    // NOTE: a timer can fire a fraction of a millisecond early, and a sweep
    // before the start finds nothing, so it waits a millisecond longer.
    _availableTimer = Timer(
      wait.isNegative ? Duration.zero : wait + const Duration(milliseconds: 1),
      onAvailableFire,
    );
  }

  /// Emits a [DataUpdated] for each record that has become available and has
  /// not been announced, then re-arms the timer.
  Future<void> onAvailableFire() async {
    _availableSweepInFlight = true;
    try {
      final now = DateTime.timestamp();
      for (final keyStr
          in await _localSecondary.keysWithAvailableAtAtOrBefore(now)) {
        try {
          final atKey = AtKey.fromString(keyStr);
          AtMetaData? meta;
          try {
            meta = await _localSecondary.keyStore!.getMeta(keyStr);
          } on StoppedException {
            rethrow;
          } on Exception {
            meta = null;
          }
          if (meta == null) continue;
          _emitDataEvent(DataUpdated(atKey, metadata: meta));
          await _localSecondary.dropAvailabilityCacheEntry(keyStr);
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
