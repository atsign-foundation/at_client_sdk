import 'dart:async';

import 'package:at_auth/at_auth.dart';
import 'package:at_chops/at_chops.dart' show SigningAlgoType;
import 'package:at_client/src/client/at_client_spec.dart';
import 'package:at_client/src/lifecycle/at_connection.dart';
import 'package:at_client/src/lifecycle/atsign_lifecycle.dart';
import 'package:at_client/src/preference/at_client_particulars.dart';
import 'package:at_client/src/preference/at_client_preference.dart';
import 'package:at_client/src/preference/client_config.dart';
import 'package:at_client/src/secret_sharing/enrollment_symmetric_key.dart'
    show enrollmentApkamSymmetricKeyResolver;
import 'package:at_client/src/storage/at_client_storage.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup.dart'
    show AtLookUpFactory, AtLookupMuxable, SecondaryAddressFinder;
import 'package:at_utils/at_logger.dart';
import 'package:at_utils/at_progress.dart';

final Object _clientCallKey = Object();

/// A key source holding [keys] for one handshake, never a keyfile: it serves
/// a fixed key set to the authenticator and is not a store a client runs on.
AtKeysIo handshakeKeysIo(String atSign, AtKeys keys) =>
    // ignore: invalid_use_of_visible_for_testing_member
    InMemoryAtKeysIo.holding(atSign, keys);

/// An enrollment this device has submitted and the atSign's manager has not
/// yet decided.
///
/// The keys the submission minted are already in [keys], filed under
/// [enrollmentId] as `pending` material together with the app, device and
/// namespaces asked for, so a restart finds them with
/// `Atsign.resumeEnrollment` and picks up here. [client] waits for the
/// decision: approval completes the keys in the store, moves them to
/// active, and opens a client the caller owns; denial, or the request's
/// expiry, removes them and throws.
class PendingEnrollment {
  final Atsign atSign;
  final String enrollmentId;
  final String app;
  final String device;
  final Map<String, String> namespaces;

  /// The store the submission wrote, which approval completes.
  final WrittenAtKeysIo keys;
  final AtRootDomain rootDomain;
  final SigningAlgoType signingAlgo;
  final EnrollmentKeyExchangeMode keyExchangeMode;
  final AtLookupMuxable? _atLookUp;
  final AtLookUpFactory _lookUps;
  final SecondaryAddressFinder _secondaryAddressFinder;
  final AtEnrollment _enrollment;
  final AtSignLogger _logger;

  /// Completed by [stop] or [cancel], which ends the wait.
  final Completer<void> _ended = Completer<void>();
  bool _abandoned = false;

  /// Whether the approval has been written to [keys], completing them.
  bool get approved => _approved;
  bool _approved = false;
  Future<void>? _cancelling;

  /// The [client] calls in flight, each completing once its call has ended.
  final Set<Future<void>> _clientCalls = {};

  /// The handshake connection [awaitApproval] built, while it waits; null for
  /// one the caller supplied.
  AtLookupMuxable? _ownHandshake;

  /// What the wait is doing, as it does it.
  Stream<ProgressEvent> get progress => _enrollment.progressStream;

  /// [lookUps] builds the connection the approval handshake runs on and the
  /// ones the client opened on the completed keys uses, each to the atServer
  /// [secondaryAddressFinder] finds; [atLookUp] is a connection for the
  /// handshake instead, for a caller that already holds one, and is left
  /// open. The handshake's `from:` names the app [particulars] name, as a
  /// client's `AtClientPreference.atClientParticulars` do, and at_client as
  /// the SDK; with no [particulars] the app is named after its program file.
  PendingEnrollment({
    required this.atSign,
    required this.enrollmentId,
    required this.app,
    required this.device,
    required this.namespaces,
    required this.keys,
    required this.rootDomain,
    required this.signingAlgo,
    required this.keyExchangeMode,
    AtLookupMuxable? atLookUp,
    AtClientParticulars? particulars,
    required AtLookUpFactory lookUps,
    required SecondaryAddressFinder secondaryAddressFinder,
  })  : _atLookUp = atLookUp,
        _lookUps = lookUps,
        _secondaryAddressFinder = secondaryAddressFinder,
        _enrollment = enrollmentFor(particulars),
        _logger = AtSignLogger('PendingEnrollment ($atSign)');

