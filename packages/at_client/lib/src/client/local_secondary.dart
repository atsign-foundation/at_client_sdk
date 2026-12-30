// ignore: deprecated_member_use
import 'package:at_chops/at_chops.dart' show SigningAlgoType;
import 'dart:async';
import 'dart:convert';

import 'package:at_auth/at_auth.dart' show AtKeys, AtKeysIo;
import 'package:at_client/src/enroll/at_sign_credential.dart';
import 'package:at_client/src/enroll/own_grants_record.dart';
import 'package:at_client/src/enroll/authorised_namespaces.dart'
    show grantCovering;
import 'package:at_client/src/client/data_event.dart';
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_client/src/lifecycle/at_connection.dart';
import 'package:at_client/src/response/enrollment.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_client/src/client/secondary.dart';
import 'package:at_client/src/sync/at_sync_queue.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_lookup/at_lookup.dart';
import 'package:at_persistence_secondary_server/at_persistence_secondary_server.dart';
import 'package:at_utils/at_utils.dart';
import 'package:meta/meta.dart';
import 'package:at_client/src/util/swallowed_error.dart';
import 'package:at_client/src/util/keys_shared_with.dart';

/// Contains methods to execute verb on local secondary storage using [executeVerb]
/// Delete and Update commands will be synced to the server
class LocalSecondary implements Secondary {
  final Atsign _atSign;
  final AtKeysIo _atKeysIo;
  final String? Function() _enrollmentId;
  final RemoteSecondary? Function() _remoteSecondary;
  final void Function() _requestSync;
  final bool Function() _isStopped;

  late final AtSignLogger _logger;

  /// Local keystore used to store data for the current atSign.
  /// Commit-log-free (`keyStore.commitLog == null`): client bundles
  /// track sync via [AtSyncQueue] + the synced-commit-id watermark,
  /// not the commit log.
  AtKeyValueStore<String, AtData, AtMetaData?>? keyStore;

  /// Sink for keystore-mutation events. Wired by `AtClientImpl` at
  /// construction to its `emitDataEvent`; left null by
  /// callers that don't need event propagation (most unit-test
  /// fixtures). Emits are silently dropped when null.
  final void Function(DataEvent)? _onEvent;

  void _emit(DataEvent e) => _onEvent?.call(e);

  /// Told of each device write that leaves a record not yet available and
  /// emits no [DataEvent].
  final void Function()? _onStartAhead;

  /// Tracks the `availableAt` timestamp `KeystoreTimers.onAvailableFire`
  /// last emitted `DataUpdated` for, per key. Lets the available-timer
  /// sweep skip keys we've already fired for (the underlying record's
  /// `availableAt` is now in the past but unchanged). A subsequent
  /// `_update` that rewrites the record with a new future
  /// `availableAt` causes the cache's value to differ from this map's
  /// — the sweep then refires.
  ///
  /// In memory only: [seedAvailabilityFiredAsOf] seeds it at start, so a start
  /// announces nothing that was already available.
  ///
  /// **Why a per-key fired map rather than a single `(since, asOf]`
  /// watermark** (the alternative the keystore's
  /// [AtKeyValueStore.peekNewlyAvailable] is built around): the two
  /// agree for forward-moving `availableAt`, but differ when a record's
  /// TTB is re-written to an instant at-or-before the current
  /// watermark — the fired map re-fires it on the next sweep (the value
  /// changed), a watermark window never would. at_client keeps the map
  /// to preserve that re-write semantic; [keysWithAvailableAtAtOrBefore]
  /// applies it as a filter on top of `peekNewlyAvailable`.
  final Map<String, DateTime> _firedAvailableAt = {};

  /// Pending client→server writes: a per-key dedup'd queue of atKey
  /// strings whose latest local write hasn't yet been pushed, handed in open
  /// by the client's storage, which closes it. Populated by [_update] /
  /// [_delete] and consumed by `SyncServiceImpl`. See
  /// `lib/src/sync/at_sync_queue.dart` for the queue's full contract.
  final AtSyncQueue _syncQueue;

  /// Tracks atKeys with a currently-executing [_update] / [_delete] —
  /// i.e. a write that has entered the keystore mutation phase but
  /// hasn't yet enqueued for sync. The sync service's pull-side
  /// conflict-detection consults [isWriteInProgress] alongside the
  /// sync queue, so a pull entry whose atKey matches an in-flight
  /// local write is treated as a conflict (skip apply, preserve the
  /// user's value).
  ///
  /// Without this, the window between [LocalSecondary]'s keystore op
  /// (which writes the new value to Hive) and its `_enqueueForSync`
  /// call (which appends to the sync queue) is unprotected — a pull
  /// firing in that window finds an empty queue, applies its entry,
  /// and silently overwrites the user's just-written value. The push
  /// path then reads the overwritten value and sends *that* to the
  /// server: the bug observed by `bypasscache_test`'s assertion that
  /// the updated value reaches the receiver.
  ///
  /// In-memory only — no Hive write per op. Per [LocalSecondary]
  /// instance.
  final Set<String> _writesInProgress = <String>{};

  /// True if a [_update] or [_delete] for [atKey] is currently
  /// executing on this LocalSecondary. Synchronous, cheap. Consulted
  /// by `SyncServiceImpl._syncFromServer` per pull entry.
  bool isWriteInProgress(String atKey) => _writesInProgress.contains(atKey);

  /// Immutable snapshot of the in-progress writes set. Test-only
  /// seam — production code consults [isWriteInProgress] per key.
  @visibleForTesting
  Set<String> get writesInProgressForTest =>
      Set<String>.unmodifiable(_writesInProgress);

  /// Local storage for [atSign] over [keyStore] and [syncQueue].
  ///
  /// [atKeysIo] is the client's key source.
  /// [enrollmentId] answers the client's enrollment id, and is read each time
  /// it is used.
  /// [remoteSecondary] answers the client's connection to its atServer, and is
  /// read each time it is used.
  /// [requestSync] asks the client's sync service to sync, and is called each
  /// time a sync is wanted.
  /// [isStopped] says whether the client has stopped, and is read each time it
  /// is used.
  LocalSecondary({
    required Atsign atSign,
    required AtKeysIo atKeysIo,
    required String? Function() enrollmentId,
    required RemoteSecondary? Function() remoteSecondary,
    required void Function() requestSync,
    required bool Function() isStopped,
    this.keyStore,
    required AtSyncQueue syncQueue,
    void Function(DataEvent)? onEvent,
    void Function()? onStartAhead,
  })  : _atSign = atSign,
        _atKeysIo = atKeysIo,
        _enrollmentId = enrollmentId,
        _remoteSecondary = remoteSecondary,
        _requestSync = requestSync,
        _isStopped = isStopped,
        _syncQueue = syncQueue,
        _onEvent = onEvent,
        _onStartAhead = onStartAhead {
    _logger = AtSignLogger('LocalSecondary ($_atSign)');
  }

