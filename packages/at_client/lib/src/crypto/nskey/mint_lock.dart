import 'dart:async' show Completer, unawaited;

import 'package:at_client/src/client/at_client_spec.dart' show AtClient;
import 'package:at_client/src/client/server_mutex.dart';
import 'package:at_commons/at_builders.dart'
    show DeleteVerbBuilder, LLookupVerbBuilder;
import 'package:at_commons/at_commons.dart' show AtKey, StoppedException;
import 'package:at_utils/at_logger.dart' show AtSignLogger;
import 'package:meta/meta.dart' show visibleForTesting;

final _logger = AtSignLogger('MintLock');

/// The least of a lease that must be left, by its stopwatch and by the wall
/// clock, for [MintLock] to delete the lock it holds.
///
/// The atServer deletes an immutable record unconditionally, so a delete that
/// landed after the lock expired would remove the lock a later client took.
/// This is how late a release may land and still remove only its own lock.
const Duration mintLockReleaseMargin = Duration(seconds: 60);

/// Serialises minting a key record between an atSign's own clients, two
/// processes of one enrollment among them.
///
/// The records this guards are mutable, so the interlock cannot be their own
/// immutability: it is a server mutex, a separate short-ttl immutable self key
/// whose creation the atServer refuses to repeat. Each record composes its own
/// lock key and hands it here, ttl and all.
///
/// The winner carries its [ServerMutexLease] into its critical section and
/// refuses to publish once it is spent. The election bounds when clients
/// attempt, not how long the winner takes, so a holder that overran the ttl
/// would publish on top of the client that legitimately won the next one.
///
/// A lock is a protocol, not a guarantee — it narrows a window to the ttl, so
/// every caller still reconciles what it holds against what is published rather
/// than trusting that holding the lock made it the only writer.
class MintLock {
  final AtClient atClient;

  /// Whether a holder whose critical section returns normally deletes its
  /// lock; otherwise only the ttl releases it.
  final bool releasesOnReturn;

  /// Mints running against this `MintLock` instance right now, keyed by lock
  /// record.
  ///
  /// Instance, not process: a `MintLock` is built per [PublishedNskeyKeyRing],
  /// so a caller on another ring meets the wire lock instead, and is refused
  /// like any other client.
  final Map<String, Future<void>> _inFlight = {};

  MintLock(this.atClient, {this.releasesOnReturn = false});

  /// Runs [mint] holding [lockKey], and returns its result.
  ///
  /// Returns null when the lock cannot be taken, without waiting — so a caller
  /// whose [mint] can itself return null should return something non-null from
  /// it, or the two answers become one.
  ///
  /// With [releasesOnReturn], a winner whose [mint] returns deletes the lock,
  /// but only while [mintLockReleaseMargin] of its lease is left and only
  /// after reading the lock from the atServer and finding the value it wrote;
  /// a read or delete that fails is logged and the result still returned.
  /// Otherwise, and whenever [mint] throws, the ttl is the release. So "held"
  /// does not mean another client is minting: every refusal is contention,
  /// whichever client took the lock. A client that took it and stopped before
  /// publishing is refused on its next start until the ttl runs out. That
  /// release depends on an atServer which stops refusing a create once the
  /// record has expired; one that keeps refusing makes the lock permanent.
  Future<T?> withLock<T>(
      AtKey lockKey, Future<T> Function(ServerMutexLease lease) mint) async {
    // NOTE: declining rather than returning the winner's result keeps one
    // meaning for a null — "you did not mint".
    final inFlightKey = lockKey.toString();
    final running = _inFlight[inFlightKey];
    if (running != null) {
      _logger.info('A mint for $lockKey is already in flight in this process; '
          'waiting for it rather than racing it, then re-reading');
      await running;
      return null;
    }

    final ttlMillis = lockKey.metadata.ttl;
    if (ttlMillis == null || ttlMillis <= 0) {
      throw ArgumentError.value(
          ttlMillis,
          'lockKey.metadata.ttl',
          'a mint lock needs a ttl: a holder that fails is released by '
              'expiry alone, so without one $lockKey would block minting '
              'permanently');
    }
    final done = Completer<void>();
    _inFlight[inFlightKey] = done.future;
    try {
      final ttl = Duration(milliseconds: ttlMillis);
      final (lease, refused) = await _take(lockKey, ttl);
      if (lease == null) {
        _logger.info('Could not take $lockKey, so nothing is minted under it '
            'this time: $refused');
        return null;
      }
      final minted = await mint(lease);
      if (releasesOnReturn) await _release(lease);
      return minted;
    } finally {
      // NOTE: released only once the mint has published, so a waiter that wakes
      // here re-reads an advertisement that is already on the atServer.
      unawaited(_inFlight.remove(inFlightKey));
      done.complete();
    }
  }

  /// Takes [lockKey] for [ttl], and returns the lease, or else why it could
  /// not be taken.
  Future<(ServerMutexLease?, Object?)> _take(
      AtKey lockKey, Duration ttl) async {
    try {
      final lease = await acquire(lockKey, ttl);
      return (lease, lease == null ? 'its record already exists' : null);
    } catch (e) {
      // NOTE: an Error is a mistake in the call, such as a ttl over the cap,
      // not a reason the lock was unavailable.
      if (e is StoppedException || e is Error) rethrow;
      // NOTE: any failure to take the lock is as much a reason not to mint as
      // the lock being held.
      return (null, e);
    }
  }

  /// Takes [lockKey] for [ttl] on the atServer; null when it is held.
  @visibleForTesting
  Future<ServerMutexLease?> acquire(AtKey lockKey, Duration ttl) =>
      atClient.tryAcquireServerMutex(lockKey, ttl: ttl);

  /// Deletes the lock [lease] holds, if it still names this client and
  /// [mintLockReleaseMargin] of the lease is left.
  Future<void> _release(ServerMutexLease lease) async {
    final remote = atClient.getRemoteSecondary()!;
    try {
      final held =
          await remote.executeVerb(LLookupVerbBuilder()..atKey = lease.key);
      if (lease.holder == null || held != 'data:${lease.holder}') {
        _logger.info('Not releasing ${lease.key}: it does not name this '
            'client, so it is left to its ttl');
        return;
      }
      if (lease.remaining < mintLockReleaseMargin ||
          lease.expiresAt.difference(DateTime.now()) < mintLockReleaseMargin) {
        _logger.info('Not releasing ${lease.key}: less than '
            '$mintLockReleaseMargin of its lease is left, so it is left to '
            'its ttl');
        return;
      }
      await remote.executeVerb(DeleteVerbBuilder()
        ..atKey = lease.key
        ..force = true
        ..noCommit = true);
    } on StoppedException {
      rethrow;
    } on Exception catch (e) {
      _logger.warning('Could not release ${lease.key}, so it is left to its '
          'ttl; what was minted under it stands: $e');
    }
  }
}