  /// Waits for the manager's decision, and on approval completes the keys in
  /// [keys] and moves them to active.
  ///
  /// Somebody decides on their own schedule, so with no [approvalTimeout] the
  /// wait for a decision has no bound. Given one, a wait whose decision has not
  /// arrived within it throws [AtEnrollmentApprovalTimeoutException], having
  /// written nothing, and the request can be waited on again; once an approval
  /// is being filed the limit no longer applies, and [stop] or [cancel] keeps
  /// its own outcome when the limit passes with it. A limit of zero or less
  /// throws before the first poll. The limit stops the handshake connection
  /// this wait built, and no other wait's; a connection the caller supplied is
  /// left open, so a poll in flight on it when the limit passes runs to its end
  /// before this throws. On the web a timer waits at most 2^31 - 1
  /// milliseconds, about 24.8 days, and a longer limit passes at once.
  /// [maxRetries] budgets consecutive failures to reach the atServer, and
  /// [retryInterval] is the pause between polls. A denial, or the request's
  /// expiry, removes this enrollment from [keys] and throws
  /// [AtEnrollmentDeniedException] or [AtEnrollmentExpiredException], both
  /// [AtEnrollmentException]s; when [keys] cannot remove it, the same type is
  /// thrown, its message saying the pending keys stay and why, and the next
  /// resume finds the request again. When the approval lands after another wait
  /// or process has filed it, this wait ends approved as well; when another has
  /// removed the pending keys instead, the approval files nothing and this
  /// throws [AtEnrollmentCancelledException]. A wait begun once the request is
  /// no longer pending throws [AtEnrollmentException] at once. Any other
  /// refusal or failure keeps the request, and [cancel] removes it.
  Future<void> awaitApproval({
    Duration retryInterval = AtEnrollment.defaultRetryInterval,
    int maxRetries = AtEnrollment.defaultMaxRetries,
    Duration? approvalTimeout,
  }) async {
    await _refuseIfEnded();
    final stored = await keys.read(atSign);
    if (!stored.pendingEnrollmentIds.contains(enrollmentId)) {
      throw AtEnrollmentException(
          '$atSign holds nothing pending for enrollment $enrollmentId: it was '
          'already completed, or removed after a denial');
    }
    if (approvalTimeout != null && approvalTimeout <= Duration.zero) {
      throw _limitPassed(approvalTimeout);
    }

    // The handshake proves possession of the keypair filed at submission, so
    // it is handed a copy with that keypair live. The store itself moves only
    // once the atServer has said yes.
    final handshakeKeys = AtKeys.fromJson(stored.toJson())
      ..activatePending(enrollmentId);
    final response = AtEnrollmentResponse(
      enrollmentId,
      EnrollmentStatus.pending,
      atSign: atSign,
      rootDomain: rootDomain,
      atAuthKeys: handshakeKeys,
      session: AtAuthSession(
          atSign: atSign,
          rootDomain: rootDomain,
          atKeysIo: handshakeKeysIo(atSign, handshakeKeys),
          enrollmentId: enrollmentId),
      apkamSymmetricKeyResolver: keyExchangeMode == EnrollmentKeyExchangeMode.pq
          ? enrollmentApkamSymmetricKeyResolver(atSign)
          : null,
    );

    // The handshake's connection, built the way the application chose and
    // closed when it is done; a supplied one is the caller's to close.
    final handshake = _atLookUp ??
        _lookUps(
            atSign: atSign,
            rootDomain: rootDomain,
            authenticator: null,
            secondaryAddressFinder: _secondaryAddressFinder);
    if (_atLookUp == null) _ownHandshake = handshake;
    final limitPassed = Completer<void>();
    final limit = approvalTimeout == null
        ? null
        : Timer(approvalTimeout, () {
            limitPassed.complete();
            if (_atLookUp == null) {
              unawaited(_stopHandshake(
                  handshake, 'as its approval limit passed'));
            }
          });
    try {
      await _refuseIfEnded();
      await _enrollment.waitForApproval(response,
          retryInterval: retryInterval,
          maxRetries: maxRetries,
          atLookup: handshake,
          cancelled: Future.any([_ended.future, limitPassed.future]));
    } on Exception catch (e, stackTrace) {
      if (_ended.isCompleted) throw await _endedOnceCancelled();
      if (limitPassed.isCompleted) {
        Error.throwWithStackTrace(_limitPassed(approvalTimeout!), stackTrace);
      }
      final decided = e is AtEnrollmentExpiredException
          ? 'expired'
          : e is AtEnrollmentDeniedException
              ? 'denied'
              : null;
      if (decided != null) {
        try {
          await _discard(decided);
        } catch (failure) {
          _logger.warning('enrollment $enrollmentId of $atSign was $decided, '
              'and its pending keys could not be removed: $failure');
          final kept = '${(e as AtException).message}; its pending keys could '
              'not be removed and stay in '
              '${theAtKeysStore(keys.describeSource(atSign))}, where the next '
              'resume finds the request again: ${clipForMessage('$failure')}';
          Error.throwWithStackTrace(
              e is AtEnrollmentExpiredException
                  ? AtEnrollmentExpiredException(kept)
                  : AtEnrollmentDeniedException(kept),
              stackTrace);
        }
      }
      rethrow;
    } finally {
      limit?.cancel();
      _ownHandshake = null;
      if (_atLookUp == null) await handshake.close();
    }

    // NOTE: the check that the wait has not ended and the write are one
    // update, so a stop or cancel lands either before the approval is written
    // or after it.
    var found = _Filing.ended;
    await keys.update(atSign, (stored) {
      // NOTE: update may run this again on a fresh read; only the last run
      // counts.
      found = _filingIn(stored);
      if (found != _Filing.pending) return false;
      _completeFrom(stored, handshakeKeys);
      if (signingAlgo == SigningAlgoType.rsa2048) {
        _fileFlat(stored);
      } else {
        stored.activatePending(enrollmentId);
      }
      return true;
    });
    if (found == _Filing.removed) {
      // NOTE: the instruction comes first, so a message clipped at 180
      // characters still says what to do.
      throw AtEnrollmentCancelledException("the atSign's manager can revoke "
          'enrollment "${clipForMessage(enrollmentId, quote: '"')}" of '
          '$atSign: it was approved after its pending keys left '
          '${theAtKeysStore(keys.describeSource(atSign))}, so nothing is '
          'filed');
    }
    if (found == _Filing.ended) throw await _endedOnceCancelled();
    _approved = true;
    _logger.info(found == _Filing.filedElsewhere
        ? 'enrollment $enrollmentId of $atSign is approved, and another wait '
            'for it had already completed its keys'
        : 'enrollment $enrollmentId of $atSign is approved and its keys are '
            'complete');
  }