  /// The sync queue, or a [StoppedException] once [release] has run.
  Future<AtSyncQueue> _liveSyncQueue() =>
      _released ? Future.error(_stopped()) : Future.value(_syncQueue);

  bool _released = false;

  StoppedException _stopped() => StoppedException('the client for '
      '$_atSign has stopped and released its storage');

  /// Ends this local secondary's use of its storage, when its client stops:
  /// from here every keystore and sync-queue operation throws
  /// [StoppedException]. The storage closes its own sync queue.
  Future<void> release() async {
    _released = true;
    keyStore = _ReleasedKeyStore(_stopped);
  }

  /// Number of atKeys with pending client→server writes. Reads the
  /// in-memory queue length, without touching the store.
  Future<int> get syncQueueSize async {
    final q = await _liveSyncQueue();
    return q.size;
  }

  /// Synchronous, side-effect-free snapshot of the current queue
  /// size. Returns `null` when the queue has been closed. Used by
  /// `SyncServiceImpl._informSyncProgress` to attach
  /// `pendingPushCount` to events without awaiting (which would
  /// change the relative ordering of progress emission and the
  /// sync round it describes).
  int? get syncQueueSyncSnapshot => _syncQueue.isOpen ? _syncQueue.size : null;

  /// Returns up to [limit] atKey strings from the front of the
  /// pending-write queue in FIFO order. Does NOT remove them; the
  /// caller is expected to call [removeFromSyncQueue] per atKey
  /// after a successful push.
  Future<List<String>> peekSyncQueue({int? limit}) async {
    final q = await _liveSyncQueue();
    return q.peek(limit: limit);
  }

  /// Reads the persisted record (op + ts) for [atKey], or null if
  /// no record exists. Used by `SyncServiceImpl` when building the
  /// outgoing batch — the atKey itself comes from [peekSyncQueue],
  /// the op tells us whether to build update / delete / etc.
  Future<SyncQueueEntry?> readSyncQueueEntry(String atKey) async {
    final q = await _liveSyncQueue();
    return q.readEntry(atKey);
  }

  /// Removes [atKey]'s queue entry only while it is still the version
  /// stamped [seq]; returns whether it removed. The drain's success-path
  /// removal — see [AtSyncQueue.removeIfUnchanged] for why unconditional
  /// removal there loses whichever write replaced the entry mid-flight.
  Future<bool> removeFromSyncQueueIfUnchanged(String atKey, int seq) async {
    final q = await _liveSyncQueue();
    return q.removeIfUnchanged(atKey, seq);
  }

  /// Removes [atKey] from both the in-memory queue and the persisted
  /// box. Called after a successful server-side push, OR when a
  /// drain attempt finds the underlying keystore value missing
  /// (race-tolerated removal: a queue write may have committed
  /// without the keystore write landing, e.g. across a crash).
  Future<void> removeFromSyncQueue(String atKey) async {
    final q = await _liveSyncQueue();
    await q.remove(atKey);
  }

  /// Test seam — production code goes through the public API above.
  /// Direct access to the queue lets tests inject pre-populated
  /// state, assert on persistence-layer behaviour, or close the
  /// queue without tearing down the whole LocalSecondary.
  @visibleForTesting
  Future<AtSyncQueue> get syncQueueForTest => _liveSyncQueue();

  /// Predicate: should a write to [atKey] (with operation [op]) be
  /// enqueued for client→server sync? Returns true for self / shared
  /// / public / reserved keys (the last covers
  /// `publickey.<sharedWith>@me` and `shared_key.<sharedWith>@me`
  /// which the encryption layer needs to reach the recipient).
  ///
  /// Returns false for local keys (`local:` prefix) and invalid keys
  /// (defensive).
  ///
  /// **`cached:` keys, special case for delete:** cached-shared /
  /// cached-public keys are normally created by the pull path
  /// (`_pullToLocal`, with `cameFromServer: true`), so a put-side
  /// enqueue is suppressed by the `cameFromServer` gate before we
  /// reach this predicate. But a *receiver-initiated delete* of a
  /// cached key is genuinely client→server: the user wants the
  /// server to drop its cached copy. Allow `delete` ops on
  /// `cached:` keys to flow through; everything else on `cached:`
  /// stays filtered (rare and ambiguous — the server typically
  /// owns cached-key writes).
  ///
  /// Visible for testing so the predicate's semantics can be locked
  /// down independently of the enqueue flow.
  ///
  /// **Why we check `cached:` as a string prefix first** instead of
  /// relying solely on `AtKey.getKeyType`: the regex-based classifier
  /// in at_commons checks `reservedKey` via `isPartialMatch`, which
  /// returns true for any input that *contains* a reserved-key
  /// substring. `cached:public:publickey@<atSign>` contains
  /// `publickey@<atSign>` (a reserved key) and is therefore
  /// misclassified as `KeyType.reservedKey` rather than
  /// `KeyType.cachedPublicKey`. Without the prefix check, that
  /// misclassification lets cached encryption-public-key writes
  /// (from `AbstractAtKeyEncryption._getSharedWithPublicKey`'s local
  /// cache write) flow into the sync queue, where the server then
  /// rejects them with `AT0003 Invalid syntax` and the no-progress
  /// guard burns retries forever.
  @visibleForTesting
  static bool shouldEnqueueForSync(String atKey, SyncQueueOp op) {
    if (atKey.startsWith('cached:')) {
      // Receiver-initiated delete of a cached key is the one
      // legitimate client→server case for cached:; everything else
      // (puts, meta updates) is server-originated and shouldn't be
      // pushed back.
      return op == SyncQueueOp.delete;
    }
    final type = AtKey.getKeyType(atKey);
    return type == KeyType.selfKey ||
        type == KeyType.sharedKey ||
        type == KeyType.publicKey ||
        type == KeyType.reservedKey;
  }

