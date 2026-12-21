import 'dart:async';

import 'package:at_auth/at_auth.dart'
    show AtKeys, AtKeysIo, WrittenAtKeysIo, publicKeyKidOfBase64;
import 'package:at_client/src/enroll/at_sign_credential.dart';
import 'package:at_client/src/client/at_client_spec.dart' show AtClient;
import 'package:at_client/src/client/at_reachability.dart'
    show PqStartupEnd, PqStartupReport, RetrofitOutcome;
import 'package:at_client/src/crypto/crypto.dart' show CryptoConfig;
import 'package:at_client/src/crypto/nskey/conveyed_key_collection.dart'
    show collectConveyedKeyMaterial;
import 'package:at_client/src/crypto/nskey/nskey_private_filing.dart'
    show NskeyPrivateFiling;
import 'package:at_client/src/crypto/nskey/nskey_seeding.dart'
    show NskeySeeding;
import 'package:at_client/src/crypto/nskey/pq_signing_chain.dart'
    show PqSigningChain;
import 'package:at_client/src/crypto/nskey/pq_signing_root.dart'
    show PqSigningRoot;
import 'package:at_client/src/crypto/nskey/start_up_seeding.dart';
import 'package:at_client/src/enroll/authorised_namespaces.dart'
    show authorisedNamespacesIn;
import 'package:at_client/src/crypto/nskey/published_nskey_key_ring.dart'
    show PublishedNskeyKeyRing, requestAndFileNskeyPrivate;
import 'package:at_client/src/enroll/privilege_resolver.dart';
import 'package:at_client/src/util/swallowed_error.dart';
import 'package:at_client/src/secret_sharing/at_client_secret_sharing.dart'
    show AtClientSecretSharing;
import 'package:at_client/src/secret_sharing/key_package_minting.dart'
    show KeyPackageMinting;
import 'package:at_client/src/signing/own_linked_kids.dart'
    show ownLinkedKidsOf;
import 'package:at_client/src/signing/envelope_signature.dart'
    show ApkamSigningKeys;
import 'package:at_client/src/signing/signing_key_minting.dart'
    show SigningKeyMinting;
import 'package:at_commons/at_commons.dart' show StoppedException;
import 'package:at_commons/atsign.dart' show AtsignString;
import 'package:at_utils/at_logger.dart' show AtSignLogger;
import 'package:meta/meta.dart' show visibleForTesting;

/// Gates for the PQ startup's steps — **every** step, not only the ones that
/// write to the atServer.
///
/// Every default is on; [PqStartupGates.inert] turns the whole startup off, so
/// the client makes no wire write, takes no subscription and changes no
/// keyfile.
class PqStartupGates {
  /// Every gate is on unless this call names it false.
  const PqStartupGates({
    this.hydrateHeldSecrets = true,
    this.collectConveyedKeys = true,
    this.startEnvelopeListener = true,
    this.mintInUseSigningKeys = true,
    this.refreshOwnLinks = true,
    this.reconcileKeyPackage = true,
    this.seedNamespaceKeys = true,
    this.requestRootPrivate = true,
    this.requestMissingPrivates = true,
    this.anchorOwnKeys = true,
    this.sweepUnanchoredEnrollments = true,
    this.reconcileEnrollmentSnapshot = true,
    this.askOnReadMiss = true,
  });

  /// Every gate off: the startup runs, every step returns at once, and
  /// `startupComplete` completes having done nothing.
  const PqStartupGates.inert()
      : hydrateHeldSecrets = false,
        collectConveyedKeys = false,
        startEnvelopeListener = false,
        mintInUseSigningKeys = false,
        refreshOwnLinks = false,
        reconcileKeyPackage = false,
        seedNamespaceKeys = false,
        requestRootPrivate = false,
        requestMissingPrivates = false,
        anchorOwnKeys = false,
        sweepUnanchoredEnrollments = false,
        reconcileEnrollmentSnapshot = false,
        askOnReadMiss = false;

  /// Read-precondition: primes the in-memory store this client answers other
  /// enrollments' pulls from, and may write a reconciled signing-root private.
  final bool hydrateHeldSecrets;

  /// Read-precondition: files the key material conveyed to this enrollment
  /// into the keyfile. Also the route by which `_apsk` gets published, via
  /// `KeyPackageRegistration.register()`.
  final bool collectConveyedKeys;

  /// Active: the periodic sweep timer, the sync progress listener and the
  /// notification subscription that let envelopes arrive after start.
  final bool startEnvelopeListener;

  /// Active: brings this enrollment's signing keys into line with
  /// `AtClientPreference.dataSigningKeyAlgorithms` — minting, advertising and
  /// filing one for every algorithm the set names and the enrollment does not
  /// hold, and retiring every one it holds that the set no longer names.
  /// Inert while that set is empty.
  final bool mintInUseSigningKeys;