  /// Waits for the decision, then opens a client on the completed keys.
  ///
  /// The client is the caller's to stop. See `Atsign.open` for [preference],
  /// [namespace], [storage] and [connectBudget]; see [awaitApproval] for
  /// [retryInterval], [maxRetries] and [approvalTimeout], which bounds the
  /// wait for the decision only, and for what a denial does.
  Future<AtClient> client(
    AtClientPreference preference, {
    String? namespace,
    required AtClientStorage storage,
    Duration retryInterval = AtEnrollment.defaultRetryInterval,
    int maxRetries = AtEnrollment.defaultMaxRetries,
    Duration? approvalTimeout,
    Duration connectBudget = AtConnection.defaultBudget,
  }) {
    final ended = Completer<void>();
    _clientCalls.add(ended.future);
    return runZoned(() async {
      await awaitApproval(
          retryInterval: retryInterval,
          maxRetries: maxRetries,
          approvalTimeout: approvalTimeout);
      final client = await atSign.open(
          keys: keys,
          preference: preference,
          namespace: namespace,
          storage: storage,
          atLookUp: _atLookUp,
          lookUps: _lookUps,
          secondaryAddressFinder: _secondaryAddressFinder,
          connectBudget: connectBudget);
      if (_ended.isCompleted) {
        await client.stop();
        throw _endedException();
      }
      return client;
    }, zoneValues: {_clientCallKey: ended.future}).whenComplete(() {
      _clientCalls.remove(ended.future);
      ended.complete();
    });
  }

  /// Ends the wait [client] or [awaitApproval] is in, which then throws
  /// [AtEnrollmentCancelledException] once this enrollment's pending keys
  /// have left [keys], as a denial's do. When [keys] cannot remove them, this
  /// throws what it threw, and a later call tries again.
  ///
  /// An approval already written to [keys], by this wait or another, stays
  /// there, and [approved] says so only of one this wait saw: a caller that
  /// must know whether an approval was filed first reads [keys] afterwards,
  /// which then hold live keys. A [client] call in flight has ended before
  /// this returns, having stopped any client it
  /// opened, so the atSign can be opened again at once; a call made inside
  /// the work that [client] awaits, such as a key store or connection it was
  /// given, does not wait for it. A connection the caller supplied is left
  /// open while the wait runs; once [client] has opened a client on it, that
  /// client owns it, as `Atsign.open` does, so stopping the client stops the
  /// connection too. Nothing withdraws the request on the atServer. Tell the
  /// atSign's manager to deny it: an approval after cancel creates an
  /// enrollment nobody can use, which the manager would then revoke. A second
  /// call after one that succeeded does nothing more, waiting as the first
  /// did.
  Future<void> cancel() async {
    try {
      await (_cancelling ??= _cancelOnce());
    } finally {
      await _clientCallsEnded();
    }
  }

