import 'dart:math' show Random;

import 'package:at_client/src/client/at_client_spec.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_logger.dart' show AtSignLogger;
import 'package:meta/meta.dart';

final _logger = AtSignLogger('ServerMutex');

/// The longest a server mutex may be held.
const Duration maxServerMutexTtl = Duration(minutes: 15);

/// A server mutex this client took, valid until [expiresAt].
class ServerMutexLease {
  /// The record the lock is held on.
  final AtKey key;

  /// When this lease stops being valid, by this client's wall clock as it read
  /// when the lease was made.
  ///
  /// A lease from [ServerMutex.tryAcquireServerMutex] ends no later than the
  /// lock in elapsed time. It is not a fence: a write sent just before
  /// [isSpent] turns can land after the lock expired.
  final DateTime expiresAt;

  final Stopwatch _held;
  final Duration _length;

  /// A lease on [key] that ends at [expiresAt], counted from now in elapsed
  /// time.
  ServerMutexLease(this.key, this.expiresAt)
      : _held = Stopwatch()..start(),
        _length = expiresAt.difference(DateTime.now());

  /// A lease on [key] stamped [expiresAt], spent once the stopwatch it is
  /// given has run for the length it is given.
  @visibleForTesting
  ServerMutexLease.timed(this.key, this.expiresAt, this._held, this._length);

  /// Whether the lease has run out, by the time elapsed since it was made, so
  /// a change to the wall clock neither extends nor shortens it.
  bool get isSpent => _held.elapsed >= _length;

  /// How long the lease has left, by the time elapsed since it was made; zero
  /// once it is spent.
  Duration get remaining {
    final left = _length - _held.elapsed;
    return left > Duration.zero ? left : Duration.zero;
  }
}

/// Short-lived locks shared by every client of an atSign, held on its
/// atServer.
///
/// A lock is an immutable self record with a ttl. The atServer refuses to
/// create it a second time until the ttl runs out, so of all the clients that
/// ask for it, exactly one gets a lease. [tryAcquireServerMutex] never
/// releases a lock early: its ttl is the release. Within at_client, a
/// namespace key's mint lock is also deleted by its holder when that turn ends
/// without an error, while at least a minute of its lease is left and the
/// record still holds the value its take wrote.
///
/// Locks are written straight to the atServer, never to the local store, and
/// with `:nc`, so they reach no client's sync.
///
/// Locks need an atServer from p3.13.0 (at_commons 5.10.0), the first to parse
/// `:nc`; an older one refuses every lock, and [tryAcquireServerMutex] throws.
/// The record stays out of the commit log from c3.16.3 and p3.16.5; between
/// p3.13.0 and those the atServer records the commit anyway. An expired lock
/// stops blocking at once from c3.16.2 and p3.16.5; before that it blocks
/// until the atServer's expiry sweep, up to about ten and a half minutes.
extension ServerMutex on AtClient {
  /// Takes the lock [key] names for [ttl], or returns null when an immutable
  /// record already exists at [key]; a mutable record there is overwritten
  /// and taken.
  ///
  /// The immutable record may be another client's lock, or one this client
  /// took within its ttl. [key] must be a self key of this client's atSign, and is used as
  /// given: no namespace is added to it. [ttl] must be at least a millisecond
  /// and no longer than [maxServerMutexTtl]; either mistake throws an
  /// [ArgumentError] before anything is sent.
  ///
  /// Every failure other than that record existing is thrown, so the caller
  /// decides whether to go ahead without the lock. A failure such as a timeout
  /// can come after the atServer stored the record, and the lock then stays
  /// held until its ttl runs out.
  ///
  /// The record's value is this client's enrollment id, or `primary` for a
  /// client with none, then a colon and a nonce drawn for each take, so no two
  /// leases write the same value.
  Future<ServerMutexLease?> tryAcquireServerMutex(AtKey key,
      {required Duration ttl}) async {
    checkedServerMutexTtl(ttl, 'ttl');
    final record = _lockRecord(getCurrentAtSign()!.toAtsign(), key);
    return _take(getRemoteSecondary()!, record, enrollmentId, ttl);
  }
}

/// Takes the lock [key] names for [ttl] over [remote], an authenticated
/// connection of [atSign] as a client of [enrollmentId], or returns null when
/// an immutable record already exists at [key]; what
/// [ServerMutex.tryAcquireServerMutex] does for a client.
///
/// [key] and [ttl] are checked as [ServerMutex.tryAcquireServerMutex] checks
/// them, before anything is sent, and the record holds the same value. Every
/// failure other than that record existing is thrown.
Future<ServerMutexLease?> takeServerMutex(RemoteSecondary remote,
    {required Atsign atSign,
    required String? enrollmentId,
    required AtKey key,
    required Duration ttl}) async {
  checkedServerMutexTtl(ttl, 'ttl');
  return _take(remote, _lockRecord(atSign, key), enrollmentId, ttl);
}