  /// Enqueues [atKey] for client→server sync with operation [op] and
  /// triggers the sync service to drain. Called from [_update] /
  /// [_delete] AFTER the real keystore operation succeeds. Skips
  /// enqueuing when the write is a server replay
  /// ([cameFromServer] true) or when the key isn't sync-eligible
  /// per [shouldEnqueueForSync].
  ///
  /// Per-key dedup is by construction: a second [AtSyncQueue.enqueue]
  /// for the same [atKey] overwrites the first (UPDATE→DELETE
  /// collapses to DELETE). The commit-log-free keystore produces no
  /// sequence numbers, so there is nothing to reconcile between the
  /// superseded and current op.
  Future<void> _enqueueForSync(
    String atKey,
    SyncQueueOp op, {
    required bool cameFromServer,
  }) async {
    if (cameFromServer) return;
    if (!shouldEnqueueForSync(atKey, op)) return;
    // NOTE: two operations, so two try blocks. Queueing the write is the
    // durable half; asking the sync service to drain is a best-effort nudge on
    // top of it. One catch across both reported every trigger failure as a
    // failure to enqueue, which names the wrong half: the write was already
    // safely queued.
    try {
      final q = await _liveSyncQueue();
      await q.enqueue(atKey, op);
    } catch (e, st) {
      if (e is StoppedException) rethrow;
      // The write is not queued, so nothing will push it until the box
      // becomes accessible again and the periodic safety-net timer finds it.
      _logger.shout('failed to enqueue $atKey for sync: $e\n$st');
      return;
    }

    try {
      // Trigger SyncServiceImpl to drain. Today this enqueues a
      // sync request via the existing request-coalescing layer
      // (`_addSyncRequestToQueue` → microtask → `processSyncRequests`).
      // The sync service then peeks our queue and pushes batches.
      _requestSync();
    } catch (e, st) {
      if (_isStopped()) return;
      logSwallowed(
          _logger,
          e,
          '$atKey is queued for sync, but the sync service could '
          'not be asked to drain, so it waits for the next trigger or for the '
          'periodic safety net: $e\n$st');
    }
  }

  /// The enrollment record [getEnrollmentDetails] keeps, for the enrollment
  /// id the client held when it was set.
  @visibleForTesting
  Enrollment? get enrollment => _kept?.record;

  @visibleForTesting
  set enrollment(Enrollment? value) => _kept =
      value == null ? null : (enrollmentId: _enrollmentId(), record: value);

  /// The record [getEnrollmentDetails] keeps for the enrollment this client
  /// holds now, or null when it keeps none: only the keys store's grants, or
  /// an atServer answer whose every access is text, is kept.
  @internal
  Enrollment? get keptEnrollment {
    final kept = _kept;
    return kept != null && kept.enrollmentId == _enrollmentId()
        ? kept.record
        : null;
  }

  /// The record [getEnrollmentDetails] keeps, with the enrollment id it was
  /// read for.
  ({String? enrollmentId, Enrollment record})? _kept;

  /// Executes a verb builder on the local secondary.
  ///
  /// A scan with a `sharedBy` goes to the atServer and its answer is returned
  /// as received, without `sharedWith` applied.
  ///
  /// Updates and deletes of one record name run one at a time, in the order
  /// they were started.
  ///
  /// `_update` / `_delete` enqueue into the client→server sync queue
  /// themselves whenever the key is sync-eligible and [cameFromServer] is
  /// false.
  ///
  /// When [cameFromServer] is true the caller is replaying a
  /// server-originated change into local storage, or filing a value
  /// it has just fetched from the atServer. The flag tells
  /// `_update` / `_delete` to skip the sync-queue enqueue — the
  /// server already has the entry; bouncing it back would be a loop,
  /// and a queued entry carries only the key's name, so a later drain
  /// would send whatever local storage held by then. Such a change
  /// needs only read access to be stored, since the atServer sent or
  /// accepted it for this enrollment.
  ///
  /// Throws [ArgumentError] for an [UpdateVerbBuilder] whose `expect` is set.
  @override
  Future<String?> executeVerb(VerbBuilder builder,
      {bool cameFromServer = false}) async {
    if (builder is UpdateVerbBuilder) _refuseExpect(builder);
    String? verbResult;

    try {
      if (builder is UpdateVerbBuilder || builder is DeleteVerbBuilder) {
        if (builder is UpdateVerbBuilder) {
          verbResult = await _inTurn(builder.buildKey(),
              () => _update(builder, cameFromServer: cameFromServer));
        } else if (builder is DeleteVerbBuilder) {
          verbResult = await _inTurn(builder.buildKey(),
              () => _delete(builder, cameFromServer: cameFromServer));
        }
      } else if (builder is LLookupVerbBuilder) {
        verbResult = await _llookup(builder);
      } else if (builder is ScanVerbBuilder) {
        verbResult = await _scan(builder);
      }
    } on AtLookUpException catch (e) {
      // Catches AtLookupException and
      // converts to AtClientException. rethrows any other exception.
      throw (AtClientException(e.errorCode, e.errorMessage));
    }
    return verbResult;
  }

  /// Writes [builder]'s record only when local storage holds none under its
  /// name; false means it holds one, and true is also the answer for an
  /// already-expired change from the atServer, which is not stored.
  ///
  /// The check and the write are one step against every other write this
  /// instance makes to the same name, so a copy landing in between — sync
  /// pulling a newer one, say — is never overwritten.
  ///
  /// Throws [ArgumentError] when [builder]'s `expect` is set.
  Future<bool> putIfAbsent(UpdateVerbBuilder builder,
      {bool cameFromServer = false}) async {
    _refuseExpect(builder);
    final key = builder.buildKey();
    try {
      return await _inTurn(key, () async {
        if (await keyStore!.exists(key)) return false;
        await _update(builder, cameFromServer: cameFromServer);
        return true;
      });
    } on AtLookUpException catch (e) {
      throw (AtClientException(e.errorCode, e.errorMessage));
    }
  }

  void _refuseExpect(UpdateVerbBuilder builder) {
    if (builder.expect != null) {
      throw ArgumentError.value(builder.expect, 'builder.expect',
          'only an atServer checks an expectation');
    }
  }

  /// The last write queued for each record name, lower-cased as the keystore
  /// stores it.
  final Map<String, Future<void>> _writeTurns = {};

  /// Runs [write] once every write to [key] this instance started earlier has
  /// finished.
  Future<T> _inTurn<T>(String key, Future<T> Function() write) {
    final name = key.toLowerCase();
    final previous = _writeTurns[name] ?? Future<void>.value();
    final done = Completer<void>();
    _writeTurns[name] = done.future;
    return previous.then((_) => write()).whenComplete(() {
      done.complete();
      if (identical(_writeTurns[name], done.future)) _writeTurns.remove(name);
    });
  }