  /// Ends the wait [client] or [awaitApproval] is in, which then throws
  /// [StoppedException], and keeps this enrollment's pending keys in [keys], so
  /// `Atsign.resumeEnrollment` picks the request up again. Sends nothing.
  ///
  /// The handshake connection [awaitApproval] built is closed, and one the
  /// caller supplied is left open. An approval not yet written to [keys] is not
  /// written, and the next resume finds the request approved. A [client] call
  /// in flight has ended before this returns, having stopped any client it
  /// opened on an approval already written, except for a call made inside
  /// the work that [client] awaits, as with [cancel]. A later [cancel] still
  /// abandons the request. Once the wait has ended, by this or by [cancel],
  /// this does nothing more, waiting as the first did.
  Future<void> stop() async {
    if (!_ended.isCompleted) {
      _ended.complete();
      await _stopHandshake(_ownHandshake, 'while stopping its wait');
    }
    await _clientCallsEnded();
  }

  /// Stops [handshake], a connection [awaitApproval] built, if there is one,
  /// logging a failure to stop it, labelled with [when].
  Future<void> _stopHandshake(AtLookupMuxable? handshake, String when) async {
    try {
      await handshake?.stop();
    } on Exception catch (e) {
      _logger.warning('Could not close the handshake connection of '
          'enrollment $enrollmentId of $atSign $when: $e');
    }
  }

  /// What a wait given [limit] throws when no decision arrived within it.
  AtEnrollmentApprovalTimeoutException _limitPassed(Duration limit) =>
      AtEnrollmentApprovalTimeoutException('$atSign', enrollmentId, limit,
          source: keys.describeSource(atSign));

  /// Waits for every [client] call in flight to end, except one this runs
  /// inside, whose end waits on this.
  Future<void> _clientCallsEnded() {
    final inside = Zone.current[_clientCallKey];
    return Future.wait([
      for (final call in _clientCalls)
        if (!identical(call, inside)) call
    ]);
  }

  Future<void> _cancelOnce() async {
    _abandoned = true;
    if (!_ended.isCompleted) _ended.complete();
    try {
      await _ownHandshake?.stop();
    } on Exception catch (e) {
      _logger.warning('Could not close the handshake connection of '
          'enrollment $enrollmentId of $atSign while cancelling its wait; its '
          'pending keys are removed all the same: $e');
    } finally {
      try {
        await _discard('cancelled');
      } catch (_) {
        _cancelling = null;
        rethrow;
      }
    }
  }

  Future<void> _refuseIfEnded() async {
    if (_ended.isCompleted) throw await _endedOnceCancelled();
  }

  /// [_endedException], once the cancel that ended the wait, if one did, has
  /// removed the pending keys, so a caller that exits on it leaves none
  /// behind. The cancel's own failure is reported by [cancel].
  Future<Exception> _endedOnceCancelled() async {
    final cancelling = _cancelling;
    if (_abandoned && cancelling != null) {
      await cancelling.then((_) {}, onError: (Object _) {});
    }
    return _endedException();
  }

  /// What a wait that [cancel] or [stop] ended throws.
  Exception _endedException() {
    final wait = 'the wait for enrollment $enrollmentId of $atSign';
    final store = theAtKeysStore(keys.describeSource(atSign));
    if (_approved) {
      final after = 'after its approval was written; the approved keys stay '
          'in $store';
      return _abandoned
          ? AtEnrollmentCancelledException('$wait was cancelled $after')
          : StoppedException('$wait was stopped $after, to open the atSign '
              'with');
    }
    return _abandoned
        ? AtEnrollmentCancelledException('$wait was cancelled')
        : StoppedException('$wait was stopped; the request stays in $store, '
            'for resumeEnrollment');
  }

