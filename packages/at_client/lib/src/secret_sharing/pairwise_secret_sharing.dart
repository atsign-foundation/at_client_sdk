import 'dart:async';
import 'dart:math' show Random;
import 'dart:convert' show base64Decode, jsonDecode, jsonEncode, utf8;
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:at_chops/at_chops.dart' show AtKemAlgorithm, PqOpenException;
import 'package:collection/collection.dart' show SetEquality;
import 'package:at_client/src/secret_sharing/pq_envelope.dart'
    show pqOpenFromBase64, pqSealToBase64;
import 'package:at_client/src/client/request_options.dart'
    show DeleteRequestOptions, GetRequestOptions, PutRequestOptions;
import 'package:at_client/src/response/at_notification.dart'
    show AtNotification;
import 'package:at_client/src/service/notification_service.dart'
    show AtNotifyErrorReplyException, NotificationParams;
import 'package:at_client/src/service/sync_service.dart'
    show SyncDirection, SyncProgress, SyncProgressListener, SyncService;
import 'package:at_commons/at_commons.dart'
    show
        AtException,
        AtExceptionManager,
        AtExceptionUtils,
        AtKey,
        AtKeyNotFoundException,
        AtSigningVerificationException,
        AtValue,
        Response,
        StoppedException;
import 'package:at_client/src/mixins/envelope_signing.dart'
    show verifyEnvelopeSignatureOrRefuse;
import 'package:at_client/src/enroll/authorised_namespaces.dart'
    show mayWriteIn;
import 'package:at_client/src/lifecycle/enrollments.dart'
    show AtClientEnrollments;
import 'package:at_client/src/secret_sharing/algo_ids.dart';
import 'package:at_client/src/secret_sharing/enrollment_directory.dart'
    show KeyPackageStatus, NamespaceMember;
import 'package:at_client/src/secret_sharing/envelope_addressing.dart';
import 'package:at_client/src/secret_sharing/key_package.dart';
import 'package:at_client/src/secret_sharing/key_package_registration.dart';
import 'package:at_client/src/secret_sharing/secret_envelope.dart';
import 'package:at_client/src/signing/envelope_signature.dart'
    show EnvelopeType, SignedEnvelope, quotedClaim;
import 'package:at_client/src/secret_sharing/secret_store.dart';
import 'package:at_client/src/util/at_key_grammar.dart'
    show isAtKeyNamespace, isIdShaped;
import 'package:at_client/src/util/swallowed_error.dart';
import 'package:uuid/uuid.dart' show Uuid;
import 'package:meta/meta.dart' show internal, visibleForTesting;

/// A decrypted, signature-verified payload received from another APKAM
/// keypair of the same atSign.
class ReceivedEnvelope {
  /// The key-package id the sender named. Only the handling of a secret
  /// request checks it against the directory; [fromEnrollmentId] is what the
  /// signature proves.
  final String fromKpid;

  /// The enrollment whose APKAM key signed the envelope.
  final String fromEnrollmentId;

  /// The application namespace the envelope was addressed through (and which
  /// the atServer authorized the recipient's enrollment for).
  final String appNamespace;

  final Map<String, dynamic> payload;

  ReceivedEnvelope({
    required this.fromKpid,
    required this.fromEnrollmentId,
    required this.appNamespace,
    required this.payload,
  });
}

/// A [Secret] another APKAM keypair of this atSign shared with this client.
class ReceivedSecret {
  final Secret secret;

  /// The key-package id the sender named. Only the handling of a secret
  /// request checks it against the directory; [fromEnrollmentId] is what the
  /// signature proves.
  final String fromKpid;

  /// The enrollment whose APKAM key signed the envelope.
  final String fromEnrollmentId;

  ReceivedSecret({
    required this.secret,
    required this.fromKpid,
    required this.fromEnrollmentId,
  });
}

/// Decides whether to answer an inbound `kind:'request'` secret pull from
/// [requester] (already resolved + authorized as a key package of the
/// request's namespace). Return `true` to share the requested held secrets,
/// `false` to ignore. Set [PairwiseSecretSharing.answerSecretRequests] to
/// override the default (answer any authorized same-atSign requester — the
/// atServer already gates deliverability by namespace).
typedef SecretRequestPolicy = FutureOr<bool> Function(
    ReceivedEnvelope request, KeyPackage requester);