/// Creates [record] on [remote] as an immutable lock for [ttl], valued for
/// [enrollmentId]; null when the atServer refuses because it exists.
Future<ServerMutexLease?> _take(RemoteSecondary remote, AtKey record,
    String? enrollmentId, Duration ttl) async {
  record.metadata = Metadata()
    ..immutable = true
    ..ttl = ttl.inMilliseconds;
  final holder = _holder(enrollmentId);
  final held = Stopwatch()..start();
  final leaseFrom = DateTime.now();
  try {
    await remote.executeVerb(UpdateVerbBuilder()
      ..atKey = record
      ..value = holder
      ..noCommit = true);
  } on AtException catch (e) {
    if (_isHeldElsewhere(e)) return null;
    rethrow;
  }
  final lease = ServerMutexLease.timed(record, leaseFrom.add(ttl), held, ttl);
  _holders[lease] = holder;
  return lease;
}

/// The lock record's value each lease taken in this isolate wrote.
final Expando<String> _holders = Expando('server mutex holder');

/// Deletes the lock [lease] holds over [remote], once a read of it there finds
/// the value [lease]'s take wrote and at least [margin] of [lease] is left by
/// its stopwatch and by the wall clock, and logs why when it does not.
///
/// The atServer deletes an immutable record unconditionally, so [margin] is
/// how late the delete may land and still remove only this lock. Every
/// failure other than the lock being gone is thrown.
Future<void> releaseServerMutex(RemoteSecondary remote, ServerMutexLease lease,
    {required Duration margin}) async {
  String held;
  try {
    held = await remote.executeVerb(LLookupVerbBuilder()..atKey = lease.key);
  } on KeyNotFoundException {
    held = 'data:null';
  }
  if (held == 'data:null') {
    _logger.info('Not releasing ${lease.key}: it is no longer held');
    return;
  }
  // NOTE: a lease this isolate did not take has no holder, and must still
  // compare unequal here, so the `data:null` answer is handled first.
  if (held != 'data:${_holders[lease]}') {
    _logger.warning('Not releasing ${lease.key}: it no longer names this '
        'client, so it was deleted or taken again while this client held it');
    return;
  }
  if (lease.remaining < margin ||
      lease.expiresAt.difference(DateTime.now()) < margin) {
    _logger.info('Not releasing ${lease.key}: less than $margin of its lease '
        'is left, so it is left to its ttl');
    return;
  }
  await remote.executeVerb(DeleteVerbBuilder()
    ..atKey = lease.key
    ..force = true
    ..noCommit = true);
}

/// [taken] with the stopwatch [held] and the length [length] in place of its
/// own and stamped [expiresAt], still releasable as [taken] is.
@visibleForTesting
ServerMutexLease retimedServerMutexLease(ServerMutexLease taken,
    DateTime expiresAt, Stopwatch held, Duration length) {
  final lease = ServerMutexLease.timed(taken.key, expiresAt, held, length);
  _holders[lease] = _holders[taken];
  return lease;
}

/// [ttl], checked as a server mutex's ttl: at least a millisecond and no
/// longer than [maxServerMutexTtl], or an [ArgumentError] naming [name].
Duration checkedServerMutexTtl(Duration ttl, String name) {
  // NOTE: the ttl travels in whole milliseconds, and 0 never expires.
  if (ttl.inMilliseconds < 1 || ttl > maxServerMutexTtl) {
    throw ArgumentError.value(
        ttl,
        name,
        'must be at least a millisecond and no longer than '
        '$maxServerMutexTtl');
  }
  return ttl;
}

/// A lock record's value for a client of [enrollmentId]: the enrollment, or
/// the primary sentinel for a client with none, then a fresh [_nonce].
String _holder(String? enrollmentId) =>
    '${enrollmentId ?? EnrollmentConstants.primaryEnrollmentId}:${_nonce()}';

/// Sixteen random bytes as hex.
String _nonce() {
  final random = Random.secure();
  return [
    for (var i = 0; i < 16; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0')
  ].join();
}

/// The self record [key] names, owned by [atSign].
AtKey _lockRecord(Atsign atSign, AtKey key) {
  final Atsign owner;
  try {
    owner = key.sharedBy == null ? atSign : key.sharedBy!.toAtsign();
  } on InvalidAtSignException {
    throw ArgumentError.value(
        _named(key, atSign), 'key', 'is not owned by $atSign');
  }
  if (owner != atSign) {
    throw ArgumentError.value(
        _named(key, atSign), 'key', 'is not owned by $atSign');
  }
  if (key.sharedWith != null ||
      key.isLocal ||
      key.metadata.isPublic ||
      key.metadata.isCached ||
      key.metadata.isHidden) {
    throw ArgumentError.value(_named(key, atSign), 'key', 'must be a self key');
  }
  final record = AtKey()
    ..key = key.key
    ..namespace = key.namespace
    ..sharedBy = key.sharedBy ?? atSign;
  // NOTE: the flags above don't see a key name that itself names another
  // atSign; only the name as built does.
  if (AtKey.getKeyType(record.toString()) != KeyType.selfKey) {
    throw ArgumentError.value(_named(key, atSign), 'key', 'must be a self key');
  }
  return record;
}

/// [key] as the atServer names it, with [atSign] as its owner when it names
/// none.
String _named(AtKey key, Atsign atSign) => key.sharedBy != null
    ? '$key'
    : '${AtKey()
      ..key = key.key
      ..namespace = key.namespace
      ..sharedWith = key.sharedWith
      ..isLocal = key.isLocal
      ..metadata = key.metadata
      ..sharedBy = '$atSign'}';

/// Whether [e] is the atServer refusing to create a record that exists.
bool _isHeldElsewhere(AtException e) =>
    e.message.toLowerCase().contains('immutable records may not be updated');