  /// Read-precondition: reads which of this enrollment's keys have a link,
  /// so content is signed with those. Off, it signs with every key it
  /// holds.
  final bool refreshOwnLinks;

  /// Active: adds to this enrollment's advertised key package what
  /// `AtClientPreference.keyEstablishmentAlgorithms` names — filing and
  /// advertising an encapsulation keypair for every algorithm the list names
  /// and the keyfile holds no active key for, the client's own where it holds
  /// one. It retires nothing, so a key whose algorithm the list omits stays
  /// active and advertised. Inert once the keyfile holds what the list names
  /// and the published package matches it.
  final bool reconcileKeyPackage;

  /// Active: mints and publishes this atSign's namespace keys. ANDed with
  /// `AtClientPreference.seedNamespaceKeys`, which is the knob an app sets.
  final bool seedNamespaceKeys;

  /// Active: broadcasts an ask for the signing-root private.
  final bool requestRootPrivate;

  /// Active: broadcasts asks for nskey privates this enrollment lacks.
  final bool requestMissingPrivates;

  /// Active: links this enrollment's keys through `enroll:link`, minting the
  /// signing root first when this enrollment is fully privileged and the
  /// atSign publishes none.
  final bool anchorOwnKeys;

  /// Active: a holder of the signing root's private key root-links every key
  /// on the atSign's other approved enrollments that lacks a sound root link.
  final bool sweepUnanchoredEnrollments;

  /// Records the atServer's record of this enrollment's grants on the
  /// keyfile, when it records none.
  final bool reconcileEnrollmentSnapshot;

  /// Active: the read path's self-heal — a miss on an own generation reads
  /// the own advertisement, fetches this enrollment's conveyance records and
  /// broadcasts a pull. Off, a miss makes no call to the atServer.
  final bool askOnReadMiss;

  /// The gates that are off, in declaration order, or `every step` when none
  /// are — so a difference between two sets reads as the steps it changes.
  @override
  String toString() {
    final off = [
      for (final gate in _named.entries)
        if (!gate.value) gate.key
    ];
    return off.isEmpty ? 'every step' : 'every step but ${off.join(', ')}';
  }