  Future<String> _update(UpdateVerbBuilder builder,
      {bool cameFromServer = false}) async {
    final updateKey = builder.buildKey();
    // Mark this key as having a write in progress so the sync pull's
    // conflict-detection (in `SyncServiceImpl._syncFromServer`) skips
    // any server entry for the same atKey that arrives during the
    // window between keystore op and queue enqueue. cameFromServer
    // writes are server-applied (no race possible with our own queue).
    if (!cameFromServer) _writesInProgress.add(updateKey);
    try {
      dynamic updateResult;
      if (!await isEnrollmentAuthorizedForOperation(updateKey, builder,
          fromAtServer: cameFromServer)) {
        throw UnAuthorizedException(
            'Cannot perform update on $updateKey due to insufficient privilege');
      }

      // NOTE: ttb 0 is dropped, as is the availableAt an atServer sends with
      // it, because an atServer stores ttb 0 with the arrival time as
      // availableAt for a record with no start delay.
      if (builder.atKey.metadata.ttb == 0) {
        builder.atKey.metadata.ttb = null;
        if (cameFromServer) builder.atKey.metadata.availableAt = null;
      }
      final now = DateTime.timestamp();
      // NOTE: a change from the atServer that has already expired is removed
      // as an expiry rather than stored, since storing it would announce a
      // record no read returns.
      final expiresAt = builder.atKey.metadata.expiresAt;
      if (cameFromServer && expiresAt != null && !expiresAt.isAfter(now)) {
        if (await keyStore!.exists(updateKey)) {
          await _delete(DeleteVerbBuilder()..atKey = builder.atKey,
              cameFromServer: true, localOnly: true);
        }
        return 'data:null';
      }

      // Probe previous metadata BEFORE the write so we can compute
      // visibility transitions for event emission. May throw
      // KeyNotFoundException for first-write — treat as "no previous".
      // The cross-tier safety property here: this LocalSecondary is the
      // only in-process emit point for keystore-mutation events. The
      // notification path from the remote atServer comes through a
      // separate channel (NotificationServiceImpl) and already carries
      // availableAt in the envelope.
      AtMetaData? prevMeta;
      try {
        prevMeta = await keyStore!.getMeta(updateKey);
      } on Exception {
        prevMeta = null;
      }
      final bool? prevVisible =
          prevMeta == null ? null : _visibleAt(prevMeta.availableAt, now);

      // NOTE: fromCommonsMetadata copies none of these times, so the ones the
      // writer or the atServer states are asserted here.
      final given = builder.atKey.metadata;
      final live =
          prevMeta != null && (prevMeta.expiresAt?.isAfter(now) ?? true);
      final asserted = AtAssertedTimestamps(
          createdAt: cameFromServer
              ? given.createdAt
              : (live ? null : given.updatedAt ?? now),
          updatedAt: given.updatedAt,
          expiresAt: given.expiresAt,
          availableAt: given.availableAt);

      late AtMetaData emittedMetadata;
      // Track which op variant we performed so we can record the
      // matching `SyncQueueOp` after the keystore op succeeds.
      late SyncQueueOp syncQueueOp;
      switch (builder.operation) {
        case AtConstants.updateMeta:
          var atMetadata = AtMetaData.fromCommonsMetadata(
            builder.atKey.metadata,
            _atSign,
          );
          updateResult = await keyStore!
              .putMeta(updateKey, atMetadata, assertedTimestamps: asserted);
          emittedMetadata = atMetadata;
          syncQueueOp = SyncQueueOp.updateMeta;
          break;
        default:
          var atData = AtData();
          atData.data = builder.value;
          var atMetadata = AtMetaData.fromCommonsMetadata(
            builder.atKey.metadata,
            _atSign,
          );

          if (_logger.isLoggable('finest')) {
            _logger.finest('Before keyStore.put'
                ' $updateKey'
                ' cameFromServer: $cameFromServer'
                ' ttl ${atMetadata.ttl}'
                ' expiresAt ${atMetadata.expiresAt}'
                ' ttb ${atMetadata.ttb}'
                ' availableAt ${atMetadata.availableAt}'
                '');
          }

          updateResult = await keyStore!.put(
              updateKey, atData..metaData = atMetadata,
              assertedTimestamps: asserted);

          if (_logger.isLoggable('finest')) {
            final AtData? fetchedBack = await keyStore!.get(updateKey);
            _logger.finest('After keyStore.get fetched back'
                ' $updateKey'
                ' cameFromServer: $cameFromServer'
                ' ttl ${fetchedBack?.metaData?.ttl}'
                ' expiresAt ${fetchedBack?.metaData?.expiresAt}'
                ' ttb ${fetchedBack?.metaData?.ttb}'
                ' availableAt ${fetchedBack?.metaData?.availableAt}'
                '');
          }

          emittedMetadata = atMetadata;
          syncQueueOp = SyncQueueOp.updateAll;
          break;
      }
      // Enqueue for client→server sync after the keystore write
      // succeeded (so the queue never points at a missing record
      // for normal writes). `_enqueueForSync` is a no-op when
      // [cameFromServer] is true or the key isn't sync-eligible.
      await _enqueueForSync(
        updateKey,
        syncQueueOp,
        cameFromServer: cameFromServer,
      );

      final newVisible = _visibleAt(emittedMetadata.availableAt, now);
      if (newVisible) {
        _emit(DataUpdated(builder.atKey, metadata: emittedMetadata));
        // If the record carries an availableAt (necessarily in the
        // past since newVisible is true), record it so the
        // available-timer sweep won't re-emit DataUpdated for the
        // same crossing.
        final avail = emittedMetadata.availableAt;
        if (avail != null) {
          _firedAvailableAt[updateKey] = avail;
        } else {
          _firedAvailableAt.remove(updateKey);
        }
      } else if (prevVisible == true) {
        // visible → not-yet: record dropped out of listeners' view.
        // Clear any prior fire record — when the new future
        // availableAt crosses, the timer should fire DataUpdated.
        _emit(DataDeleted(builder.atKey));
        _firedAvailableAt.remove(updateKey);
      } else {
        // Silent (fresh future-write or future→future re-write).
        // The new availableAt differs from any previously fired
        // value, so let the sweep evaluate normally — clear any
        // stale fire record.
        _firedAvailableAt.remove(updateKey);
        if (!cameFromServer) _onStartAhead?.call();
      }

      return 'data:$updateResult';
    } on DataStoreException catch (e) {
      _logger.severe('exception in local update:${e.toString()}');
      rethrow;
    } finally {
      if (!cameFromServer) _writesInProgress.remove(updateKey);
    }
  }

  Future<String> _llookup(LLookupVerbBuilder builder) async {
    var llookupKey = '';
    try {
      llookupKey = builder.buildKey();
      // NOTE: a public key is read whatever the grant.
      if (!llookupKey.startsWith('public:') &&
          !await isEnrollmentAuthorizedForOperation(llookupKey, builder)) {
        throw UnAuthorizedException(
            'Cannot perform llookup on $llookupKey due to insufficient privilege');
      }
      var llookupMeta = await keyStore!.getMeta(llookupKey);
      var isActive = _isActiveKey(llookupMeta);
      String? result;
      if (isActive) {
        var llookupResult = await keyStore!.get(llookupKey);
        result = _prepareResponseData(builder.operation, llookupResult);
      }
      return 'data:$result';
    } on DataStoreException catch (e) {
      _logger.severe('exception in llookup:${e.toString()}');
      rethrow;
    } on KeyNotFoundException catch (e) {
      e.stack(AtChainedException(
          Intent.fetchData, ExceptionScenario.keyNotFound, e.message));
      rethrow;
    }
  }