  /// Copies onto [stored] what the approval released into [completed]: the
  /// atSign's encryption private key and self-encryption key, the symmetric
  /// key that carried them, and the flat spelling of the enrollment every
  /// published reader looks for.
  ///
  /// NOTE: this and [_fileFlat] write the legacy document shape on the
  /// approval's behalf, filling only what the store does not hold yet, so
  /// the flat fields are read directly here.
  void _completeFrom(AtKeys stored, AtKeys completed) {
    stored.fileLegacyMaterial(
      enrollmentId: enrollmentId,
      encryptionPublicKey: _unlessFiled(
          // ignore: deprecated_member_use
          stored.defaultEncryptionPublicKey,
          stored
              .keysForEnrollment(enrollmentId)
              .where((m) =>
                  m.role == CryptographicMaterialRole.publicEncryption &&
                  m.algorithm == CryptographicMaterialAlgorithm.rsa2048)
              .firstOrNull
              ?.bytes),
      encryptionPrivateKey: _unlessFiled(
          // ignore: deprecated_member_use
          stored.defaultEncryptionPrivateKey,
          // ignore: deprecated_member_use
          completed.defaultEncryptionPrivateKey),
      selfEncryptionKey: _unlessFiled(
          // ignore: deprecated_member_use
          stored.defaultSelfEncryptionKey,
          // ignore: deprecated_member_use
          completed.defaultSelfEncryptionKey),
      apkamSymmetricKey: _unlessFiled(
          // ignore: deprecated_member_use
          stored.apkamSymmetricKey,
          // ignore: deprecated_member_use
          completed.apkamSymmetricKey),
    );
  }

  /// Moves an rsa2048 keypair from the typed pending material into the flat
  /// APKAM fields, leaving the enrollment slot holding its snapshot and no
  /// keys: the shape a legacy enrollment has always had, and the one every
  /// published reader and the self-retrofit expect. Typed active material
  /// under the enrollment would read as a retrofit already done and block
  /// the upgrade a post-quantum posture asks for.
  void _fileFlat(AtKeys stored) {
    final materials = stored.keysForEnrollment(enrollmentId);
    AtBytes? bytesOf(CryptographicMaterialRole role) => materials
        .where((m) =>
            m.role == role &&
            m.algorithm == CryptographicMaterialAlgorithm.rsa2048)
        .firstOrNull
        ?.bytes;
    stored.fileLegacyMaterial(
      apkamPublicKey: _unlessFiled(
          // ignore: deprecated_member_use
          stored.apkamPublicKey,
          bytesOf(CryptographicMaterialRole.publicAuthentication)),
      apkamPrivateKey: _unlessFiled(
          // ignore: deprecated_member_use
          stored.apkamPrivateKey,
          bytesOf(CryptographicMaterialRole.privateAuthentication)),
    );
    final info = stored.enrollmentInfo(enrollmentId);
    stored.discardEnrollment(enrollmentId);
    stored.recordEnrollmentSnapshot(enrollmentId,
        namespaces: info?.namespaces,
        appName: info?.appName,
        deviceName: info?.deviceName);
  }

  /// [value] as [AtKeys.fileLegacyMaterial] takes it, or null to leave the
  /// field as it is when the store already holds [filed].
  static String? _unlessFiled(AtBytes? filed, AtBytes? value) =>
      filed == null ? value?.toString() : null;

  /// What [stored] holds for this enrollment as its approval is filed.
  _Filing _filingIn(AtKeys stored) {
    if (_ended.isCompleted) return _Filing.ended;
    if (stored.pendingEnrollmentIds.contains(enrollmentId)) {
      return _Filing.pending;
    }
    return stored.holdsAuthenticationMaterial &&
            stored.enrollmentToAuthenticateAs() == enrollmentId
        ? _Filing.filedElsewhere
        : _Filing.removed;
  }

  /// Removes this enrollment's pending keys from [keys], after the request
  /// was [why]: denied or cancelled. Throws what [keys] throws.
  Future<void> _discard(String why) async {
    var removed = false;
    await keys.update(atSign, (stored) {
      // NOTE: update may run this again on a fresh read; only the last run
      // counts.
      removed = false;
      if (!stored.pendingEnrollmentIds.contains(enrollmentId)) return false;
      stored
        ..discardEnrollment(enrollmentId)
        ..unfileLegacyEnrollment(enrollmentId);
      removed = true;
      return true;
    });
    if (removed) {
      _logger.info('enrollment $enrollmentId of $atSign was $why; its '
          'pending keys are removed');
    }
  }
}

/// What an approval finds in the AtKeys store as
/// [PendingEnrollment.awaitApproval] files it.
enum _Filing { ended, pending, filedElsewhere, removed }