/// Pairwise encrypted payload exchange between APKAM keypairs of the same
/// atSign.
///
/// To send, a client seals a payload to one of the recipient key package's
/// advertised keys (per the [SecretSharingAlgos.suites] sealing suite), signs
/// the envelope with its APKAM key, and puts it — as a raw-JSON, deliberately
/// un-self-encrypted self key — at
///
///     <msgId>.<recipientKpid>.__ssenv.<appNamespace>@atsign
///
/// The application-namespace suffix is what scopes delivery: the atServer
/// only lets enrollments authorized for `appNamespace` get/scan/sync the
/// envelope. Within that scope the envelope syncs to all of the atSign's
/// clients like any self key, but only the addressed APKAM keypair can decrypt
/// it. The recipient deletes the envelope after consuming it when its
/// enrollment may write in `appNamespace`; an envelope it may only read, and
/// any unconsumed one, expires via [envelopeTtl].
mixin PairwiseSecretSharing on KeyPackageRegistration {
  /// Marker segment in envelope key names — see [EnvelopeAddressing], which
  /// owns the address format.
  static const String envelopeKeyMarker = EnvelopeAddressing.marker;

  /// The context bound into an envelope's key schedule (the `info` argument
  /// to at_chops `pqSeal`/`pqOpen`): this substrate, the sending enrollment
  /// and keypair, the recipient keypair and the namespace.
  ///
  /// A sealed body therefore opens only for the sending enrollment, recipient
  /// and namespace it was sealed for, and the label separates it from every
  /// other `pqSeal`-based protocol.
  ///
  /// Each component, the label `at_client/secret_sharing/v2` first, is its
  /// UTF-8 length as two big-endian bytes followed by those bytes, so no two
  /// sets of fields give the same info. Throws [ArgumentError] for a
  /// component longer than 65535 bytes.
  static Uint8List sealInfoFor({
    required String fromEnrollmentId,
    required String fromKpid,
    required String toKpid,
    required String appNamespace,
  }) {
    final info = BytesBuilder(copy: false);
    for (final component in [
      'at_client/secret_sharing/v2',
      fromEnrollmentId,
      fromKpid,
      toKpid,
      appNamespace,
    ]) {
      final bytes = utf8.encode(component);
      if (bytes.length > 0xffff) {
        throw ArgumentError('A seal info component is ${bytes.length} bytes; '
            'the most it can be is 65535');
      }
      info
        ..addByte(bytes.length >> 8)
        ..addByte(bytes.length & 0xff)
        ..add(bytes);
    }
    return info.takeBytes();
  }

  /// [sealInfoFor] with the parties and namespace [envelope] names.
  static Uint8List sealInfoOf(SecretEnvelope envelope) => sealInfoFor(
        fromEnrollmentId: envelope.fromEnrollmentId,
        fromKpid: envelope.fromKpid,
        toKpid: envelope.toKpid,
        appNamespace: envelope.appNamespace,
      );

  /// How long an unconsumed envelope lives on the atServer.
  Duration envelopeTtl = Duration(days: 7);

  /// How often [startListening] sweeps for envelopes, in addition to sweeping
  /// when sync delivers one. That sweep reads the atServer while
  /// [clientRunsSync] is false or a read of it is owed (see [startListening]),
  /// and the local store otherwise. Every "within a minute" about a periodic
  /// sweep is this interval at its default of one minute.
  Duration sweepInterval = Duration(minutes: 1);

  /// Whether this client runs sync (default true).
  ///
  /// Envelopes reach the local store only via sync, so when this is false
  /// [startListening]'s initial and periodic sweeps read the atServer instead.
  bool clientRunsSync = true;

  /// Whether [sendEnvelope] also sends a best-effort wake-up notification
  /// (default on) with the envelope. Clients that run sync receive envelopes
  /// via sync without it; sync-less clients rely on it (their [startListening]
  /// monitors for it and does a remote sweep).
  ///
  /// The wake-up carries the stored envelope's own key name and no value.
  /// When [storeWithWakeUp] is set, which the client does for the instance
  /// `AtClientSecretSharing.forClient` returns, the envelope's store and the
  /// wake-up go to the atServer as one `batch:` request, the store first, so
  /// the atServer has handled the store before it handles the wake-up. An
  /// atServer that lists `InfoFeature.batchAbortOnFailure` is sent the batch
  /// with `abortOnFailure`, and does not run the wake-up after refusing the
  /// store. Any other atServer answers each entry on its own, and a wake-up it
  /// accepts after refusing the store still reaches recipients, whose sweep
  /// then finds nothing. A refused store fails the send; a refused wake-up, or
  /// one that cannot be built and so is not sent, is logged as a warning and
  /// the send succeeds. The send also fails when the batch's reply does not
  /// arrive or cannot be read, in which case the envelope may have been stored
  /// and its wake-up sent.
  /// When the client cannot send the two together (its notification service
  /// is not the SDK's, or the batch is too long for the client's or the
  /// atServer's limit), or on any other instance, the store is sent, then the
  /// wake-up as a separate notification whose failure is logged and
  /// swallowed.
  ///
  /// A recipient that runs no sync learns of the envelope from its wake-up
  /// alone. Once that arrives the recipient reads the atServer, and its
  /// periodic sweep reads it again until a read that started after the
  /// wake-up has read every envelope it listed (see [startListening]); a
  /// recipient below at_client 4.5.0 reads once per wake-up. A wake-up that
  /// is off, refused, cannot be built or is lost on the separate path never
  /// arrives; the warning logged here is then the only sign, and such a
  /// recipient finds the envelope only at its next read of the atServer for
  /// another reason, such as another envelope's wake-up, or at its next
  /// start, within [envelopeTtl].
  ///
  /// A future atServer enhancement will emit this notification itself on a
  /// put to an `__ssenv` key, at which point senders can leave it off.
  bool sendWakeUpNotification = true;

  final StreamController<ReceivedEnvelope> _receivedController =
      StreamController<ReceivedEnvelope>.broadcast();
  final StreamController<ReceivedSecret> _receivedSecretsController =
      StreamController<ReceivedSecret>.broadcast();
  Timer? _sweepTimer;
  _EnvelopeSyncListener? _syncListener;

  /// The service [_syncListener] was added to, held so it can be removed from
  /// the same one. `AtClient.syncService` throws once the client is stopped,
  /// and this runs during that teardown.
  SyncService? _listeningTo;
  StreamSubscription<AtNotification>? _wakeUpSubscription;

  /// The addresses [startListening] took, so a service that arrives later is
  /// attached for the same ones.
  Set<String>? _listeningFor;

  /// Envelope keys already emitted on [receivedEnvelopes], so a sweep that
  /// races a slow delete cannot emit a payload twice.
  final Set<String> _consumedEnvelopeKeys = {};

  /// How many wake-ups have arrived since this instance was created.
  int _wakeUps = 0;

  /// The most [_wakeUps] a read of the atServer has answered: the count when
  /// the latest read to finish cleanly started. Below [_wakeUps], a read is
  /// owed.
  int _wakeUpsAnswered = 0;

  bool get _remoteSweepOwed => _wakeUpsAnswered < _wakeUps;

  /// Optional app override for the `kind:'request'` answer decision. Null =
  /// the default policy (answer any requester that resolves to an authorized
  /// key package of the request's namespace).
  SecretRequestPolicy? answerSecretRequests;

  /// Decides whether the enrollment behind a request may be handed a
  /// per-enrollment (`__en.`-prefixed) secret.
  ///
  /// Null — the default — **fails closed**: per-enrollment secrets are never
  /// served on request. Namespace authorization, which is all the answer path
  /// otherwise checks, is the wrong bar for these — every enrollment approved
  /// for the namespace clears it.
  Future<bool> Function(String requesterEnrollmentId)?
      perEnrollmentSecretRequestGate;

  /// Files a secret that just arrived durably, before the envelope carrying
  /// it is deleted; a throw keeps the envelope, which is handled again at the
  /// next start.
  Future<void> Function(Secret secret)? fileReceivedSecret;

  /// Sends storing `value` under `key`, built as `put` with `options` builds
  /// it, and the notification `wakeUp` to the atServer as one request, the
  /// store first, whatever routing `options` names. Returns the atServer's
  /// answer to each, the store's first; the answer to a wake-up the atServer
  /// did not run is an error saying so. A wake-up that cannot be built is not
  /// sent, and its answer is an error saying why. Returns null, with nothing
  /// stored, when the client cannot send the two together. Throws when the
  /// batch's reply does not arrive or cannot be read, in which case the
  /// envelope may have been stored and its wake-up sent.
  ///
  /// Set by the client that owns this instance. While it is null, or when it
  /// returns null, [sendEnvelope] stores with `put` and sends the wake-up as a
  /// separate notification.
  @internal
  Future<List<Response>?> Function(AtKey key, String value,
      PutRequestOptions options, NotificationParams wakeUp)? storeWithWakeUp;

  /// Anti-storm floor: the same (requester, secret-name) is answered at most
  /// once per this interval. A burst of duplicate requests collapses to one
  /// share.
  Duration requestAnswerMinInterval = const Duration(seconds: 5);

  /// `'<requesterKpid>:<secretName>' → last answered at`. In-memory; the
  /// cap is best-effort anti-storm, not a security control.
  final Map<String, DateTime> _lastAnsweredRequest = {};

  /// How long a responder waits, uniformly at random within this window,
  /// before answering a pull request.
  ///
  /// Every authorised holder sees the same request and would otherwise answer
  /// at once; the wait spreads them out so that a holder can observe that
  /// another has already answered. [Duration.zero] answers immediately.
  Duration requestAnswerJitter = const Duration(seconds: 2);

  /// Source of the jitter, injectable so a test can make it deterministic.
  @visibleForTesting
  Random requestAnswerRandom = Random();

  /// The secrets this client holds: what it created via
  /// [SecretStore.putSecret], plus what other APKAM keypairs shared with it
  /// (received secrets are stored automatically, newest wins).
  ///
  /// One store — and at most one [SecretStore.persistence] — per APKAM
  /// keypair: all consumers of a shared instance (the app, SDK-internal users
  /// such as crypto providers) read and write the same store. Wire persistence
  /// once, when the instance is created (e.g. via
  /// `AtClientSecretSharing.forClient(persistence: ...)`); consumers must not
  /// re-assign it. A client's own start-up creates the instance with none,
  /// as [SecretStorePersistence] says.
  final SecretStore secretStore = SecretStore();

  /// Decrypted, verified payloads addressed to this client.
  /// Listen, then call [startListening].
  Stream<ReceivedEnvelope> get receivedEnvelopes => _receivedController.stream;

  /// Secrets shared with this client by other APKAM keypairs (already
  /// verified, decrypted, and stored in [secretStore]).
  /// Listen, then call [startListening].
  Stream<ReceivedSecret> get receivedSecrets =>
      _receivedSecretsController.stream;

  /// Encrypts [payload] to [to]'s key package and stores it for delivery,
  /// addressed through [appNamespace].
  ///
  /// Both this client's and the recipient's enrollments must be authorized
  /// for [appNamespace] — the atServer enforces this on write (here) and on
  /// read/sync (recipient side) respectively.
  ///
  /// [appNamespace] is lowercased, as every at-key namespace is, so the
  /// namespace the envelope signs is the one its key name carries.
  ///
  /// With [sendWakeUpNotification] on, the store and its wake-up are sent
  /// together; see there for what each outcome means.
  ///
  /// Throws [ArgumentError] for an empty [appNamespace] or a [sealInfoFor]
  /// component longer than 65535 bytes, [StateError] if [to] advertises no
  /// key with a mutually-supported algorithm, and the atServer's refusal to
  /// store the envelope. It also throws when the batch's reply does not arrive
  /// or cannot be read, in which case the envelope may have been stored and
  /// its wake-up sent.
  /// [inReplyTo] correlates this envelope with the request it answers, and is
  /// [EnvelopeAddressing.unsolicited] for a request or an unsolicited push.
  Future<void> sendEnvelope(
    KeyPackage to,
    String appNamespace,
    Map<String, dynamic> payload, {
    String inReplyTo = EnvelopeAddressing.unsolicited,
  }) async {
    if (appNamespace.isEmpty) {
      throw ArgumentError.value(appNamespace, 'appNamespace',
          'an envelope is delivered through its namespace, so it needs one');
    }
    final namespace = appNamespace.toLowerCase();
    // NOTE: read once — the seal binds these and the signed envelope states
    // them, so a rotation landing between two reads would make it unopenable.
    final fromKpid = kpid;
    final fromEnrollmentId = enrollmentId;
    final sealsTo = atClient.getPreferences()?.sealsToKeyAlgorithms ??
        SecretSharingAlgos.keyAlgos;
    final PackageKey? recipientKey = to.bestKeyFor(sealsTo);
    if (recipientKey == null) {
      throw StateError(
          'Key package ${to.enrollmentId}/${to.apkamId} advertises no key '
          'this client will seal to (it advertises '
          '${to.keys.map((k) => k.alg).toSet().join(', ')}; this client seals '
          'to ${sealsTo.join(', ')})');
    }

    // NOTE: candidates are narrowed to the chosen key's own KEM, so a suite
    // the recipient's key cannot decapsulate can never be picked.
    final AtKemAlgorithm? kem = SecretSharingAlgos.kemFor(recipientKey.alg);
    final String? suite =
        to.bestSuiteFor(SecretSharingAlgos.openableSuitesFor(recipientKey.alg));
    final int? version =
        suite == null ? null : SecretSharingAlgos.sealVersionFor(suite);
    if (kem == null || suite == null || version == null) {
      throw StateError('No mutually supported construction for key package '
          '${to.enrollmentId}/${to.apkamId}: it advertises a '
          '${recipientKey.alg} key opening ${to.suites}, and this client '
          'produces ${SecretSharingAlgos.suites}');
    }

    final String sealed = await pqSealToBase64(
      kem,
      base64Decode(recipientKey.pub),
      Uint8List.fromList(utf8.encode(jsonEncode(payload))),
      info: sealInfoFor(
        fromEnrollmentId: fromEnrollmentId,
        fromKpid: fromKpid,
        toKpid: recipientKey.kid,
        appNamespace: namespace,
      ),
      version: version,
    );

    final envelope = SecretEnvelope(
      fromKpid: fromKpid,
      fromEnrollmentId: fromEnrollmentId,
      toKpid: recipientKey.kid,
      appNamespace: namespace,
      suite: suite,
      kid: recipientKey.kid,
      sealed: sealed,
    );
    // pqSeal's AEAD authenticates the payload; the APKAM signature over the
    // whole envelope additionally authenticates the SENDER (receivers still
    // verify before decrypting).
    final String signedJson = await wrapAndSignAndJsonEncode(envelope.toJson(),
        type: EnvelopeType.secretEnvelope);

    final atKey = EnvelopeAddressing.envelopeKey(
      msgId: Uuid().v4(),
      inReplyTo: inReplyTo,
      recipientKpid: recipientKey.kid,
      appNamespace: namespace,
      sharedBy: atClient.getCurrentAtSign(),
      ttl: envelopeTtl,
    );
    // shouldEncrypt=false: the value is already end-to-end encrypted to the
    // recipient; self-key encryption would only obscure that the payload is
    // our own ciphertext. The value is raw JSON (never whole-value base64) so
    // that pre-fix readers' legacy decrypt fallback also returns it untouched.
    //
    // useRemoteAtServer=true: the wake-up is a direct remote call, so a
    // local-first put would let it outrun the envelope and spend a one-shot
    // wake-up on an atServer that does not hold the value yet.
    final putOptions = PutRequestOptions()
      ..shouldEncrypt = false
      ..useRemoteAtServer = true;
    final together = sendWakeUpNotification ? storeWithWakeUp : null;
    if (together == null ||
        !await _storedWithWakeUp(
            together, atKey, signedJson, putOptions, namespace)) {
      await atClient.put(atKey, signedJson, putRequestOptions: putOptions);
      if (sendWakeUpNotification) {
        await _sendWakeUp(atKey, namespace);
      }
    }
    logger.finer('Stored secret envelope $atKey for kpid ${recipientKey.kid}');
  }

  /// The wake-up for [envelopeKey]: a value-less notification to our own
  /// atSign, so every client's notification monitor receives it. The key name
  /// carries the recipient kpid and the `__ssenv` marker, so only the
  /// addressed APKAM keypair's [startListening] subscription reacts. It is
  /// never the secret itself, only a nudge for a sync-less recipient to
  /// remote-sweep.
  ///
  /// It is not namespace-aware: the name it carries is the stored envelope's
  /// exactly, whatever namespace this client's preference names.
  NotificationParams _wakeUpFor(AtKey envelopeKey, String appNamespace) {
    final String me = atClient.getCurrentAtSign()!;
    final wakeKey = AtKey()
      ..key = envelopeKey.key
      ..namespace = appNamespace
      ..sharedBy = me
      ..sharedWith = me
      ..metadata.isEncrypted = false
      ..metadata.namespaceAware = false
      ..metadata.ttl = envelopeTtl.inMilliseconds;
    return NotificationParams.forUpdate(wakeKey,
        notificationExpiry: envelopeTtl);
  }

  /// Sends the envelope's store and its wake-up together through [together],
  /// and returns false, with nothing stored, when it cannot.
  ///
  /// A refused store throws as a refused put does, whether or not the atServer
  /// then ran the wake-up; a wake-up that is refused or could not be built is
  /// logged once the store is answered, and the send succeeds. A batch reply
  /// that does not arrive or cannot be read throws too, in which case the
  /// envelope may have been stored and its wake-up sent.
  Future<bool> _storedWithWakeUp(
      Future<List<Response>?> Function(
              AtKey, String, PutRequestOptions, NotificationParams)
          together,
      AtKey envelopeKey,
      String signedJson,
      PutRequestOptions putOptions,
      String appNamespace) async {
    final List<Response>? answers;
    try {
      answers = await together(envelopeKey, signedJson, putOptions,
          _wakeUpFor(envelopeKey, appNamespace));
    } on AtException catch (e) {
      throw AtExceptionManager.createException(e);
    }
    if (answers == null) return false;
    if (answers.first.isError) {
      throw AtExceptionManager.createException(_refusalOf(answers.first));
    }
    if (answers.last.isError) {
      _logWakeUpFailure(envelopeKey, _describe(answers.last));
    }
    return true;
  }

  void _logWakeUpFailure(AtKey envelopeKey, String why) => logger.warning(
      'Wake-up notification for $envelopeKey failed (envelope is stored; '
      'sync clients are unaffected): $why');

  /// What the atServer refused a batch entry with.
  AtException _refusalOf(Response answer) => answer.errorCode == null
      ? AtException('${answer.errorMessage}')
      : AtExceptionUtils.get(
          answer.errorCode!, answer.errorMessage ?? answer.errorCode!);

  String _describeFailure(AtException failure) =>
      failure is AtNotifyErrorReplyException
          ? '${failure.errorCode} ${failure.message}'
          : failure.message;

  String _describe(Response answer) => answer.errorCode == null
      ? '${answer.errorMessage}'
      : '${answer.errorCode} ${answer.errorMessage}';

  /// Sends the wake-up for [envelopeKey] as a notification of its own, for a
  /// client whose store and notify cannot be batched. A failure here, whether
  /// `notify` reports it in its result or throws, is logged and swallowed: the
  /// envelope is already stored.
  Future<void> _sendWakeUp(AtKey envelopeKey, String appNamespace) async {
    try {
      final result = await atClient.notificationService.notify(
        _wakeUpFor(envelopeKey, appNamespace),
        waitForFinalDeliveryStatus: false,
        checkForFinalDeliveryStatus: false,
        encryptValue: false,
      );
      final failure = result.atClientException;
      if (failure != null) {
        _logWakeUpFailure(envelopeKey, _describeFailure(failure));
      }
    } catch (e) {
      if (e is StoppedException) rethrow;
      throwIfStopped();
      logSwallowed(
          logger,
          e,
          'Wake-up notification for $envelopeKey failed '
          '(envelope is stored; sync clients are unaffected): $e');
    }
  }

  /// Starts watching for envelopes addressed to this client: sweeps now, after
  /// every sync that delivers an envelope key, and every [sweepInterval]; and
  /// subscribes to wake-up notifications, doing a remote sweep on each.
  ///
  /// The initial and periodic sweeps read wherever [clientRunsSync] says
  /// envelopes arrive — the local store when sync is running, the atServer
  /// when it is not. Requires [register] to have completed.
  ///
  /// Before each periodic sweep, once every [sweepInterval], it calls
  /// [reloadApkamKeys], so a key its [loadApkamKeys] source gained or retired
  /// since is held within a minute and without a restart: for a client whose
  /// keys are its keyfile's, a key another process on that keyfile added or
  /// retired. That is so for a file or keychain keyfile, which each read reads
  /// again. `AtServerAtKeysIo` serves reads from the document it last read or
  /// wrote, so a client on it holds another writer's change only once it
  /// updates its keys itself or is started again.
  ///
  /// The sweeps that a sync or a wake-up starts reload nothing, so a burst of
  /// them costs no read of the keyfile, which on a pass-phrase keyfile is a
  /// key derivation each. A periodic sweep that arrives while any reload is
  /// still running sweeps with the keys held.
  ///
  /// A wake-up also marks a read of the atServer as owed. While one is owed,
  /// the periodic sweep reads the atServer whatever [clientRunsSync] says, so
  /// a wake-up whose own read fails is retried within a [sweepInterval]. The
  /// mark clears once a read of the atServer that started after the latest
  /// wake-up has read every envelope it listed, and each one's signer's
  /// `_apsk`; an envelope it refuses or cannot open, whose handler fails, or
  /// that is gone by the time it is read does not keep the read owed. A read
  /// that cannot succeed, as for an enrollment the atServer has revoked, is
  /// retried and logged every [sweepInterval] while listening. The mark
  /// survives [stopListening]; the sweep a later [startListening] runs at
  /// once still reads where [clientRunsSync] says. With no wake-up received,
  /// a client that leaves [clientRunsSync] true sweeps only its local store.
  ///
  /// What this does not cover: a wake-up that never arrives (see
  /// [sendWakeUpNotification]), and a client whose monitor is not running.
  /// An envelope stored for it then waits for sync, a read of the atServer by
  /// some other route, or the next start.
  ///
  /// Throws [StoppedException] after [stop].
  Future<void> startListening() async {
    throwIfStopped();
    if (_sweepTimer != null) {
      return;
    }
    if (!_listenAtHeldAddresses()) return;
    // Awaited, not routed through _sweepInBackground: a start-up sweep that
    // fails belongs to the caller, not to a log line.
    await sweepOnce(fromRemote: !clientRunsSync);
  }

  /// Sets up the sync listener, the wake-up subscription and the periodic
  /// sweep at every address this client holds, sweeping nothing; false, and
  /// nothing set up, when it holds none.
  bool _listenAtHeldAddresses() {
    // Every address this client holds, not just the active one: a sender that
    // read the key package before a rotation addresses the superseded key.
    final Set<String> addresses = heldKpids;
    if (addresses.isEmpty) {
      logger.finer('Not listening for envelopes: this client holds no key '
          'package, so nothing can be addressed to it');
      return false;
    }
    final List<String> markers = [
      for (final held in addresses) EnvelopeAddressing.fragmentFor(held)
    ];

    _syncListener = _EnvelopeSyncListener(markers, () {
      _sweepInBackground();
    });
    _listeningFor = addresses;
    attachToServices();
    final bool sweepRemote = !clientRunsSync;
    _sweepTimer = Timer.periodic(
        sweepInterval,
        (_) => _sweepInBackground(
            fromRemote: sweepRemote || _remoteSweepOwed, reload: true));
    return true;
  }

  bool _stopped = false;
  final Completer<void> _stopping = Completer<void>();

  /// Stops for good, when the client does: listening ends, a [waitForSecret]
  /// still waiting fails with [StoppedException], and a sweep in flight ends
  /// at its next envelope.
  void stop() {
    if (_stopped) return;
    _stopped = true;
    stopListening();
    _stopping.complete();
  }

  /// Throws [StoppedException] once [stop] has run.
  @internal
  void throwIfStopped() {
    if (_stopped) {
      throw StoppedException('secret sharing for '
          '${atClient.getCurrentAtSign()} has stopped');
    }
  }

  /// Reloads the held keys and, when listening and they give other addresses
  /// than it listens at, listens at those instead. It sweeps nothing: what
  /// arrived for a newly held address is read by the next sweep.
  @override
  Future<void> reloadApkamKeys() async {
    await super.reloadApkamKeys();
    final listening = _listeningFor;
    if (listening == null ||
        const SetEquality<String>().equals(listening, heldKpids)) {
      return;
    }
    stopListening();
    _listenAtHeldAddresses();
  }

  /// Stops watching. The [receivedEnvelopes] stream stays open; a later
  /// [startListening] resumes.
  void stopListening() {
    _sweepTimer?.cancel();
    _sweepTimer = null;
    if (_syncListener != null) {
      _listeningTo?.removeProgressListener(_syncListener!);
      _listeningTo = null;
      _syncListener = null;
    }
    unawaited(_wakeUpSubscription?.cancel());
    _wakeUpSubscription = null;
    _listeningFor = null;
  }

  /// Unhooks the running listener from the services it is attached to, so the
  /// next [attachToServices] hooks it onto the client's current ones.
  void detachFromServices() {
    final listener = _syncListener;
    if (listener != null) _listeningTo?.removeProgressListener(listener);
    _listeningTo = null;
    unawaited(_wakeUpSubscription?.cancel());
    _wakeUpSubscription = null;
  }

  /// Hooks the running listener onto whichever of the client's sync and
  /// notification services are set, once each, so a service set after
  /// [startListening] is attached too; a no-op before it and after
  /// [stopListening].
  void attachToServices() {
    final listener = _syncListener;
    final addresses = _listeningFor;
    if (listener == null || addresses == null) return;
    // Best effort, because this runs inside the client's service setters and a
    // client must come up whether or not its envelope listener did.
    if (_listeningTo == null) {
      try {
        final sync = _serviceIfSet(() => atClient.syncService);
        if (sync != null) {
          _listeningTo = sync;
          sync.addProgressListener(listener);
        }
      } catch (e) {
        logSwallowed(
            logger,
            e,
            'Could not attach the envelope listener to sync for '
            '${atClient.getCurrentAtSign()}; envelopes delivered by sync will '
            'wait for the next periodic sweep: $e');
      }
    }
    if (_wakeUpSubscription == null) {
      try {
        final notifications = _serviceIfSet(() => atClient.notificationService);
        if (notifications != null) {
          // A wake-up notification only nudges us; the envelope itself is
          // fetched from the atServer (a sync-less client has no local copy),
          // so the sweep it triggers reads remote.
          _wakeUpSubscription = notifications
              .subscribe(
                  regex: EnvelopeAddressing.regexForAny(addresses),
                  shouldDecrypt: false)
              .listen((_) {
            _wakeUps++;
            _sweepInBackground(fromRemote: true);
          });
        }
      } catch (e) {
        logSwallowed(
            logger,
            e,
            'Could not subscribe to envelope wake-ups for '
            '${atClient.getCurrentAtSign()}; envelopes will wait for sync or '
            'the next periodic sweep: $e');
      }
    }
  }

  /// A service getter throws [StateError] until the manager sets it, and
  /// [StoppedException] once a client stopped before then; both read as
  /// absent here.
  T? _serviceIfSet<T>(T Function() read) {
    try {
      return read();
    } on StateError {
      return null;
    } on StoppedException {
      return null;
    }
  }

  /// [sweepOnce] for the three callers that cannot await it — the sync-progress
  /// listener, the wake-up subscription and the periodic timer.
  ///
  /// With [reload], which only the periodic timer sets, it first calls
  /// [reloadApkamKeys], so a key another process added or retired is held, at
  /// that status, from this sweep on. Keys that have not changed cost one call
  /// of [loadApkamKeys], for a client on its keyfile one read of it, and are
  /// not loaded again. A sweep started while any reload is still running
  /// skips its own reload and sweeps with the keys held. The sweeps that a
  /// sync or a wake-up starts never reload: they fire for envelopes at
  /// addresses already held, so a reload there could only catch a retirement,
  /// which the periodic sweep catches within a minute.
  ///
  /// ⚠️ A sweep opens with a `getAtKeys` over the wire, so it throws on a
  /// transient network failure and on every trigger of a **revoked**
  /// enrollment for as long as the client runs. Bare `unawaited` would turn
  /// that into an unhandled async error in whichever zone the trigger fired
  /// in, which can take the isolate down, so failures are logged at `warning`
  /// and swallowed; what the sweep did not read waits for the next one (see
  /// [startListening] for which store that reads). A failure to load the
  /// keys again is logged at `warning` the first time, and at `finer` while
  /// it keeps failing, and the sweep goes on with the keys held.
  void _sweepInBackground({bool fromRemote = false, bool reload = false}) {
    unawaited(_holdThenSweep(fromRemote, reload));
  }

  bool _reloadFailing = false;

  Future<void> _holdThenSweep(bool fromRemote, bool reload) async {
    if (reload && !reloadInFlight) await _reloadForSweep();
    try {
      await sweepOnce(fromRemote: fromRemote);
    } catch (e) {
      if (e is StoppedException) return;
      logger.warning(
          'Background envelope sweep failed for ${atClient.getCurrentAtSign()}'
          '$_enrollmentSuffix reading the '
          '${fromRemote ? 'atServer' : 'local store'}: $e');
    }
  }

  Future<void> _reloadForSweep() async {
    try {
      await reloadApkamKeys();
      _reloadFailing = false;
    } catch (e) {
      final message = 'Could not load the keys of '
          '${atClient.getCurrentAtSign()}$_enrollmentSuffix again, to hold a '
          'key another process added or retired; this sweep reads with the '
          'keys it holds, and this is not logged again at warning until a '
          'load succeeds: $e';
      if (_reloadFailing) {
        logger.finer(message);
      } else {
        logger.warning(message);
      }
      _reloadFailing = true;
    }
  }

  String get _enrollmentSuffix => atClient.enrollmentId == null
      ? ''
      : ' (enrollment ${atClient.enrollmentId})';

  /// Scans for envelopes addressed to this client; verifies, decrypts, emits
  /// and deletes each, except one in a namespace this client's enrollment may
  /// only read, which stays until its ttl. Returns how many envelopes were
  /// consumed. Safe to call concurrently with the periodic sweep, a
  /// sync-triggered sweep, and a wake-up sweep — each envelope key is claimed
  /// synchronously before any await, so the same payload is never emitted
  /// twice.
  ///
  /// An envelope another sweep is still handling is waited for rather than
  /// skipped, so whatever it files is filed by the time this returns. When
  /// that sweep ends because the client stopped, this throws the same
  /// [StoppedException].
  ///
  /// [fromRemote] reads (and deletes) against the atServer rather than the
  /// local store; the wake-up path uses it so a sync-less client — which has
  /// no synced local copy — can still receive envelopes.
  Future<int> sweepOnce({bool fromRemote = false}) async {
    throwIfStopped();
    final int wakeUpsAtStart = _wakeUps;
    final List<AtKey> envelopeKeys = await atClient.getAtKeys(
        regex: EnvelopeAddressing.sweepRegexForAny(heldKpids),
        useRemoteAtServer: fromRemote);
    int consumed = 0;
    bool leftForRetry = false;
    for (final envelopeKey in envelopeKeys) {
      if (_stopped) {
        logger.warning('Stopped sweeping envelopes for '
            '${atClient.getCurrentAtSign()}: the client stopped, so the rest '
            'wait for the next start');
        break;
      }
      final keyString = envelopeKey.toString();
      // Claim the key synchronously: Set.add is false if a concurrent sweep
      // already claimed it. This closes the check-then-consume window — the
      // claim is released again (below) if the envelope turns out not to be
      // processable, so a later sweep can retry it.
      if (!_consumedEnvelopeKeys.add(keyString)) {
        if (await _handling[keyString] == _Swept.leftForRetry) {
          leftForRetry = true;
        }
        continue;
      }
      final handled = _sweepOne(envelopeKey, keyString, fromRemote);
      _handling[keyString] = handled;
      try {
        final outcome = await handled;
        if (outcome == _Swept.consumed) consumed++;
        if (outcome == _Swept.leftForRetry) leftForRetry = true;
      } finally {
        _handling.remove(keyString)?.ignore();
      }
    }
    if (fromRemote && !leftForRetry && wakeUpsAtStart > _wakeUpsAnswered) {
      _wakeUpsAnswered = wakeUpsAtStart;
    }
    return consumed;
  }

  /// The envelopes a sweep has claimed and is still handling, by key, with
  /// what became of each.
  final Map<String, Future<_Swept>> _handling = {};

  /// Handles one claimed envelope for [sweepOnce].
  Future<_Swept> _sweepOne(
      AtKey envelopeKey, String keyString, bool fromRemote) async {
    final ReceivedEnvelope? received;
    try {
      received = await _consume(envelopeKey, fromRemote: fromRemote);
    } catch (e) {
      // Never delete on failure; release the claim so the next sweep retries.
      // Nothing has been emitted yet, so a retry repeats nothing.
      _consumedEnvelopeKeys.remove(keyString);
      if (e is StoppedException) rethrow;
      throwIfStopped();
      logger.warning('Could not read envelope $envelopeKey or its signer\'s '
          '_apsk; it is left for a later sweep: $e');
      return _Swept.leftForRetry;
    }
    if (received == null) {
      // Not (or not yet) processable by this client; leave it for a
      // sibling/upgraded client or for ttl expiry.
      _consumedEnvelopeKeys.remove(keyString);
      return _Swept.skipped;
    }
    _receivedController.add(received);
    try {
      await _handleSecretPayload(received); // no-op unless kind=='secret'
      await _handleRequestPayload(received); // no-op unless kind=='request'
    } catch (e) {
      // NOTE: the envelope has been EMITTED — releasing the claim here would
      // hand it to the next sweep for a second emission. The claim and the
      // envelope are both kept; a fresh process retries the whole thing.
      if (e is StoppedException) rethrow;
      throwIfStopped();
      logger.warning('Envelope $envelopeKey was received but its payload '
          'handler failed; it is kept for a retry at the next start: $e');
      return _Swept.skipped;
    }
    if (!await _mayDelete(envelopeKey)) {
      logger.finer('Kept consumed envelope $envelopeKey: this enrollment may '
          'not delete in its namespace, so it stays until its ttl');
      return _Swept.consumed;
    }
    try {
      await atClient.delete(envelopeKey,
          deleteRequestOptions: DeleteRequestOptions()
            ..useRemoteAtServer = fromRemote);
    } catch (e) {
      if (e is StoppedException) rethrow;
      throwIfStopped();
      logSwallowed(
          logger, e, 'Failed to delete consumed envelope $envelopeKey: $e');
    }
    return _Swept.consumed;
  }

  /// Whether this client's enrollment may delete [envelopeKey]: false when
  /// its grants give no write access to the key's namespace, true when they
  /// do or cannot be read.
  Future<bool> _mayDelete(AtKey envelopeKey) async {
    final Map<String, String> grants;
    try {
      grants = (await atClient.ownGrants()).namespaces;
    } on StoppedException {
      rethrow;
    } on AtException {
      return true;
    }
    final namespace = envelopeKey.namespace;
    return mayWriteIn(grants,
        namespace == null ? envelopeKey.key : '${envelopeKey.key}.$namespace');
  }

  /// Verifies and decrypts one envelope. Returns null (after logging) for
  /// envelopes this client cannot or should not process, and for one gone
  /// since it was listed; throws only when the envelope or its signer's
  /// `_apsk` could not be read. [fromRemote] fetches from the atServer rather
  /// than the local store (see [sweepOnce]).
  Future<ReceivedEnvelope?> _consume(AtKey envelopeKey,
      {bool fromRemote = false}) async {
    final AtValue av;
    try {
      av = await atClient.get(envelopeKey,
          getRequestOptions: GetRequestOptions()
            ..useRemoteAtServer = fromRemote);
    } on AtKeyNotFoundException {
      logger.finer('Envelope $envelopeKey was gone when read; skipping');
      return null;
    }
    final SignedEnvelope signedEnvelope;
    try {
      signedEnvelope =
          SignedEnvelope.fromJson(jsonDecode(av.value as String) as Map);
    } catch (e) {
      logger.warning('Envelope $envelopeKey is not a signed envelope; '
          'skipping: $e');
      return null;
    }
    // Verify FIRST: the sealed envelope's AEAD authenticates the payload
    // bytes, but only the APKAM signature authenticates WHO sent it.
    try {
      await verifyEnvelopeSignatureOrRefuse(this, signedEnvelope,
          signerAtSign: atClient.getCurrentAtSign()!,
          expecting: EnvelopeType.secretEnvelope);
    } on AtSigningVerificationException catch (e) {
      logger.warning('Envelope $envelopeKey failed signature verification; '
          'skipping: $e');
      return null;
    }
    try {
      return await _open(envelopeKey, signedEnvelope);
    } catch (e) {
      // NOTE: _open must never read the atServer: its failures are refusals.
      logger.warning('Envelope $envelopeKey could not be opened; '
          'skipping: $e');
      return null;
    }
  }

  /// [_consume]'s steps after the signature verifies, none of which reads
  /// anything but [signedEnvelope] and the keys this client holds.
  Future<ReceivedEnvelope?> _open(
      AtKey envelopeKey, SignedEnvelope signedEnvelope) async {
    final envelope = SecretEnvelope.fromJson(signedEnvelope.payload);

    if (!heldKpids.contains(envelope.toKpid)) {
      logger.warning('Envelope $envelopeKey is addressed to '
          '${quotedClaim(envelope.toKpid)}, not to any key this client holds; '
          'skipping');
      return null;
    }
    final signerClaim = signedEnvelope.signerEnrollmentId;
    if (signerClaim != envelope.fromEnrollmentId) {
      logger.warning('Envelope $envelopeKey: signer enrollment '
          '$signerClaim does not match claimed sender '
          'enrollment ${quotedClaim(envelope.fromEnrollmentId)}; skipping');
      return null;
    }
    final addressedThrough = EnvelopeAddressing.appNamespaceOf(envelopeKey);
    if (envelope.appNamespace != addressedThrough) {
      logger.warning('Envelope $envelopeKey sits in '
          '${quotedClaim(addressedThrough)} but its '
          'sender signed it for ${quotedClaim(envelope.appNamespace)}; '
          'skipping');
      return null;
    }
    if (!isAtKeyNamespace(envelope.appNamespace)) {
      logger.warning('Envelope $envelopeKey names '
          '${quotedClaim(envelope.appNamespace)}, which is not a namespace an '
          'atKey can carry; skipping');
      return null;
    }
    // Resolving the KEM doubles as the support check: a suite with no KEM
    // cannot be opened.
    final AtKemAlgorithm? kem = SecretSharingAlgos.kemForSuite(envelope.suite);
    if (kem == null) {
      logger.warning('Envelope $envelopeKey uses unsupported sealing suite '
          '${envelope.suite}; skipping');
      return null;
    }
    // Not necessarily the key this client currently advertises: a sender that
    // read the key package before a rotation sealed to the superseded key,
    // which is retained precisely so this still opens.
    final held = encKeyFor(envelope.kid);
    if (held == null) {
      logger.warning('Envelope $envelopeKey was encrypted to key '
          '${envelope.kid} which this client does not hold; skipping');
      return null;
    }

    final Uint8List info;
    try {
      info = sealInfoOf(envelope);
    } on ArgumentError catch (e) {
      logger.warning('Envelope $envelopeKey names a field too long to bind '
          'into its seal ($e); skipping');
      return null;
    }

    // NOTE: the KEM instance must match the suite the envelope names — a
    // hybrid envelope decapsulated with ML-KEM fails indistinguishably from a
    // tampered one. Every PqOpenException here is deterministic, so a failed
    // envelope is left to expire by ttl rather than blocking sweeps.
    final Uint8List plaintext;
    try {
      plaintext = await pqOpenFromBase64(
        kem,
        held.secretKey,
        envelope.sealed,
        info: info,
      );
    } on PqOpenException catch (e) {
      logger.warning('Envelope $envelopeKey failed to open ($e); skipping');
      return null;
    }

    return ReceivedEnvelope(
      fromKpid: envelope.fromKpid,
      fromEnrollmentId: envelope.fromEnrollmentId,
      appNamespace: envelope.appNamespace,
      payload: jsonDecode(utf8.decode(plaintext)) as Map<String, dynamic>,
    );
  }

  /// Payload `kind` marker for envelopes that carry a [Secret].
  ///
  /// `kind` values `secret`, `request` and `response` are reserved for this
  /// library (`request`/`response` drive the secret pull flow). Apps embedding
  /// their own payloads via [sendEnvelope] should use other `kind` values;
  /// unknown kinds are delivered on [receivedEnvelopes] and otherwise ignored.
  static const String secretPayloadKind = 'secret';

  /// Payload `kind` for a pull request: `{kind:'request', want:[name…]}` or
  /// `{kind:'request', namePrefix:'__rk.'}`. The answer is delivered as an
  /// ordinary `secret` envelope (no separate `response` kind is needed — a
  /// shared secret already converges via [SecretStore.putIfNewer] and
  /// resolves any racing [waitForSecret]).
  static const String secretRequestKind = 'request';

  /// Whether [member] is this client, so a broadcast skips itself.
  ///
  /// Identity is the **enrollment**, not the kpid: a kpid is the reader's
  /// choice of addressing token, so two builds can disagree about the same
  /// package's kpid and an instance whose enrollment changed under it holds a
  /// stale one. A client with no enrollment matches nothing.
  bool _isSelf(NamespaceMember member, String selfEnrollmentId) =>
      member.enrollmentId == selfEnrollmentId;

  /// Broadcasts a pull request for held secrets to every key package
  /// registered for [namespace] (minus this client). Holders that pass the
  /// answer policy reply by sharing the matching secrets; the caller typically
  /// then [waitForSecret]s. Filter the request by exact [names] and/or a
  /// [namePrefix] (e.g. `__rk.` for epoch keys). [excludeEnrollmentIds] drops
  /// revoked enrollments. Returns the number of key packages the request was
  /// sent to.
  Future<int> requestSecretsFromNamespace(
    String namespace, {
    List<String>? names,
    String? namePrefix,
    Set<String> excludeEnrollmentIds = const {},
  }) async {
    final members = await directory.listForNamespace(namespace,
        excludeEnrollmentIds: excludeEnrollmentIds);
    final String selfId = enrollmentId;
    // ONE id for the whole fan-out: it is what lets a second holder see that a
    // first has already answered THIS request rather than other traffic at the
    // same address.
    final String requestId = Uuid().v4().replaceAll('-', '').substring(0, 16);
    int sent = 0;
    for (final member in members) {
      final to = member.keyPackage;
      if (to != null && to.kpid != null && !_isSelf(member, selfId)) {
        // Per member: sendEnvelope throws StateError when a member advertises
        // no mutually supported algorithm, and the design is N holders
        // precisely so that some can be unreachable.
        try {
          await sendEnvelope(
              to,
              namespace,
              {
                'kind': secretRequestKind,
                'requestId': requestId,
                if (names != null) 'want': names,
                if (namePrefix != null) 'namePrefix': namePrefix,
              },
              // The request answers nothing; its own id travels in the sealed
              // payload, where a holder can trust it.
              inReplyTo: EnvelopeAddressing.unsolicited);
          sent++;
        } catch (e) {
          if (e is StoppedException) rethrow;
          throwIfStopped();
          // Warning, not finer: a request that never went out is
          // indistinguishable from one nobody answered.
          logger.warning('Could not request secrets from enrollment '
              '${member.enrollmentId} (kpid ${to.kpid}) in $namespace: $e. '
              'The remaining members are still being asked.');
        }
      }
    }
    return sent;
  }

  /// Requests a single named secret from the holders in [namespace], then
  /// resolves when it arrives ([waitForSecret]).
  Future<Secret> requestSecret(
    String namespace,
    String name, {
    Duration timeout = const Duration(seconds: 30),
    Set<String> excludeEnrollmentIds = const {},
  }) async {
    await requestSecretsFromNamespace(namespace,
        names: [name], excludeEnrollmentIds: excludeEnrollmentIds);
    return waitForSecret(namespace, name, timeout: timeout);
  }

  /// Answers an inbound `kind:'request'`: resolves + authorizes the requester
  /// (the sender's kpid must be a key package authorized for the request's
  /// namespace — defence in depth over the server's own delivery gate),
  /// consults [answerSecretRequests], then shares each requested secret this
  /// client holds, sealing the reply straight back to the requester's kpid.
  /// Never answers its own request, and rate-caps per (requester, name) via
  /// [requestAnswerMinInterval].
  Future<void> _handleRequestPayload(ReceivedEnvelope received) async {
    if (received.payload['kind'] != secretRequestKind) {
      return;
    }
    if (received.fromKpid == kpid) {
      return; // never answer our own request
    }
    // Resolve the requester's key package by its kpid within the namespace;
    // appearing here also enforces authorization (the verb only returns
    // enrollments approved for the namespace).
    KeyPackage? requester;
    for (final member
        in await directory.listForNamespace(received.appNamespace)) {
      if (member.enrollmentId != received.fromEnrollmentId) {
        continue;
      }
      final kp = member.keyPackage;
      if (kp != null && kp.kpid == received.fromKpid) {
        requester = kp;
      }
      if (requester != null) break;
    }
    if (requester == null) {
      logger.info('Ignoring request from kpid ${received.fromKpid}: not an '
          'authorized key package of ${received.appNamespace}');
      return;
    }
    final policy = answerSecretRequests;
    if (policy != null && !(await policy(received, requester))) {
      // Warning, and it names both sides: a holder that declines is the only
      // party that knows it did, and the requester cannot tell that from
      // nobody holding the secret or from the envelope never arriving.
      logger.warning('Declining to answer the secret request from kpid '
          '${quotedClaim(received.fromKpid)} (enrollment '
          '${quotedClaim(received.fromEnrollmentId)}) in '
          '${received.appNamespace}: the answer policy refused it. The '
          'requester will see no reply.');
      return;
    }

    if (requestAnswerJitter > Duration.zero) {
      final jitter = Completer<void>();
      final timer = Timer(
          Duration(
              microseconds: requestAnswerRandom
                  .nextInt(requestAnswerJitter.inMicroseconds)),
          jitter.complete);
      await Future.any([jitter.future, _stopping.future]);
      timer.cancel();
    }
    if (_stopped) {
      logger.warning('Not answering the secret request from kpid '
          '${received.fromKpid} in ${received.appNamespace}: the client '
          'stopped');
      return;
    }

    // Read from the SEALED payload, never from the key name: the name is
    // written by the sender and nothing authenticates it.
    final Object? carried = received.payload['requestId'];
    // NOTE: only an id-shaped requestId goes into a regex or a key name.
    final String? requestId =
        carried is String && isIdShaped(carried) ? carried : null;
    if (requestId == null) {
      // Fail open: answering costs a duplicate the requester merges away,
      // while standing down costs it the secret with no error either side.
      logger.info('Answering kpid ${received.fromKpid} in '
          '${received.appNamespace} without checking whether another holder '
          'already did: the request carries no id-shaped requestId to '
          'correlate on');
    }
    final suppressedBy = requestId == null
        ? const <String>{}
        : await _envelopesSuggestingAnAnswer(
            requestId, received.fromKpid, received.appNamespace);
    if (suppressedBy.isNotEmpty) {
      // Warning, and it names the record it matched: this drops an answer
      // inside a dispatch loop, and a match is not by itself evidence that
      // anybody answered.
      logger.warning('Not answering request $requestId from kpid '
          '${quotedClaim(received.fromKpid)} (enrollment '
          '${quotedClaim(received.fromEnrollmentId)}) in '
          '${received.appNamespace}: ${suppressedBy.length} envelope(s) '
          'already answer it. Matched: ${suppressedBy.join(", ")}');
      return;
    }

    final want = (received.payload['want'] as List?)?.cast<String>().toSet();
    final namePrefix = received.payload['namePrefix'] as String?;
    final now = DateTime.now();
    // Resolved at most once per inbound request, not per matching secret —
    // it costs a round trip to the enrollment record.
    bool? requesterMayTakePerEnrollment;
    for (final secret in _candidatesFor(received, want, namePrefix)) {
      if (want != null && !want.contains(secret.name)) {
        continue;
      }
      if (isPerEnrollmentSecretName(secret.name)) {
        final gate = perEnrollmentSecretRequestGate;
        requesterMayTakePerEnrollment ??=
            gate != null && await gate(received.fromEnrollmentId);
        if (!requesterMayTakePerEnrollment) {
          // Warning, not finer: a refused serve must be attributable, or it
          // presents as the holder never having answered.
          logger.warning('Not serving ${secret.name} to enrollment '
              '${quotedClaim(received.fromEnrollmentId)} (kpid '
              '${quotedClaim(received.fromKpid)}): '
              'per-enrollment secrets are served only to fully privileged '
              'enrollments${gate == null ? ', and no privilege resolver is '
                  'wired on this sharing instance' : ''}');
          continue;
        }
      }
      final rateKey = '${received.fromKpid}:${secret.name}';
      final last = _lastAnsweredRequest[rateKey];
      if (last != null && now.difference(last) < requestAnswerMinInterval) {
        continue;
      }
      _lastAnsweredRequest[rateKey] = now;
      await shareSecretWith(requester, secret,
          inReplyTo: requestId ?? EnvelopeAddressing.unsolicited);
    }
  }

  /// The store entries an inbound request may be answered from.
  ///
  /// Namespace-scoped, except for **explicitly named per-enrollment
  /// secrets**: those are addressed to an enrollment and carry no namespace of
  /// their own, so they match across namespaces. Named secrets only — a prefix
  /// or bare request still cannot sweep another namespace's material, and
  /// widening the search does not widen who is served.
  Iterable<Secret> _candidatesFor(
      ReceivedEnvelope received, Set<String>? want, String? namePrefix) {
    final scoped = secretStore.listSecrets(
        namespace: received.appNamespace, namePrefix: namePrefix);
    final crossNamespaceNames =
        want?.where(isPerEnrollmentSecretName).toSet() ?? const <String>{};
    if (crossNamespaceNames.isEmpty) return scoped;

    final seen = scoped.map((s) => (s.namespace, s.name)).toSet();
    return [
      ...scoped,
      ...secretStore.listSecrets().where((s) =>
          crossNamespaceNames.contains(s.name) &&
          !seen.contains((s.namespace, s.name))),
    ];
  }

  /// Envelope keys currently addressed to [kpid] in [appNamespace], read from
  /// the atServer, where [sendEnvelope] writes them.
  Future<Set<String>> _answerKeysFor(
      String requestId, String kpid, String appNamespace) async {
    try {
      final keys = await atClient.getAtKeys(
          regex: EnvelopeAddressing.answerSweepRegexFor(
              requestId, kpid, appNamespace),
          useRemoteAtServer: true);
      return keys.map((k) => k.toString()).toSet();
    } on StoppedException {
      rethrow;
    } catch (e) {
      // Fail open: a duplicate the requester merges away costs less than
      // withholding the secret entirely.
      logger.info('Could not check whether request $requestId to kpid $kpid '
          'was already answered, so answering: $e');
      return const {};
    }
  }

  /// The envelope keys already answering [requestId] for [kpid] in
  /// [appNamespace] — returned rather than a bool so a caller can name them.
  ///
  /// Coarse by design: it cannot see *what* was answered, which does not
  /// matter because a responder answers every matching secret in one pass.
  /// ⚠️ Over-suppressing is **not** a retry — nothing re-asks, so a holder
  /// that stands down here on a record that is not an answer costs the
  /// requester the secret outright, and silently.
  Future<Set<String>> _envelopesSuggestingAnAnswer(
          String requestId, String kpid, String appNamespace) async =>
      _answerKeysFor(requestId, kpid, appNamespace);

  /// Returns the secret `(namespace, name)` as soon as this client holds
  /// it: immediately from [secretStore] when already present, otherwise the
  /// first matching arrival on [receivedSecrets] — subscription is set up
  /// *before* the store check, so an arrival between the two cannot be
  /// missed. [startListening] must be active for arrivals to be observed.
  ///
  /// Throws [TimeoutException] when [timeout] elapses first, and
  /// [StoppedException] when [stop] lands first. Intended for decrypt-style
  /// paths that race key distribution (e.g. a crypto provider waiting for an
  /// epoch key another client is sharing).
  Future<Secret> waitForSecret(
    String namespace,
    String name, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    throwIfStopped();
    final completer = Completer<Secret>();
    // NOTE: a wait that returns the secret already held never listens to
    // [completer], so a stop after it must not complete it with an error that
    // nothing handles.
    completer.future.ignore();
    final subscription = receivedSecrets.listen((received) {
      if (received.secret.namespace == namespace &&
          received.secret.name == name &&
          !completer.isCompleted) {
        completer.complete(received.secret);
      }
    });
    final timer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(TimeoutException(
            'no holder conveyed $namespace:$name within $timeout', timeout));
      }
    });
    unawaited(_stopping.future.then((_) {
      if (!completer.isCompleted) {
        completer.completeError(StoppedException('stopped waiting for '
            '$namespace:$name: secret sharing for '
            '${atClient.getCurrentAtSign()} has stopped'));
      }
    }));
    try {
      final existing = secretStore.getSecret(namespace, name);
      if (existing != null) {
        return existing;
      }
      return await completer.future;
    } finally {
      timer.cancel();
      await subscription.cancel();
    }
  }

  /// If [received] carries a secret, stores it in [secretStore]
  /// (newest wins), files it through [fileReceivedSecret] and emits it on
  /// [receivedSecrets].
  Future<void> _handleSecretPayload(ReceivedEnvelope received) async {
    if (received.payload['kind'] != secretPayloadKind) {
      return;
    }
    final Secret secret;
    try {
      secret = Secret.fromJson({
        ...received.payload,
        // NOTE: the namespace the sender signed, never one the payload names.
        'namespace': received.appNamespace,
      });
    } on FormatException catch (e) {
      logger.warning('Discarding malformed secret payload from '
          'kpid ${quotedClaim(received.fromKpid)} (enrollment '
          '${quotedClaim(received.fromEnrollmentId)}): $e');
      return;
    }
    final stored = await secretStore.putIfNewer(secret);
    if (!stored && !_isTheSecretHeld(secret)) {
      logger.info('Ignoring secret ${secret.namespace}:${secret.name} from '
          'kpid ${received.fromKpid}: already hold a newer one');
      return;
    }
    // NOTE: emitted before the filing. The store holds the secret by now, so
    // anything waiting on it is owed it whether or not the filing works - and
    // a filing that throws is retried, so the wait would otherwise never end.
    _receivedSecretsController.add(ReceivedSecret(
      secret: secret,
      fromKpid: received.fromKpid,
      fromEnrollmentId: received.fromEnrollmentId,
    ));
    // NOTE: before the sweep deletes the envelope, so the envelope is the copy
    // that survives a filing that fails or a stop that lands first. The retry
    // that envelope buys reaches this line because the guard above lets the
    // secret this client already holds through.
    await fileReceivedSecret?.call(secret);
  }

  /// Whether [secret] is the one [secretStore] already holds, rather than a
  /// stale copy of it that a newer one has replaced.
  bool _isTheSecretHeld(Secret secret) {
    final held = secretStore.getSecret(secret.namespace, secret.name);
    return held != null &&
        held.value == secret.value &&
        held.version == secret.version;
  }

  /// Shares one secret with one key package.
  ///
  /// [inReplyTo] decides whether other holders stand down for this share; pass
  /// [EnvelopeAddressing.unsolicited] for a push nobody asked for.
  Future<void> shareSecretWith(KeyPackage to, Secret secret,
          {required String inReplyTo}) =>
      sendEnvelope(
          to,
          secret.namespace,
          {
            'kind': secretPayloadKind,
            'name': secret.name,
            'value': secret.value,
            if (secret.version != null) 'version': secret.version,
            'createdAt': secret.createdAt.toIso8601String(),
          },
          inReplyTo: inReplyTo);

  /// Shares every secret in [secretStore] with [to], filtered — when
  /// [approvedNamespaces] is given — to secrets whose namespace that
  /// enrollment is authorized for ([SecretStore.namespaceAuthorizes]).
  ///
  /// The filter is a courtesy, not the enforcement: even without it the
  /// atServer would refuse to deliver an envelope to an enrollment that
  /// lacks the namespace. With it, the material never leaves this client.
  ///
  /// [senderMayWrite] says which namespaces this client may write an envelope
  /// into; a secret held in any other is skipped, with a warning naming the
  /// namespace, and null skips none. A write the atServer refuses anyway is
  /// logged and skipped, so one namespace cannot stop the rest reaching [to].
  ///
  /// [excludeEnrollmentIds] is a revocation guard: if [to] belongs to an
  /// excluded enrollment, nothing is shared (returns 0).
  ///
  /// Returns the number of secrets shared.
  Future<int> shareAllSecretsWith(
    KeyPackage to, {
    Map<String, dynamic>? approvedNamespaces,
    bool Function(String namespace)? senderMayWrite,
    Set<String>? excludeEnrollmentIds,
  }) async {
    if (excludeEnrollmentIds?.contains(to.enrollmentId) ?? false) {
      return 0;
    }
    int shared = 0;
    final unwritable = <String>{};
    for (final secret in secretStore.listSecrets()) {
      if (isPerEnrollmentSecretName(secret.name)) {
        continue;
      }
      if (approvedNamespaces != null &&
          !SecretStore.namespaceAuthorizes(
              approvedNamespaces, secret.namespace)) {
        continue;
      }
      if (senderMayWrite != null && !senderMayWrite(secret.namespace)) {
        unwritable.add(secret.namespace);
        continue;
      }
      try {
        await shareSecretWith(to, secret,
            inReplyTo: EnvelopeAddressing.unsolicited);
        shared++;
      } on Exception catch (e) {
        if (e is StoppedException) rethrow;
        throwIfStopped();
        logger.warning('Could not share "${secret.name}" in '
            '${secret.namespace} with enrollment ${to.enrollmentId}: $e. The '
            'remaining secrets are still being shared.');
      }
    }
    if (unwritable.isNotEmpty) {
      logger.warning('Not sharing the secrets held in '
          '${unwritable.join(', ')} with enrollment ${to.enrollmentId}: this '
          'client may not write there');
    }
    return shared;
  }

  /// Prefix marking a secret addressed to **one** enrollment.
  ///
  /// Distinct from the general `__` reserved space, which
  /// [SecretStore.putIfNewer] accepts precisely so that system secrets flow
  /// between a client's enrollments. Material addressed to a single enrollment
  /// — its own `apkamSymmetricKey`, the signing root's private key — must not.
  static const String perEnrollmentSecretPrefix = '__en.';

  /// Whether [name] is addressed to one enrollment, and so must never be
  /// forwarded on.
  ///
  /// A received secret is stored like any other, so without this the next
  /// enrollment [shareAllSecretsWith] reaches would be handed the previous
  /// one's key material, whatever the namespace says.
  static bool isPerEnrollmentSecretName(String name) =>
      name.startsWith(perEnrollmentSecretPrefix);

  /// Pushes one [secret] to every key package registered for its namespace
  /// (minus this client). This is the mint/rotation push: it enumerates the
  /// namespace's members via the directory, seals once per key package, and
  /// puts the kpid-addressed envelope. [excludeEnrollmentIds] drops revoked
  /// enrollments. Returns the number of key packages it was pushed to.
  Future<int> pushSecretToNamespaceMembers(
    Secret secret, {
    Set<String> excludeEnrollmentIds = const {},
  }) async {
    final members = await directory.listForNamespace(secret.namespace,
        excludeEnrollmentIds: excludeEnrollmentIds);
    final String selfId = enrollmentId;
    int pushed = 0;
    for (final member in members) {
      // NOTE: an enrollment with no key package, `primary` or a legacy one, is
      // skipped silently; one whose package was refused is named.
      if (member.keyPackageStatus == KeyPackageStatus.rejected) {
        logger.warning('Not pushing "${secret.name}" to enrollment '
            '${member.enrollmentId} in ${secret.namespace}: its key package '
            'did not verify, so nothing can be sealed to it');
        continue;
      }
      final to = member.keyPackage;
      if (to != null && to.kpid != null && !_isSelf(member, selfId)) {
        // Per member: one peer this client cannot seal to must not stop the
        // broadcast reaching the others.
        try {
          await shareSecretWith(to, secret,
              inReplyTo: EnvelopeAddressing.unsolicited);
          pushed++;
        } catch (e) {
          if (e is StoppedException) rethrow;
          throwIfStopped();
          logger.warning('Could not push "${secret.name}" to enrollment '
              '${member.enrollmentId} (kpid ${to.kpid}) in '
              '${secret.namespace}: $e. The remaining members are still '
              'being pushed to.');
        }
      }
    }
    return pushed;
  }

  /// For use by an enrollment approver, after approving [enrollmentId] with
  /// [approvedNamespaces] (both available from the enrollment request): shares
  /// with each of the newly-approved enrollment's key packages every held
  /// secret the enrollment's namespaces authorize.
  ///
  /// No polling: the key package is in the enrollment record from
  /// enrollment-request time, so it is discoverable as soon as the enrollment
  /// is approved. Key packages are per-APKAM, not per-namespace, so any
  /// approved namespace yields them. Returns the total number of secrets
  /// shared.
  Future<int> shareAllSecretsWithEnrollment(
    String enrollmentId,
    Map<String, dynamic> approvedNamespaces, {
    Set<String>? excludeEnrollmentIds,
  }) async {
    if (excludeEnrollmentIds?.contains(enrollmentId) ?? false) {
      return 0;
    }
    final byKpid = <String, KeyPackage>{};
    for (final ns in approvedNamespaces.keys) {
      if (ns == '*') continue; // a wildcard isn't a queryable namespace
      for (final member in await directory.listForNamespace(ns)) {
        if (member.enrollmentId != enrollmentId) continue;
        final kp = member.keyPackage;
        if (kp != null) {
          final id = kp.kpid;
          if (id != null) byKpid[id] = kp;
        }
      }
      if (byKpid.isNotEmpty) break;
    }
    if (byKpid.isEmpty) {
      logger.warning('No discoverable key package for enrollment $enrollmentId '
          'in ${approvedNamespaces.keys}; no secrets shared');
      return 0;
    }
    int shared = 0;
    for (final kp in byKpid.values) {
      shared += await shareAllSecretsWith(kp,
          approvedNamespaces: approvedNamespaces,
          excludeEnrollmentIds: excludeEnrollmentIds);
    }
    return shared;
  }
}

/// What a sweep did with one envelope it claimed.
enum _Swept {
  consumed,

  /// Not processed, and reading it again cannot change that: it was refused,
  /// cannot be opened here or was gone when read, or its handler failed after
  /// it was emitted.
  skipped,

  /// Not processed because it, or its signer's `_apsk`, could not be read,
  /// which a later read may not meet.
  leftForRetry,
}

class _EnvelopeSyncListener extends SyncProgressListener {
  /// One `.<kpid>.__ssenv.` fragment per address this client answers at.
  final List<String> markers;
  final void Function() onEnvelopeSynced;

  _EnvelopeSyncListener(this.markers, this.onEnvelopeSynced);

  @override
  void onSyncProgressEvent(SyncProgress syncProgress) {
    final keyInfoList = syncProgress.keyInfoList;
    if (keyInfoList == null) {
      return;
    }
    final delivered = keyInfoList.any((keyInfo) =>
        keyInfo.syncDirection == SyncDirection.remoteToLocal &&
        markers.any(keyInfo.key.contains));
    if (delivered) {
      onEnvelopeSynced();
    }
  }
}