  /// [isExpiry] marks a deletion the TTL sweep is performing rather than one
  /// an enrollment asked for, and skips the enrollment authorization check.
  ///
  /// Safe because an expiry deletion is `localOnly`: it is never enqueued for
  /// sync and cannot reach anyone else's copy. Without it a client whose
  /// enrollment does not cover a record's namespace could never reclaim that
  /// record.
  Future<String> _delete(DeleteVerbBuilder builder,
      {bool cameFromServer = false,
      bool localOnly = false,
      bool isExpiry = false}) async {
    var deleteKey = builder.buildKey();
    if (!isExpiry &&
        !await isEnrollmentAuthorizedForOperation(deleteKey, builder,
            fromAtServer: cameFromServer)) {
      throw UnAuthorizedException(
          'Cannot perform delete on $deleteKey due to insufficient privilege');
    }
    // Same pull-race protection as _update — a server entry for the
    // same atKey arriving during the keystore-op-to-enqueue window
    // would otherwise overwrite our pending delete with the prior
    // server value (then push pushes back the wrong op).
    if (!cameFromServer && !localOnly) _writesInProgress.add(deleteKey);
    try {
      var deleteResult = await keyStore!.remove(deleteKey);
      // `wasExpired` mirrors `localOnly`, which only a removal for expiry
      // sets: the sweep (see [deleteExpiredKeys]), or a change from the
      // atServer that arrived already expired. Tagging the DataDeleted event
      // lets downstream listeners (notably AtCollection's parent-delete
      // cascade) distinguish autonomous TTL cleanup from user-initiated
      // deletes and skip redundant work for the former.
      _emit(DataDeleted(builder.atKey, wasExpired: localOnly));
      _firedAvailableAt.remove(deleteKey);
      // Enqueue for client→server sync after the keystore op
      // succeeded — UNLESS this is a local-only deletion that
      // doesn't need to propagate. Two suppression paths:
      //
      // - `cameFromServer: true` — the delete was replayed from
      //   the server (`_pullToLocal`), no point bouncing it back.
      // - `localOnly: true` — TTL-driven local cleanup. Both ends
      //   of an Atsign Protocol key relationship expire keys
      //   independently from their own metadata; the publisher's
      //   atServer drops the original at TTL, the receiver's
      //   atServer drops its `cached:` copy at the same TTL. No
      //   client→server tell needed.
      //
      // For caller-initiated deletes (the default both-flags-false
      // case) we DO enqueue, even if the key never existed locally —
      // the user's intent is "make sure it's gone everywhere", and a
      // delete for a never-synced record costs only a commitId++
      // server-side.
      if (!localOnly) {
        await _enqueueForSync(
          deleteKey,
          SyncQueueOp.delete,
          cameFromServer: cameFromServer,
        );
      }
      return 'data:$deleteResult';
    } on DataStoreException catch (e) {
      _logger.severe('exception in delete:${e.toString()}');
      rethrow;
    } finally {
      if (!cameFromServer && !localOnly) _writesInProgress.remove(deleteKey);
    }
  }

  /// Deletes every key currently flagged expired by the underlying
  /// keystore's TTL bookkeeping. Each deletion goes through
  /// [_delete], which fires a [DataDeleted] on the client's `dataEvents`
  /// — so subscribers see expirations the same way they see any other
  /// delete. Returns the number of keys removed.
  ///
  /// Callers arming a timer via the client's `dataEvents` should suppress
  /// re-arms while a sweep is in flight (the events fired during this
  /// method would otherwise cause N redundant re-arms).
  /// `KeystoreTimers.onExpiryFire` does this via its
  /// `_expirySweepInFlight` flag.
  ///
  /// Returns 0 (no-op) when there is no local keystore.
  Future<int> deleteExpiredKeys() async {
    final ks = keyStore;
    if (ks == null) {
      _logger.shout('deleteExpiredKeys called with no local keyStore');
      return 0;
    }
    final expired = await (await ks.getExpiredKeys()).toList();
    if (expired.isEmpty) return 0;
    var deleted = 0;
    for (final keyString in expired) {
      try {
        final atKey = AtKey.fromString(keyString);
        final builder = DeleteVerbBuilder()..atKey = atKey;
        _logger.finer('Deleting expired key $atKey');
        // localOnly: true — TTL expiry happens autonomously at every
        // tier of the Atsign Protocol (publisher atServer, receiver
        // atServer, every atClient). No client→server push needed;
        // the publisher's atServer has already dropped (or will drop)
        // its own copy at the same TTL, and is responsible for the
        // recipients' `cached:` evictions.
        await _inTurn(builder.buildKey(),
            () => _delete(builder, localOnly: true, isExpiry: true));
        deleted++;
      } on StoppedException {
        rethrow;
      } on Exception catch (e) {
        _logger.warning('expiry sweep failed for $keyString: $e');
      }
    }
    return deleted;
  }

  Future<String?> _scan(ScanVerbBuilder builder) async {
    try {
      // Call to remote secondary sever and performs an outbound scan to retrieve values from sharedBy secondary
      // shared with current atSign
      if (builder.sharedBy != null) {
        var command = builder.buildCommand();
        return await _remoteSecondary()!.executeCommand(command, auth: true);
      }
      final keys = await _shownInListing(
          keysSharedWith(
              await (await keyStore!.getKeys(regex: builder.regex)).toList(),
              builder.sharedWith),
          builder);
      var keyString = keys.toString();
      // Apply regex on keyString to remove unnecessary characters and spaces
      keyString = keyString.replaceFirst(RegExp(r'^\['), '');
      keyString = keyString.replaceFirst(RegExp(r'\]$'), '');
      keyString = keyString.replaceAll(', ', ',');
      var keysArray = keyString.isNotEmpty ? (keyString.split(',')) : [];
      return json.encode(keysArray);
    } on DataStoreException catch (e) {
      _logger.severe('exception in scan:${e.toString()}');
      rethrow;
    }
  }

  Future<List<String>> _shownInListing(
      List<String> keys, ScanVerbBuilder builder) async {
    final shown = <String>[];
    for (final key in keys) {
      if (_shouldHideKeys(key, builder.showHiddenKeys)) continue;
      // NOTE: a public key is listed whatever the grant.
      if (key.startsWith('public:') ||
          await isEnrollmentAuthorizedForOperation(key, builder)) {
        shown.add(key);
      }
    }
    return shown;
  }

  bool _shouldHideKeys(String key, bool showHiddenKeys) {
    // If showHidden is set to true, display hidden public keys.
    // So returning false
    if ((key.toString().startsWith('public:__') || key.startsWith('_')) &&
        showHiddenKeys) {
      return false;
    }
    // Do not display keys that starts with 'private:' or 'privatekey:' or public:_
    return key.toString().startsWith('private:') ||
        key.toString().startsWith('privatekey:') ||
        key.toString().startsWith('public:_') ||
        key.startsWith('_');
  }