/// The wait [PendingEnrollment.awaitApproval] or [PendingEnrollment.client]
/// was in ended because its request was cancelled: by
/// [PendingEnrollment.cancel], or by another [PendingEnrollment] for the same
/// request, in this process or another, before the approval was filed.
class AtEnrollmentCancelledException extends AtEnrollmentException {
  AtEnrollmentCancelledException(super.message);
}

/// The wait [PendingEnrollment.awaitApproval] or [PendingEnrollment.client]
/// was given [limit], and the atSign's manager had not decided within it.
///
/// The wait wrote nothing: the request stays pending in the AtKeys store, for
/// the same [PendingEnrollment], or `Atsign.resumeEnrollment`, to wait on
/// again.
class AtEnrollmentApprovalTimeoutException extends AtEnrollmentException {
  final String atSign;
  final String enrollmentId;
  final Duration limit;

  /// [source] describes the AtKeys store the request stays in, as
  /// `AtKeysIo.describeSource` does.
  AtEnrollmentApprovalTimeoutException(
      this.atSign, this.enrollmentId, this.limit,
      {String? source})
      // NOTE: the instruction comes first, so a message clipped at 180
      // characters still says what to do.
      : super('wait again for enrollment '
            '"${clipForMessage(enrollmentId, quote: '"')}" of $atSign, or '
            'resume it with resumeEnrollment: it was not approved within '
            '${_describeLimit(limit)}, and its request stays in '
            '${theAtKeysStore(source)}');

  /// [limit] in the form `1d,2h,3m,4s`.
  static String _describeLimit(Duration limit) {
    if (limit <= Duration.zero) return '${limit.inMicroseconds}us';
    final parts = <String>[];
    var rest = limit.inMicroseconds;
    for (final (unit, size) in const [
      ('d', Duration.microsecondsPerDay),
      ('h', Duration.microsecondsPerHour),
      ('m', Duration.microsecondsPerMinute),
      ('s', Duration.microsecondsPerSecond),
      ('ms', Duration.microsecondsPerMillisecond),
      ('us', 1),
    ]) {
      if (rest >= size) {
        parts.add('${rest ~/ size}$unit');
        rest %= size;
      }
    }
    return parts.join(',');
  }
}

/// `open` was asked to open a keyfile that holds no credential and no
/// pending enrollment, as a denial, a cancel or an expiry leaves it, so there
/// is nothing to authenticate with: the device has to enroll again.
///
/// Its cause is [AtKeysUnusableCause.noCredential].
class AtNoCredentialException extends AtKeysUnusableException {
  AtNoCredentialException(String atSign, {super.source})
      : super(
            '$atSign holds no credential in ${theAtKeysStore(source)}: its '
            'enrollment was denied, cancelled or expired, or never completed, '
            'so there is nothing to authenticate with; enroll again',
            atSign: atSign,
            cause: AtKeysUnusableCause.noCredential);
}

/// `open` was asked to open a keyfile that holds nothing but an enrollment
/// awaiting approval, so there is no credential to authenticate with yet.
/// `Atsign.resumeEnrollment` is the way to pick it up.
///
/// Its cause is [AtKeysUnusableCause.pendingEnrollment].
class AtEnrollmentPendingException extends AtKeysUnusableException {
  final List<String> pendingEnrollmentIds;

  AtEnrollmentPendingException(String atSign, this.pendingEnrollmentIds,
      {super.source})
      : super(
            '$atSign holds no live credential in ${theAtKeysStore(source)}, '
            'only the pending enrollment'
            '${pendingEnrollmentIds.length == 1 ? '' : 's'} '
            '${_quoted(pendingEnrollmentIds)}: resume it with '
            'resumeEnrollment rather than opening it',
            atSign: atSign,
            cause: AtKeysUnusableCause.pendingEnrollment);

  /// [atSign] holds the several pending enrollments [pendingEnrollmentIds].
  @Deprecated('Nothing throws this: an AtKeys store holds at most one pending '
      'enrollment, and Atsign.resumeEnrollment returns it')
  AtEnrollmentPendingException.several(String atSign, this.pendingEnrollmentIds,
      {super.source})
      : super(
            '$atSign holds several pending enrollments: '
            '${_quoted(pendingEnrollmentIds)}',
            atSign: atSign,
            cause: AtKeysUnusableCause.pendingEnrollment);

  static String _quoted(List<String> ids) =>
      ids.map((id) => '"${clipForMessage(id, quote: '"')}"').join(', ');
}