  /// NOTE: by value, because only `const` instances are canonicalized — a
  /// caller writing `PqStartupGates()` without `const` would otherwise differ
  /// from the default over a difference that does not exist.
  @override
  bool operator ==(Object other) {
    if (other is! PqStartupGates) return false;
    final mine = _named.values.toList();
    final theirs = other._named.values.toList();
    for (var i = 0; i < mine.length; i++) {
      if (mine[i] != theirs[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_named.values);

  Map<String, bool> get _named => {
        'hydrateHeldSecrets': hydrateHeldSecrets,
        'collectConveyedKeys': collectConveyedKeys,
        'startEnvelopeListener': startEnvelopeListener,
        'mintInUseSigningKeys': mintInUseSigningKeys,
        'refreshOwnLinks': refreshOwnLinks,
        'reconcileKeyPackage': reconcileKeyPackage,
        'seedNamespaceKeys': seedNamespaceKeys,
        'requestRootPrivate': requestRootPrivate,
        'requestMissingPrivates': requestMissingPrivates,
        'anchorOwnKeys': anchorOwnKeys,
        'sweepUnanchoredEnrollments': sweepUnanchoredEnrollments,
        'reconcileEnrollmentSnapshot': reconcileEnrollmentSnapshot,
        'askOnReadMiss': askOnReadMiss,
      };
}

/// One PQ startup per client — the single owner of the nskey key ring,
/// private filing, secret sharing and signing-root instances that the
/// startup steps and the client's crypto config share.
///
/// The steps run in the fixed order [stepNamesInOrder] reports, each failing
/// independently: a failure is logged rather than thrown, and whatever a step
/// missed is retried at the next start.
///
/// [startupComplete] and [startupReport] complete together when start-up
/// ends; the client's init fires [startup] unawaited and must never await it.
class PqClientBootstrap {
  /// Builds the instances the startup steps share; [gates] decides which of
  /// those steps [startup] then runs, and [retrofit] is what the client's
  /// retrofit did, carried into [startupReport].
  PqClientBootstrap(
    this._atClient, {
    required AtKeysIo? keysIo,
    required EnrollmentPrivilegeResolver privilege,
    required Future<int> Function() sweepUnanchoredEnrollments,
    PqStartupGates gates = const PqStartupGates(),
    this.createsSigningRoot = true,
    RetrofitOutcome? retrofit,
  })  : _keysIo = keysIo,
        _privilege = privilege,
        _sweepUnanchored = sweepUnanchoredEnrollments,
        _gates = gates,
        _retrofit = retrofit,
        _reportedAtSign = _atClient.getCurrentAtSign()!,
        _reportedEnrollmentId = _atClient.enrollmentId {
    _logger = AtSignLogger('PqClientBootstrap ($_reportedAtSign'
        '${_reportedEnrollmentId == null ? '' : ', $_reportedEnrollmentId'})');
    filing = keysIo == null
        ? null
        : NskeyPrivateFiling.checkedAgainst(() => ring,
            keysIo: keysIo, atSign: _atSign);
    sharing = AtClientSecretSharing.forClient(_atClient)
      ..clientStartupComplete = startupComplete;
    // NOTE: wired in the constructor rather than in a startup step, because a
    // request can arrive as soon as the client listens. Left null, the gate
    // fails closed.
    sharing.perEnrollmentSecretRequestGate = (requesterEnrollmentId) =>
        _privilege.isEnrollmentFullyPrivileged(requesterEnrollmentId);
    ring = PublishedNskeyKeyRing(
      _atClient,
      privateFiling: filing,
      ownChanges: () => _atClient.dataEvents,
      // NOTE: the read-miss hook must file what it receives, not merely ask.
      // An answer left in the in-memory secret store is not filed again until
      // the next start, so a hook that only broadcast would heal the client
      // one start late.
      requestConveyance: keysIo == null
          ? null
          : (namespace, secretName) => requestAndFileNskeyPrivate(
              sharing, filing, namespace, secretName,
              logger: _logger),
      askOnReadMiss: gates.askOnReadMiss,
    );
    seeding = NskeySeeding(
      atClient: _atClient,
      ring: ring,
      privateFiling: filing,
      sharing: sharing,
      // NOTE: resolved per call, not captured here — an application assigns
      // `preference.crypto` after the client is constructed.
      rotationPolicy: (ns) =>
          CryptoConfig.forClient(_atClient).nskeyRotationPolicy(ns),
    );
    root = PqSigningRoot(_atClient, keysIo: keysIo);
    // NOTE: every sweep deletes the envelopes it handles, not only the one at
    // start, so the key material they carry is filed as each arrives.
    sharing.fileReceivedSecret = (secret) async {
      await filing?.fileArrived(secret);
      await root.fileArrived(_atSign, secret);
    };
    chain = PqSigningChain(_atClient);
    minting = SigningKeyMinting(_atClient);
    keyPackageMinting = KeyPackageMinting(_atClient, holder: sharing);
  }

  final AtClient _atClient;
  final AtKeysIo? _keysIo;
  final EnrollmentPrivilegeResolver _privilege;
  final Future<int> Function() _sweepUnanchored;
  final PqStartupGates _gates;
  final RetrofitOutcome? _retrofit;
  final String _reportedAtSign;
  final String? _reportedEnrollmentId;

  /// How long [startupReport] waits on the keyfile for the signing keys
  /// before it reports them as not read.
  static const Duration keyfileReadBound = Duration(seconds: 5);

  /// [keyfileReadBound], overridable so a test need not wait it out.
  @visibleForTesting
  Duration keyfileReadBoundForReport = keyfileReadBound;

  @visibleForTesting
  PqStartupGates get gates => _gates;

  /// Whether the startup may mint or publish the atSign's signing root: false
  /// for a client the posture floor raised from a posture that configures no
  /// post-quantum providers, which never creates a root it was not configured
  /// to.
  final bool createsSigningRoot;
  late final AtSignLogger _logger;

  /// The one key ring this client's crypto config and startup steps share.
  late final PublishedNskeyKeyRing ring;

  /// The one durable-filing instance behind [ring] and [seeding], or null
  /// when the client has no `AtKeysIo`.
  late final NskeyPrivateFiling? filing;

  /// The client's shared secret-sharing composition
  /// ([AtClientSecretSharing.forClient]).
  late final AtClientSecretSharing sharing;

  /// Minting, conveyance and the pull half of the self-heal invariant,
  /// all against [ring] and [filing].
  late final NskeySeeding seeding;

  /// This client's view of the atSign's signing root.
  late final PqSigningRoot root;

  /// This client's view of the approval chain.
  late final PqSigningChain chain;

  /// Gives this enrollment its own signing keys, per the in-use set.
  late final SigningKeyMinting minting;

  /// Keeps this enrollment's advertised key package in line with the
  /// configured key-establishment algorithms.
  late final KeyPackageMinting keyPackageMinting;

  String get _atSign => _atClient.getCurrentAtSign()!;

  final Completer<void> _startupComplete = Completer<void>();
  final Completer<PqStartupReport> _startupReport =
      Completer<PqStartupReport>();
  bool _started = false;

  /// Awaited immediately before the mint step, so a test can hold a start
  /// there. Null in production.
  @visibleForTesting
  Future<void> Function()? holdBeforeMint;

  /// Completes when the last startup step has run. Steps fail
  /// independently and are logged, so this never completes with an error —
  /// it answers "has the startup finished?", not "did every step work?".
  Future<void> get startupComplete => _startupComplete.future;

  /// What start-up did, taken once as it ended; completes in the same turn as
  /// [startupComplete], and never with an error.
  Future<PqStartupReport> get startupReport => _startupReport.future;

  bool _stopped = false;

  /// What a write that finds no namespace key waits on while this startup is
  /// still to seed one.
  final StartUpSeeding startUpSeeding = StartUpSeeding();

  /// Halts the startup at the next step boundary. A step already running
  /// finishes — steps are atomic — but no further step starts, so a
  /// stopped client stops publishing. Idempotent; [startupComplete] still
  /// completes.
  void stop() {
    _stopped = true;
    // NOTE: without this a stopped client keeps a periodic timer, a sync
    // listener, a notification subscription and every secret wait alive.
    sharing.stop();
    startUpSeeding.stop();
    ring.startUpAsked();
  }

  /// Whether the `seedNamespaceKeys` step will seed anything.
  bool get _seedsNamespaceKeys =>
      _gates.seedNamespaceKeys &&
      _keysIo != null &&
      _atClient.getPreferences()?.seedNamespaceKeys == true;

  /// Runs the ordered steps. Fired unawaited by the client's init;
  /// idempotent — a second call returns [startupComplete] without
  /// re-running anything.
  Future<void> startup() async {
    if (_started) return startupComplete;
    _started = true;
    var end = PqStartupEnd.finished;
    Object? failure;
    try {
      try {
        if (_asksForMissingPrivates) ring.startUpWillAsk();

        // NOTE: assigned here rather than in the constructor, because an
        // application names its crypto configuration after the client is
        // built.
        final ckManager = CryptoConfig.forClient(_atClient).ckManager;
        ckManager?.rotateOwnNamespaceKeyIfAsked = (namespace) => seeding
            .rotateIfPolicyAsks(_atClient.getCurrentAtSign()!, namespace);
        if (_seedsNamespaceKeys) {
          ckManager?.startUpSeeding = startUpSeeding;
          // NOTE: a client on the primary enrollment (`*:rw`) seeds exactly
          // its own namespace, known now; another enrollment's come from the
          // grants its keyfile recorded, and the step's grant read refines
          // them.
          final enrollmentId = _atClient.enrollmentId;
          if (isAtSignCredential(enrollmentId)) {
            startUpSeeding.seeding(authorisedNamespacesIn(null,
                ownNamespace: seeding.ownNamespace));
          } else {
            startUpSeeding.announcing();
            await _announceRecordedGrants(enrollmentId!);
          }
        }
      } catch (e, st) {
        if (_causedByStop(e)) {
          end = PqStartupEnd.stopped;
          _warnAbandoned([for (final step in _steps) step.name]);
          return;
        }
        end = PqStartupEnd.failed;
        failure = e;
        if (e is Error) {
          _logger.severe('PQ startup for $_reportedAtSign failed before its '
              'first step with an error, which names a defect; none of its '
              'steps ran: $e\n$st');
          rethrow;
        }
        _logger.warning('PQ startup for $_reportedAtSign failed before its '
            'first step, so none of its steps ran; the next start runs them: '
            '$e');
        return;
      }

      final steps = _steps;
      for (var i = 0; i < steps.length; i++) {
        if (_stopped) {
          end = PqStartupEnd.stopped;
          _warnAbandoned(steps.sublist(i).map((step) => step.name).toList());
          break;
        }
        try {
          await steps[i].run();
        } catch (e) {
          // NOTE: a step lets through only what a stop caused, so this is the
          // one place a stopped startup is reported.
          if (!_causedByStop(e)) {
            end = PqStartupEnd.failed;
            failure = e;
            rethrow;
          }
          end = PqStartupEnd.stopped;
          _warnAbandoned(steps.sublist(i).map((step) => step.name).toList());
          break;
        }
      }
    } finally {
      PqStartupReport? report;
      try {
        startUpSeeding.finish();
        ring.startUpAsked();
        report = await _report(end, failure);
      } finally {
        report ??= _composeReport(end, failure, held: null, linked: null);
        _startupComplete.complete();
        _startupReport.complete(report);
      }
    }
  }

  /// The report of a start-up that ended as [end], having thrown [failure],
  /// reading the signing keys from the keyfile unless start-up was asked
  /// nothing. Never throws.
  Future<PqStartupReport> _report(PqStartupEnd end, Object? failure) async {
    if (_gates == const PqStartupGates.inert()) {
      return _composeReport(end, failure, held: null, linked: null);
    }
    List<ApkamSigningKeys>? held;
    bool? linked;
    try {
      final read =
          await sharing.heldSigningKeys.timeout(keyfileReadBoundForReport);
      held = read;
      final linkedKids = ownLinkedKidsOf(_atClient);
      if (linkedKids != null &&
          read.isNotEmpty &&
          !isAtSignCredential(_reportedEnrollmentId)) {
        linked = read.every(
            (key) => linkedKids.contains(publicKeyKidOfBase64(key.publicKey)));
      }
    } catch (e) {
      held = null;
      linked = null;
      logSwallowed(
          _logger,
          e,
          'Could not read which signing keys $_reportedAtSign holds, or which '
          'have a link, for its PQ startup report: $e');
    }
    return _composeReport(end, failure, held: held, linked: linked);
  }

  /// [error]'s text, or its type when its `toString` itself throws.
  static String _textOf(Object error) {
    try {
      return '$error';
    } catch (_) {
      return Error.safeToString(error);
    }
  }

  /// The report of a start-up that ended as [end], having thrown [failure],
  /// with [held] and [linked] as read; does no I/O.
  PqStartupReport _composeReport(PqStartupEnd end, Object? failure,
          {required List<ApkamSigningKeys>? held, required bool? linked}) =>
      PqStartupReport(
        atSign: _reportedAtSign,
        enrollmentId: _reportedEnrollmentId,
        end: end == PqStartupEnd.finished &&
                _gates == const PqStartupGates.inert()
            ? PqStartupEnd.nothingAsked
            : end,
        error: failure == null ? null : _textOf(failure),
        retrofit: _retrofit,
        ownKeysLinked: linked,
        signingKeyAlgorithms:
            held == null ? null : [for (final key in held) key.algorithm],
      );

  /// Whether [error] is what a stop did to a step: a [StoppedException], or
  /// any other exception once this startup is stopped. An [Error] still names
  /// a defect, stop or no stop.
  bool _causedByStop(Object error) =>
      error is StoppedException || (_stopped && error is Exception);

  /// Says what a stopped startup did not do, at **warning**.
  ///
  /// `warning` rather than `info` because the only symptom surfaces at the far
  /// end, where a peer reports this atSign as having no published key — so
  /// silence here attributes the failure to the wrong party.
  void _warnAbandoned(List<String> skipped) {
    final seedingSkipped = skipped.contains('seedNamespaceKeys') &&
        _atClient.getPreferences()?.seedNamespaceKeys == true;
    _logger.warning(
        'PQ startup for $_atSign was stopped with ${skipped.length} of '
        '${_steps.length} steps still to run, so these did not happen: '
        '${skipped.join(', ')}. A later start runs them again, but a process '
        'that exits this quickly may not have a later start that lives any '
        'longer.'
        '${seedingSkipped ? ' In particular seedNamespaceKeys did not run, so '
            'this atSign may have no published namespace key — it can still '
            'send, and no peer can seal to it.' : ''}');
  }

  /// Tells [startUpSeeding] what start-up seeds under the grants this
  /// enrollment's keyfile recorded, before the seeding step reads them from
  /// the atServer; nothing when the keyfile recorded none or cannot be read.
  Future<void> _announceRecordedGrants(String enrollmentId) async {
    Map<String, String>? recorded;
    try {
      final keys = await _keysIo!.read(_atSign);
      recorded = keys.enrollmentInfo(enrollmentId)?.namespaces;
    } catch (e) {
      _logger.finer('Could not read the grants recorded for enrollment '
          '$enrollmentId; start-up says what it seeds once it reads them '
          'from the atServer: $e');
    } finally {
      startUpSeeding
          .announced(recorded == null ? null : seeding.seededUnder(recorded));
    }
  }

  /// The ordered startup steps, each with the name [stepNamesInOrder] reports.
  List<({String name, Future<void> Function() run})> get _steps => [
        (name: 'hydrateHeldSecrets', run: _hydrateHeldSecrets),
        (name: 'collectConveyedKeys', run: _collectConveyedKeys),
        (name: 'startEnvelopeListener', run: _startEnvelopeListener),
        (name: 'mintInUseSigningKeys', run: _mintInUseSigningKeys),
        (name: 'reconcileKeyPackage', run: _reconcileKeyPackage),
        (name: 'seedNamespaceKeys', run: _seedNamespaceKeys),
        (name: 'requestRootPrivate', run: _requestRootPrivate),
        (name: 'requestMissingPrivates', run: _requestMissingPrivates),
        (name: 'anchorOwnKeys', run: _anchorOwnKeys),
        (name: 'sweepUnanchoredEnrollments', run: _sweepUnanchoredEnrollments),
        (
          name: 'reconcileEnrollmentSnapshot',
          run: _reconcileEnrollmentSnapshot
        ),
      ];

  /// Primes the in-memory secret store with the key material this client
  /// holds durably, so it can **answer** other enrollments' pull requests.
  ///
  /// Must run before anything sweeps: a sweep consumes and deletes the
  /// requests it finds and answers them from this store, so a holder that
  /// hydrates afterwards destroys exactly the requests it was supposed to
  /// serve.
  Future<void> _hydrateHeldSecrets() async {
    if (!_gates.hydrateHeldSecrets) return;
    final keysIo = _keysIo;
    if (keysIo == null) return;
    // NOTE: before anything asks whether this client holds the root, whether
    // or not it has a namespace or may mint.
    var reconciled = true;
    try {
      await root.reconcileHeldPrivate(_atSign);
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      reconciled = false;
      _logger.warning('Could not reconcile the signing root private $_atSign '
          'holds against the record: the keyfile could not be updated, so no '
          'root private is offered to other enrollments this start; the next '
          'start retries: $e, $st');
    }
    try {
      await seeding.hydrateStoreFromFiling(sharing);

      // NOTE: the signing root is atSign-level and has no namespace of its
      // own, so it is offered under the client's namespace, which is where
      // requesters ask.
      final askIn = _atClient.getPreferences()?.namespace;
      if (askIn == null || askIn.isEmpty) return;
      if (!reconciled) return;
      if (await root.privateHalf(_atSign) == null) return;

      if (!await _privilege.isFullyPrivileged()) return;
      await root.hydrateStore(sharing, askIn);
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      _logger.warning('Could not prime the key material $_atSign holds for '
          'answering other enrollments; their pulls go unanswered until the '
          'next start retries: $e, $st');
    }
  }

  /// Keeps sweeping for envelopes addressed to this client, rather than the
  /// single sweep [_collectConveyedKeys] does at start.
  ///
  /// ⚠️ With no listener running, a client's only sweep is the one-shot at its
  /// own start, so another enrollment's request for a secret arriving
  /// afterwards is never seen and never answered.
  ///
  /// Stopped by [stop], which the client's teardown calls.
  Future<void> _startEnvelopeListener() async {
    if (!_gates.startEnvelopeListener) return;
    try {
      await sharing.startListening();
    } catch (e) {
      if (_causedByStop(e)) rethrow;
      logSwallowed(
          _logger,
          e,
          'Could not start the envelope listener for $_atSign; '
          'this client will not answer other enrollments\' secret requests '
          'and will not pick up envelopes that arrive later: $e');
    }
  }

  /// Files the key material conveyed to this enrollment — the only route by
  /// which a conveyed nskey private reaches the keyfile.
  Future<void> _collectConveyedKeys() async {
    if (!_gates.collectConveyedKeys) return;
    final keysIo = _keysIo;
    if (keysIo == null) return;
    try {
      // NOTE: `ring:` so the sweep files through this client's one filing
      // rather than building a second, whose events nothing can hear.
      await collectConveyedKeyMaterial(_atClient, keysIo, ring: ring);
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      logSwallowed(
          _logger,
          e,
          'Collecting conveyed key material failed for $_atSign; '
          'this enrollment holds only what it already had, and the next '
          'start retries: $e, $st');
    }
  }

  /// Mints, advertises and files a signing key for every algorithm the in-use
  /// set names and this enrollment does not hold, and retires every one it
  /// holds that the set no longer names.
  ///
  /// Then records which of this enrollment's keys have a link, so content
  /// signed from here on is signed with those, whether or not this start
  /// mints, unless [PqStartupGates.refreshOwnLinks] is off.
  ///
  /// Runs before every step that **publishes** — the namespace-key seeding and
  /// the linking of this enrollment's keys — so a key minted on this start is
  /// already advertised by the time one of those signs with it, and a key
  /// retired on this start signs nothing more. Not before everything that
  /// signs: the sweep steps run first and reply with whatever the keyfile
  /// already holds.
  Future<void> _mintInUseSigningKeys() async {
    try {
      await holdBeforeMint?.call();
      if (_gates.mintInUseSigningKeys) await minting.reconcileSigningKeys();
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      _logger.warning('Minting this enrollment\'s own signing keys failed for '
          '$_atSign; it keeps signing with the key it already advertises, and '
          'the next start retries: $e, $st');
    }
    if (!_gates.refreshOwnLinks) return;
    try {
      await chain.refreshOwnLinks();
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      _logger.warning('Could not read which keys of $_atSign\'s enrollment '
          'have a link, so it signs content with every key it holds until '
          'they are read: $e, $st');
    }
  }

  /// Adds to this enrollment's advertised key package what
  /// `AtClientPreference.keyEstablishmentAlgorithms` names and it lacks.
  ///
  /// Runs **after** the signing keys and before anything that publishes,
  /// because the key package is signed by whatever key `_apsk` advertises:
  /// running it first would sign the package with a key this start is about to
  /// retire, and a peer refusing the package refuses to seal to this
  /// enrollment at all.
  Future<void> _reconcileKeyPackage() async {
    if (!_gates.reconcileKeyPackage) return;
    try {
      await keyPackageMinting.reconcileKeyPackage();
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      _logger.warning('Reconciling the advertised key package failed for '
          '$_atSign; it goes on answering at the key it already advertises, '
          'and the next start retries: $e, $st');
    }
  }

  /// Mints and publishes namespace keys for this client's authorised
  /// namespaces, per `AtClientPreference.seedNamespaceKeys`.
  ///
  /// **A client with no key source seeds nothing, whatever the posture asks
  /// for.** There would be nowhere to file the private, so the generation
  /// would be published with its private held in memory and nowhere else:
  /// peers seal to the advertised key and every value they seal becomes
  /// unreadable the moment this process ends.
  ///
  /// However it ends, it releases every write waiting on [startUpSeeding].
  Future<void> _seedNamespaceKeys() async {
    try {
      if (!_seedsNamespaceKeys) return;
      await seeding.seed(progress: startUpSeeding);
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      _logger.warning('Seeding namespace keys failed for $_atSign; the next '
          'start retries whatever is still missing: $e, $st');
    } finally {
      startUpSeeding.finish();
    }
  }

  /// Asks for the root private if this enrollment should have one and does
  /// not — an enrollment that was offline when it was approved has no other
  /// way to get it, since the root carries no namespace and so never rides
  /// the enroll:listns fan-out. The call broadcasts and returns; the answer
  /// is filed by the `collectConveyedKeys` step at this or a later start.
  ///
  /// Placed before anchoring, which needs the private, so on a start where an
  /// answer is already waiting both succeed in one pass.
  Future<void> _requestRootPrivate() async {
    if (!_gates.requestRootPrivate) return;
    try {
      // NOTE: first, because a root this client filed and never published is
      // one it holds and nobody else does; asking for it would wait for ever.
      if (createsSigningRoot) {
        await root.resumeUnpublished(
            isFullyPrivileged: _privilege.isFullyPrivileged);
      }
      // NOTE: the request rides the client's own namespace, because that is
      // where its key package is registered and so where holders can be
      // enumerated. A client with no namespace has nowhere to ask.
      final askIn = _atClient.getPreferences()?.namespace;
      if (askIn == null || askIn.isEmpty) return;
      await root.requestPrivateIfAbsent(
        isFullyPrivileged: _privilege.isFullyPrivileged,
        sharing: sharing,
        namespace: askIn,
      );
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      logSwallowed(
          _logger,
          e,
          'Could not ask for the signing root private for '
          '$_atSign; this enrollment stays unanchored and the next start '
          'retries: $e, $st');
    }
  }

  /// Asks for any nskey privates this enrollment is entitled to and does
  /// not hold — the pull half of the self-heal invariant.
  /// An enrollment created after a namespace was minted missed the
  /// mint-time push, and this is its route to the key; without it the
  /// namespace reads as one this client can never open. Guarded on the
  /// keysIo because the answer must have somewhere durable to land.
  Future<void> _requestMissingPrivates() async {
    if (!_asksForMissingPrivates) return;
    try {
      final asked = await seeding.requestMissingPrivates(sharing);
      if (asked.isNotEmpty) {
        _logger.info('Asked other enrollments for the nskey private(s) of '
            '${asked.join(', ')}; answers are filed as they arrive');
      }
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      _logger.warning('Could not request missing nskey privates for '
          '$_atSign; the affected namespaces stay unreadable until the next '
          'start retries: $e, $st');
    } finally {
      ring.startUpAsked();
    }
  }

  /// Whether the `requestMissingPrivates` step will ask for anything.
  bool get _asksForMissingPrivates =>
      _gates.requestMissingPrivates && _keysIo != null;

  /// Links this enrollment's keys through `enroll:link`.
  ///
  /// A fully privileged enrollment whose atSign publishes no signing root
  /// mints one first, on a key source that can keep it and when
  /// [createsSigningRoot] allows, and root-links its own keys as it does. Otherwise a holder of the root's private key
  /// root-links any of its keys that lacks a sound root link, and any other
  /// enrollment links a key it lacks a link for with one of its keys that
  /// walks to the root.
  ///
  /// A root minted here is primed into the secret store for answering other
  /// enrollments, as [_hydrateHeldSecrets] primes one already held, unless
  /// [PqStartupGates.hydrateHeldSecrets] is off.
  Future<void> _anchorOwnKeys() async {
    if (!_gates.anchorOwnKeys) return;
    try {
      if (createsSigningRoot &&
          await _privilege.isFullyPrivileged() &&
          await root.mintIfAbsent(isFullyPrivileged: true) != null) {
        final askIn = _atClient.getPreferences()?.namespace;
        if (_gates.hydrateHeldSecrets && askIn != null && askIn.isNotEmpty) {
          await root.hydrateStore(sharing, askIn);
        }
        return;
      }
      await chain.linkOwnKeys(sharing,
          isFullyPrivileged: _privilege.isFullyPrivileged, keysIo: _keysIo);
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      logSwallowed(
          _logger,
          e,
          'Linking the keys of $_atSign\'s enrollment failed; until they are '
          'linked it signs content as it did, and the next start retries: '
          '$e, $st');
    }
  }

  /// The sweep: a fully privileged client root-links the keys on the atSign's
  /// other approved enrollments that lack a sound root link.
  ///
  /// Gated on privilege here, because the sweep leaves privilege to its caller
  /// and only a fully privileged enrollment holds the root's private key.
  Future<void> _sweepUnanchoredEnrollments() async {
    if (!_gates.sweepUnanchoredEnrollments) return;
    try {
      if (await _privilege.isFullyPrivileged()) {
        await _sweepUnanchored();
      }
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      logSwallowed(
          _logger,
          e,
          'The chain sweep failed for $_atSign; unanchored '
          'enrollments stay unanchored, which verifiers tolerate, and the '
          'next privileged start retries: $e, $st');
    }
  }

  /// Records this enrollment's `namespaces`, `appName` and `deviceName` on
  /// the keyfile from the atServer's record of it, when the keyfile records
  /// no grants for it.
  ///
  /// An approved enrollment's namespaces never change, so grants the keyfile
  /// already records are the atServer's and are never replaced. Only a record
  /// the local store keeps is recorded: one whose every access is text, never
  /// the record local storage answers while the atServer is unreachable.
  ///
  /// ⚠️ **Only for an enrollment the keyfile already holds.** Recording a
  /// snapshot *creates* the slot when it is missing, and an enrollment slot
  /// is typed content ([AtKeys.toJson] treats a non-empty `enrollments` as
  /// exactly that) — so doing this for an enrollment with no material would
  /// rewrite a legacy-flat keyfile as a version 1 document purely as a side
  /// effect of having opened it.
  ///
  /// Writes through [WrittenAtKeysIo.update], the store's atomic verb, because
  /// several start-time writers share the one file and a hand-rolled read →
  /// mutate → flush loses whichever flushes second.
  Future<void> _reconcileEnrollmentSnapshot() async {
    if (!_gates.reconcileEnrollmentSnapshot) return;
    final keysIo = _keysIo;
    if (keysIo is! WrittenAtKeysIo) return;

    // NOTE: the primary enrollment is treated as the atSign itself, so its
    // record is never fetched, and `enroll:fetch` is answered for whatever id
    // it is handed rather than refused.
    final enrollmentId = _atClient.enrollmentId;
    if (enrollmentId == null || isAtSignCredential(enrollmentId)) return;

    try {
      final local = _atClient.getLocalSecondary();
      await local?.getEnrollmentDetails();
      final record = local?.keptEnrollment;
      if (record == null) return;

      final namespaces = Map<String, String>.from(record.namespace!);
      await keysIo.update(_atSign.toAtsign(), (keys) {
        if (!keys.enrollmentIds.contains(enrollmentId)) {
          _logger.finer('Not recording an enrollment snapshot for '
              '$enrollmentId: this keyfile holds no material for it, and '
              'creating a slot would make a legacy file a typed one');
          return false;
        }
        if (keys.enrollmentInfo(enrollmentId)?.namespaces != null) {
          return false;
        }
        keys.recordEnrollmentSnapshot(
          enrollmentId,
          namespaces: namespaces,
          appName: record.appName,
          deviceName: record.deviceName,
        );
        return true;
      });
    } catch (e, st) {
      if (_causedByStop(e)) rethrow;
      _logger.warning('Could not record the enrollment grants for '
          '$_atSign on its keyfile, which records none; the next start '
          'retries: $e, $st');
    }
  }

  /// The step names in run order, for tests that pin the ordering contract.
  ///
  /// Derived from [_steps] so the order has one home: the list [startup]
  /// iterates.
  @visibleForTesting
  List<String> get stepNamesInOrder => [for (final step in _steps) step.name];
}