  /// Verifies if the key is active, If key is active, return true; else false.
  bool _isActiveKey(AtMetaData? atMetaData) {
    // The legacy keys will not have metadata.
    // Returning true if metadata is null
    if (atMetaData == null) return true;
    var ttb = atMetaData.availableAt;
    var ttl = atMetaData.expiresAt;
    if (ttb == null && ttl == null) return true;
    var now = DateTime.now().toUtc().millisecondsSinceEpoch;
    if (ttb != null) {
      var ttbMs = ttb.toUtc().millisecondsSinceEpoch;
      if (ttbMs > now) return false;
    }
    if (ttl != null) {
      var ttlMs = ttl.toUtc().millisecondsSinceEpoch;
      if (ttlMs < now) return false;
    }
    //If TTB or TTL populated but not met, return true.
    return true;
  }

  /// Visibility predicate for event-emission decisions: a record
  /// with this `availableAt` is considered visible at [at]. Mirrors
  /// the `availableAt` arm of [_isActiveKey] and ignores `expiresAt`: the
  /// expiry sweep removes an expired record, and `_update` one that arrives
  /// from the atServer already expired.
  bool _visibleAt(DateTime? availableAt, DateTime at) {
    if (availableAt == null) return true;
    return availableAt.toUtc().millisecondsSinceEpoch <=
        at.toUtc().millisecondsSinceEpoch;
  }

  /// The epoch-zero (UTC) watermark — the "look at the whole history"
  /// lower bound for [AtKeyValueStore.peekNewlyAvailable]'s exclusive
  /// `since`. Every real `availableAt` is strictly after it.
  static final DateTime _epoch =
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  /// The latest instant a [DateTime] holds: the upper bound that takes in
  /// every `availableAt` still to come.
  static final DateTime _endOfTime =
      DateTime.fromMillisecondsSinceEpoch(8640000000000000, isUtc: true);

  /// Earliest pending `expiresAt` across keys with TTL, or `null` if
  /// none. Delegates to [KeyValueStore.nextExpiresAt], answered from
  /// the backend's expiry index (not a full-store scan).
  ///
  /// Returns `null` when there is no local keystore.
  Future<DateTime?> nextExpiryAt() async => await keyStore?.nextExpiresAt();

  /// Earliest pending future `availableAt` across keys with TTB, or
  /// `null` if none. Delegates to [AtKeyValueStore.nextAvailableAt],
  /// which only considers not-yet-born keys (`availableAt > now`) — so
  /// already-fired past crossings are excluded by construction, with
  /// no need to consult [_firedAvailableAt].
  Future<DateTime?> nextAvailableAt() async =>
      await keyStore?.nextAvailableAt();

  /// The keys in local storage that match [regex] and are not yet available.
  ///
  /// Hidden keys and keys the enrollment may not list are left out, as from a
  /// local listing.
  @internal
  Future<List<AtKey>> keysNotYetAvailable(String regex) async {
    final matching = RegExp(regex);
    final waiting = await (await keyStore!
            .peekNewlyAvailable(since: DateTime.timestamp(), asOf: _endOfTime))
        .where(matching.hasMatch)
        .toList();
    final result = <AtKey>[];
    for (final key in await _shownInListing(waiting, ScanVerbBuilder())) {
      try {
        result.add(AtKey.fromString(key));
      } on Exception catch (e) {
        _logger.severe('Unable to form key $key: $e');
      }
    }
    return result;
  }

  /// Keys whose `availableAt` is at-or-before [cutoff] and that
  /// haven't already been fired for the same crossing
  /// ([_firedAvailableAt]). Drives `KeystoreTimers.onAvailableFire`'s
  /// visibility-onset sweep.
  ///
  /// Sources the born-key set from [AtKeyValueStore.peekNewlyAvailable]
  /// over the whole-history window `(epoch, cutoff]`, then applies the
  /// fired-map suppression on top (see the class-level note on why the
  /// per-key fired map is kept rather than a single watermark).
  Future<List<String>> keysWithAvailableAtAtOrBefore(DateTime cutoff) async {
    final ks = keyStore;
    if (ks == null) return const [];
    final born =
        await (await ks.peekNewlyAvailable(since: _epoch, asOf: cutoff))
            .toList();
    final result = <String>[];
    for (final key in born) {
      final avail = (await ks.getMeta(key))?.availableAt;
      if (avail == null) continue;
      final fired = _firedAvailableAt[key];
      if (fired != null && fired.isAtSameMomentAs(avail)) continue;
      result.add(key);
    }
    return result;
  }

  /// Records that the available-timer sweep just emitted
  /// `DataUpdated` for [key], so subsequent sweeps don't re-fire
  /// for the same `availableAt` crossing. A subsequent `_update`
  /// that rewrites the record with a new future `availableAt`
  /// (different from the recorded one) re-enables firing.
  Future<void> dropAvailabilityCacheEntry(String key) async {
    final avail = (await keyStore?.getMeta(key))?.availableAt;
    if (avail != null) {
      _firedAvailableAt[key] = avail;
    }
  }

  /// Pre-marks every key whose `availableAt` is at or before [now] as
  /// "already fired" in the in-memory [_firedAvailableAt] map. The
  /// availability sweep (`KeystoreTimers.onAvailableFire`) checks this
  /// map and skips matching entries, so this prevents the sweep from
  /// replaying historical `availableAt` crossings on every process
  /// start.
  ///
  /// Without this seeding, a freshly-started AtClient with a populated
  /// local hive (e.g. a subscriber restarted with the same
  /// `--storage-dir` while cached entries from a prior publisher
  /// session are still alive) would emit a [DataUpdated] for every
  /// such entry — and AtCollection would forward those as
  /// `CSubItemUpdated` / `CItemUpdated`, so consumer listeners would
  /// see what looks like a fresh stream of arrivals when nothing new
  /// has actually been written.
  ///
  /// The seed is unconditional: any key with a past `availableAt` is
  /// treated as already-fired on this process. New writes that arrive
  /// AFTER seeding go through `_update`, which fires DataUpdated
  /// itself (and records its own `_firedAvailableAt` entry) — so this
  /// only suppresses HISTORICAL replay, not fresh emissions.
  Future<void> seedAvailabilityFiredAsOf(DateTime now) async {
    final ks = keyStore;
    if (ks == null) return;
    final born =
        await (await ks.peekNewlyAvailable(since: _epoch, asOf: now)).toList();
    for (final key in born) {
      final avail = (await ks.getMeta(key))?.availableAt;
      if (avail != null) _firedAvailableAt[key] = avail;
    }
  }

  String? _prepareResponseData(String? operation, AtData? atData) {
    String? result;
    if (atData == null) {
      return result;
    }
    switch (operation) {
      case 'meta':
        result = json.encode(atData.metaData!.toJson());
        break;
      case 'all':
        result = json.encode(atData.toJson());
        break;
      default:
        result = atData.data;
        break;
    }
    return result;
  }

  Future<AtKeys?>? _keySourceRead;

  /// The keys this client's `atKeysIo` holds, or null when the source holds
  /// nothing readable for this Atsign.
  ///
  /// Read once and kept: a file-backed source decrypts on every read and each
  /// key getter below consults it, while the source a client was built with
  /// does not change over that client's life. Callers that ask while the
  /// read is in flight wait for it.
  ///
  /// A source that throws is not an error here. The getters have a keystore
  /// behind them, and a client can legitimately be built before its keyfile
  /// exists.
  Future<AtKeys?> _keysFromSource() => _keySourceRead ??= _readKeySource();

  Future<AtKeys?> _readKeySource() async {
    try {
      return await _atKeysIo.read(_atSign);
    } on Exception catch (e) {
      _logger.finer('the key source holds nothing readable for $_atSign: $e');
      return null;
    }
  }

  /// The APKAM keypair the key source holds for this client's enrollment,
  /// or null when it holds none.
  ///
  /// NOTE: through `authenticationKeyPairFor`, which REFUSES a keypair filed
  /// under an algorithm this build cannot sign with, and that refusal is
  /// not fallen through to the keystore: the keystore holds whichever
  /// credential was written there, which on a retrofitted keyfile is another
  /// enrollment's.
  Future<({SigningAlgoType algorithm, String publicKey, String privateKey})?>
      _keySourceApkam() async =>
          (await _keysFromSource())?.authenticationKeyPairFor(_enrollmentId());

  /// [key]'s value in the keystore; a miss is the keystore's own exception.
  Future<String?> _fromKeystore(String key) async =>
      (await keyStore!.get(key))?.data;

  /// The PKAM private key: the key source's for this enrollment, else the
  /// keystore's.
  Future<String?> getPkamPrivateKey() async =>
      (await _keySourceApkam())?.privateKey ??
      await _fromKeystore(AtConstants.atPkamPrivateKey);

  /// The atSign's encryption private key: the key source's, else the
  /// keystore's.
  Future<String?> getEncryptionPrivateKey() async =>
      (await _keysFromSource())?.encryptionKeyPair?.atPrivateKey.privateKey ??
      await _fromKeystore(AtConstants.atEncryptionPrivateKey);

  /// The PKAM public key: the key source's for this enrollment, else the
  /// keystore's.
  Future<String?> getPkamPublicKey() async =>
      (await _keySourceApkam())?.publicKey ??
      await _fromKeystore(AtConstants.atPkamPublicKey);

  /// [atSign]'s encryption public key: the key source's, else the
  /// keystore's.
  Future<String?> getEncryptionPublicKey(String atSign) async {
    atSign = AtUtils.fixAtSign(atSign);
    return (await _keysFromSource())
            ?.encryptionKeyPair
            ?.atPublicKey
            .publicKey ??
        await _fromKeystore('${AtConstants.atEncryptionPublicKey}$atSign');
  }

  /// The atSign's self-encryption key: the key source's, else the
  /// keystore's.
  Future<String?> getEncryptionSelfKey() async =>
      (await _keysFromSource())?.selfEncryptionKey?.key ??
      await _fromKeystore(AtConstants.atEncryptionSelfKey);

  /// Returns `true` on successfully storing the values into local secondary.
  Future<bool> putValue(String key, String value) async {
    // Commit-log-free: `put` returns `null` (no sequence number) on
    // success and throws on failure. Reaching the return means the
    // write landed.
    var atData = AtData()..data = value;
    await keyStore!.put(key, atData);
    return true;
  }

  /// Whether this client's enrollment may perform [verbBuilder] on [key] in
  /// local storage, decided by its grants as the atServer decides it.
  ///
  /// [fromAtServer] marks a change the atServer sent or accepted for this
  /// enrollment, which needs only read access to be stored.
  Future<bool> isEnrollmentAuthorizedForOperation(
      String key, VerbBuilder verbBuilder,
      {bool fromAtServer = false}) async {
    // Do whatever you want with "local" keys
    if (key.startsWith('local:')) {
      return true;
    }
    // if there is no enrollment, return true
    final enrollment = await getEnrollmentDetails();
    if (isAtSignCredential(_enrollmentId()) ||
        enrollment == null ||
        _shouldSkipKeyFromEnrollmentAuthorization(key)) {
      _logger.finest('Skipping enrollment authorization check for key: $key');
      return true;
    }
    final covering =
        grantCovering(_withImplicitGrants(enrollment.namespace!), key);
    if (covering == null) {
      _logger.finer('Enrollment ${_enrollmentId()} holds no grant '
          'covering $key, so it is not authorized for the operation');
      return false;
    }
    // NOTE: no local operation reaches a __manage key.
    if (covering.namespace == EnrollmentConstants.enrollManageNamespace ||
        covering.grant == EnrollmentConstants.enrollManageNamespace) {
      return false;
    }
    if (fromAtServer) return _grantsRead(covering.access);
    return _isReadAllowed(verbBuilder, covering.access) ||
        _isWriteAllowed(verbBuilder, covering.access);
  }

  /// The enrollment record for the enrollment this client authenticates as,
  /// or null when the client holds no enrollment id: it authenticates with
  /// the atSign's own keys and has no record to read.
  ///
  /// An approved enrollment's namespaces never change, so grants the keys
  /// store records for this enrollment are the atServer's. When it records
  /// them they answer, with the recorded app and device names and the status
  /// approved, and the atServer is not asked. Only when it records none is
  /// the record fetched with `enroll:fetch`. Either answer is kept for the
  /// life of this object, for the enrollment id it was read for, and callers
  /// arriving while a fetch is still to answer share that fetch.
  ///
  /// A failed fetch is not kept, nor a record holding no namespaces or an
  /// access that is not text, nor the record an older at_onboarding_cli left
  /// in local storage, which answers only while no atServer can be reached:
  /// the next caller asks the atServer again. A refusal is not a fallback
  /// case; it throws.
  ///
  /// A revoked or expired enrollment whose keys store records its grants is
  /// not told so here: its local operations go on, and the refusal comes from
  /// its first operation that reaches the atServer, or from sync.
  Future<Enrollment?> getEnrollmentDetails() {
    final enrollmentId = _enrollmentId();
    final kept = keptEnrollment;
    if (kept != null) return Future.value(kept);
    final fetching = _fetching;
    if (fetching != null && fetching.enrollmentId == enrollmentId) {
      return fetching.read;
    }
    late final Future<Enrollment?> read;
    read = _fetchEnrollment(enrollmentId).whenComplete(() {
      if (identical(_fetching?.read, read)) _fetching = null;
    });
    _fetching = (enrollmentId: enrollmentId, read: read);
    return read;
  }

  /// The fetch [getEnrollmentDetails] callers share until it ends, with the
  /// enrollment id it reads for.
  ({String? enrollmentId, Future<Enrollment?> read})? _fetching;

  Future<Enrollment?> _fetchEnrollment(String? enrollmentId) async {
    final (record, :offlineOnly) = await _getEnrollmentDetails(enrollmentId);
    if (record != null && !offlineOnly && _holdsTextGrants(record)) {
      _kept = (enrollmentId: enrollmentId, record: record);
    }
    return record;
  }

  /// Whether [record] holds a map of namespaces whose every access is text;
  /// a record that does not is not kept, so the next caller asks again.
  static bool _holdsTextGrants(Enrollment record) =>
      record.namespace?.values.every((access) => access is String) ?? false;

  /// The enrollment record for [enrollmentId], and whether it is the record
  /// local storage answered while the atServer was unreachable.
  Future<(Enrollment?, {bool offlineOnly})> _getEnrollmentDetails(
      String? enrollmentId) async {
    if (isAtSignCredential(enrollmentId)) {
      return (null, offlineOnly: false);
    }

    final fromKeyfile = await _enrollmentFromKeyfile(enrollmentId!);
    if (fromKeyfile != null) return (fromKeyfile, offlineOnly: false);

    Enrollment? fromAtServer;
    Object? fetchFailure;
    try {
      fromAtServer = await fetchEnrollmentFromAtServer(enrollmentId);
    } on AtException catch (e) {
      fetchFailure = e;
    } on AtLookUpException catch (e) {
      fetchFailure = e;
    }
    if (fromAtServer != null) return (fromAtServer, offlineOnly: false);

    final offline = fetchFailure != null &&
        classifyConnectionFailure(fetchFailure)?.isOffline == true;
    final recorded =
        offline ? await _enrollmentFromOnboardingRecord(enrollmentId) : null;
    if (recorded != null) {
      _logger.warning('Could not fetch the enrollment record for '
          '$enrollmentId ($fetchFailure); authorising from the grants '
          'local storage last recorded, ${recorded.namespace}, until the '
          'atServer can be reached');
      return (recorded, offlineOnly: true);
    }
    throw AtKeyNotFoundException('Failed to fetch the enrollment record for '
        '$enrollmentId from the atServer'
        '${fetchFailure == null ? '' : ': $fetchFailure'}');
  }

  /// The atServer's record of [enrollmentId], fetched with `enroll:fetch` on
  /// this client's authenticated connection whatever the keys store records,
  /// and neither kept nor written anywhere; null when there is no connection
  /// to ask or it answers nothing. A failed fetch, or an answer that is not
  /// an enrollment record, throws.
  @internal
  Future<Enrollment?> fetchEnrollmentFromAtServer(String enrollmentId) async {
    final answer = await _remoteSecondary()
        ?.executeCommand(enrollFetchCommand(enrollmentId), auth: true);
    if (answer == null) return null;
    final record = enrollmentFromFetchAnswer(answer);
    _logger.info('Namespaces of the fetched enrollment record: '
        '${record.namespace}');
    return record;
  }

  /// The grants the keys store records for [enrollmentId], as an approved
  /// [Enrollment], or null when it records none: a keys store written by an
  /// activation or a retrofit, or before grants were recorded at all.
  Future<Enrollment?> _enrollmentFromKeyfile(String enrollmentId) async {
    final AtKeys keys;
    try {
      keys = await _atKeysIo.read(_atSign);
    } catch (e) {
      _logger.warning('Could not read the keys store for the grants of '
          'enrollment $enrollmentId, so the atServer is asked: $e');
      return null;
    }
    return enrollmentRecordedIn(keys, enrollmentId);
  }

  /// The grants at_onboarding_cli 1.x recorded in local storage once the
  /// enrollment it requested was approved, as an [Enrollment], or null when
  /// there is no such record. A keyfile from that era records no grants
  /// unless a post-quantum start has recorded them.
  Future<Enrollment?> _enrollmentFromOnboardingRecord(
      String enrollmentId) async {
    final String? value;
    try {
      value = (await keyStore?.get('local:$enrollmentId$_atSign'))?.data;
    } on KeyNotFoundException {
      return null;
    }
    if (value == null) return null;
    try {
      final record = jsonDecode(value);
      if (record is! Map<String, dynamic> || record['namespace'] is! Map) {
        return null;
      }
      return Enrollment.fromJSON(record)..enrollmentId = enrollmentId;
    } on FormatException catch (e) {
      _logger.warning('The enrollment record in local storage for '
          '$enrollmentId does not parse, so it cannot authorise: $e');
      return null;
    }
  }

  /// [grants] with the two every enrollment holds on the atServer without
  /// being granted them, added as the atServer adds them: read on
  /// `__atserver` unless a grant names it, and read and write on this
  /// enrollment's own per-enrollment namespace.
  Map<String, dynamic> _withImplicitGrants(Map<String, dynamic> grants) => {
        ...grants,
        if (!grants.containsKey(AtConstants.atServerReservedNamespace))
          AtConstants.atServerReservedNamespace: 'r',
        '${_enrollmentId()}.${EnrollmentConstants.perEnrollmentApproved}': 'rw',
      };

  bool _grantsRead(String access) => access == 'r' || access == 'rw';

  bool _isReadAllowed(VerbBuilder verbBuilder, String access) {
    return (verbBuilder is LLookupVerbBuilder ||
            verbBuilder is LookupVerbBuilder ||
            verbBuilder is ScanVerbBuilder) &&
        (access == 'r' || access == 'rw');
  }

  bool _isWriteAllowed(VerbBuilder verbBuilder, String access) {
    return (verbBuilder is UpdateVerbBuilder ||
            verbBuilder is DeleteVerbBuilder ||
            verbBuilder is NotifyVerbBuilder ||
            // ignore: deprecated_member_use
            verbBuilder is NotifyAllVerbBuilder ||
            verbBuilder is NotifyRemoveVerbBuilder) &&
        access == 'rw';
  }

  /// The enrollment authorization check does not include the following KeyTypes.
  /// Therefore, return true to skip the authorization check.
  /// This applies to Reserved keys, Cached shared keys, Cached public keys, and local keys
  bool _shouldSkipKeyFromEnrollmentAuthorization(String? atKey) {
    if (atKey == null) {
      return false;
    }
    KeyType keyType = AtKey.getKeyType(atKey);
    return (keyType == KeyType.reservedKey ||
        keyType == KeyType.cachedSharedKey ||
        keyType == KeyType.cachedPublicKey ||
        keyType == KeyType.localKey);
  }
}

/// The keystore a stopped client's [LocalSecondary] holds in place of the one
/// it released.
class _ReleasedKeyStore
    implements AtKeyValueStore<String, AtData, AtMetaData?> {
  final StoppedException Function() _stopped;

  _ReleasedKeyStore(this._stopped);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw _stopped();
}
