import 'dart:convert' show base64Decode, base64Encode;
import 'dart:typed_data' show Uint8List;

import 'package:at_auth/at_auth.dart'
    show
        AtKeys,
        CryptographicMaterialAlgorithm,
        CryptographicMaterial,
        CryptographicMaterialRole,
        KeyEntryStatus,
        CryptographicMaterialStatus,
        WrittenAtKeysIo;
import 'package:at_client/src/enroll/at_sign_credential.dart';
import 'package:at_client/src/enroll/authorised_namespaces.dart'
    show authorisedNamespacesOf;
import 'package:at_client/src/enroll/enrollment_update_request.dart';
import 'package:at_client/src/enroll/enrollment_updater.dart';
import 'package:at_client/src/client/at_client_spec.dart' show AtClient;
import 'package:at_client/src/mixins/apkam_signing.dart' show ApkamSigning;
import 'package:at_client/src/secret_sharing/algo_ids.dart'
    show SecretSharingAlgos;
import 'package:at_client/src/secret_sharing/enrollment_directory.dart'
    show EnrollmentDirectory, KeyPackageStatus, VerbEnrollmentDirectory;
import 'package:at_client/src/secret_sharing/key_package_registration.dart'
    show KeyPackageRegistration;
import 'package:at_client/src/secret_sharing/key_package.dart'
    show KeyPackage, PackageKey;
import 'package:at_client/src/signing/envelope_signature.dart'
    show EnvelopeType, signEnvelope;
import 'package:at_commons/at_commons.dart' show AtBytes, StoppedException;
import 'package:at_commons/atsign.dart' show AtsignString;
import 'package:at_lookup/at_lookup.dart' show AtLookUp;
import 'package:at_utils/at_utils.dart' show AtSignLogger, AtUtils;
import 'package:meta/meta.dart' show visibleForTesting;

/// Adds to an enrollment's advertised key package what
/// [AtClientPreference.keyEstablishmentAlgorithms] names and it lacks —
/// minting an encapsulation keypair for every algorithm the list names and the
/// enrollment has no active key for — and republishes the package by
/// `enroll:update`.
///
/// **Start-up only adds.** A key whose algorithm the list omits stays active,
/// stays held and stays in the published package, so two programs with
/// different lists on one keyfile settle on one active key for every algorithm
/// either names. A key is retired only when a program asks, through
/// [retireKeyEstablishmentAlgorithm].
///
/// **A key package is amended, never replaced.** The advertisement this
/// publishes carries every key the enrollment holds — minted, kept and retired
/// alike — because the write rewrites `metadata.keyPackage` whole, so anything
/// left out is withdrawn from the advertisement. A key the keyfile holds as
/// retired stays advertised *as retired*, so nothing new is sealed to it while
/// a peer holding an envelope still in flight can see whose key it was.
///
/// ⚠️ **File first, then publish.** Publishing an encapsulation key before
/// filing its private half lets every sender that reads the advertisement in
/// that window seal data to a key **nobody holds** — durable writes that no
/// later repair opens, because the decapsulation key never existed. Filing
/// first costs nothing: no sender can address the key until it is advertised,
/// and the next start publishes it.
///
/// **Inert unless something changed.** An enrollment created under the current
/// list already holds every algorithm it names and finds nothing to do —
/// unless the package it publishes no longer matches: refused against the
/// `_apsk` it advertises now, missing, or naming other keys than the keyfile
/// holds. The same keys are then signed and published again.
class KeyPackageMinting with ApkamSigning {
  /// [directory] reads back the published package the way a peer does; a
  /// fresh [VerbEnrollmentDirectory] per reconcile when null, so no `_apsk` it
  /// cached earlier answers for the current one.
  ///
  /// [holder] is this client's own key package registration: a key it holds
  /// for an algorithm the keyfile lacks is filed rather than a fresh one
  /// minted, and it is made to hold what the keyfile holds before anything is
  /// published.
  KeyPackageMinting(this.atClient,
      {EnrollmentUpdater? updater,
      EnrollmentDirectory? directory,
      KeyPackageRegistration? holder})
      : _updater = updater ?? EnrollmentUpdater(),
        _directory = directory,
        _holder = holder;

  @override
  final AtClient atClient;

  @override
  final AtSignLogger logger = AtSignLogger('KeyPackageMinting');

  final EnrollmentUpdater _updater;

  final EnrollmentDirectory? _directory;

  final KeyPackageRegistration? _holder;

  /// Files and advertises an encapsulation keypair for every algorithm the
  /// configured list names and this enrollment has no active key for, the one
  /// the client already holds under that algorithm where it holds one and a
  /// fresh one otherwise, and makes the client hold what is filed before
  /// anything is advertised. Returns the algorithms added, empty when there
  /// was nothing to add.
  ///
  /// Retires nothing: a key whose algorithm the list omits stays active in
  /// the keyfile and in the published package. With nothing to add, it makes
  /// the client hold what is filed, and publishes the package again when the
  /// published one differs from the keyfile.
  ///
  /// What to add is decided again inside the keyfile's update, from the keys
  /// that update reads, so a start overlapping another on one keyfile adds
  /// only what the other has not filed, and a key minted for an algorithm the
  /// other filed first is discarded. What it publishes is read from the
  /// keyfile just before the publish, so a key another program added or
  /// retired since that update is published as the keyfile then holds it.
  Future<List<String>> reconcileKeyPackage() async {
    const nothing = <String>[];

    final wanted =
        atClient.getPreferences()?.keyEstablishmentAlgorithms ?? const [];
    if (wanted.isEmpty) return nothing;

    final atSign = atClient.getCurrentAtSign();
    final io = atClient.atKeysIo;
    if (atSign == null || io == null) return nothing;
    if (io is! WrittenAtKeysIo) {
      logger.warning('Not reconciling the key package for $atSign: this '
          'AtKeysIo cannot persist, so a minted key would be advertised and '
          'then lost at the next start, leaving peers sealing to an address '
          'nothing can open');
      return nothing;
    }

    final atLookUp = atClient.getRemoteSecondary()?.atLookUp;
    final enrolment = atClient.enrollmentId;
    if (enrolment == null || isAtSignCredential(enrolment)) {
      logger.info('Not reconciling the key package for $atSign: it runs as '
          'the primary enrollment, which is treated as the atSign itself');
      return nothing;
    }

    final AtKeys keys = await io.read(atSign);
    final held = advertisedKeysIn(keys, enrolment);
    for (final key in held) {
      if (key.offeredForNewOperations && !wanted.contains(key.alg)) {
        logger.info('$enrolment holds an active ${key.alg} key that '
            'keyEstablishmentAlgorithms omits. It stays advertised: a start '
            'retires nothing, and retireKeyEstablishmentAlgorithm retires it.');
      }
    }
    final missing = _withoutActiveKey(wanted, held);
    if (missing.isEmpty) {
      await _holdAndRepublishIfStale(io, atSign, enrolment, atLookUp!, held);
      return nothing;
    }

    // NOTE: the mint runs before the write, so a mint that throws leaves the
    // keyfile and the advertisement exactly as they were.
    final minted = [
      for (final algorithm in missing) await _heldOrMinted(algorithm, held)
    ];

    // NOTE: one atomic keyfile update for the whole change, never a
    // hand-rolled read → mutate → write: a concurrent start files conveyed key
    // material through this same keyfile, and whichever flushed second would
    // drop the other's addition.
    var filed = held;
    var added = <_MintedEncKey>[];
    await io.update(AtUtils.fixAtSign(atSign).toAtsign(), (keys) {
      filed = advertisedKeysIn(keys, enrolment);
      final still =
          _withoutActiveKey([for (final key in minted) key.alg], filed);
      added = [
        for (final key in minted)
          if (still.contains(key.alg)) key
      ];
      for (final key in added) {
        keys.addKey(CryptographicMaterial(
          enrollmentId: enrolment,
          keyId: key.kpid,
          role: CryptographicMaterialRole.publicEncapsulation,
          algorithm: key.materialAlgo,
          bytes: AtBytes(key.publicKey),
          createdAt: key.createdAt,
        ));
        keys.addKey(CryptographicMaterial(
          enrollmentId: enrolment,
          keyId: key.kpid,
          role: CryptographicMaterialRole.privateDecapsulation,
          algorithm: key.materialAlgo,
          // NOTE: the SEED, not the decapsulation key — the same bytes for
          // X-Wing but not for ML-KEM, whose decapsulation key is expanded.
          bytes: AtBytes(key.seed),
          createdAt: key.createdAt,
        ));
      }
      return added.isNotEmpty;
    });

    if (added.isEmpty) {
      await _holdAndRepublishIfStale(io, atSign, enrolment, atLookUp!, filed);
      return nothing;
    }
    // NOTE: published only after the filing, and after the holder holds what
    // was filed, so no advertisement names a key this start added whose
    // private half this client does not already hold.
    await _holdWhatIsFiled();
    await _publish(
        enrolment, atLookUp!, await _filedNow(io, atSign, enrolment));

    final algorithms = [for (final key in added) key.alg];
    logger.info('Minted and advertised ${algorithms.join(', ')} '
        'encapsulation key(s) for $enrolment');
    return algorithms;
  }

  /// The key package [enrolment]'s keyfile advertises as it stands now, as
  /// [advertisedKeysIn] selects it.
  Future<List<PackageKey>> _filedNow(
          WrittenAtKeysIo io, String atSign, String enrolment) async =>
      advertisedKeysIn(await io.read(atSign), enrolment);

  /// The algorithms of [wanted] that no active key in [held] has.
  static List<String> _withoutActiveKey(
          List<String> wanted, List<PackageKey> held) =>
      [
        for (final algorithm in wanted)
          if (!held.any(
              (key) => key.alg == algorithm && key.offeredForNewOperations))
            algorithm
      ];

  /// Makes the client hold what is filed, then, when the published key
  /// package differs from [filed], publishes the keyfile's again.
  Future<void> _holdAndRepublishIfStale(WrittenAtKeysIo io, String atSign,
      String enrolment, AtLookUp atLookUp, List<PackageKey> filed) async {
    await _holdWhatIsFiled();
    final stale = await _publishedPackageStale(enrolment, filed);
    if (stale == null) return;
    await _publish(enrolment, atLookUp, await _filedNow(io, atSign, enrolment));
    logger.info('Published the key package for $enrolment again: $stale');
  }

  /// Retires this enrollment's active encapsulation key of [algorithm] in the
  /// keyfile, publishes the key package from what the keyfile then holds, and
  /// makes the client hold what is filed, warning rather than throwing when it
  /// cannot; acts only once [startupComplete], when given, has completed, and
  /// then only if [refuseIfStopped] does not throw. The contract and its
  /// refusals are `AtClientSecretSharing.retireKeyEstablishmentAlgorithm`'s.
  Future<void> retireKeyEstablishmentAlgorithm(String algorithm,
      {Future<void>? startupComplete, void Function()? refuseIfStopped}) async {
    if (!SecretSharingAlgos.keyAlgos.contains(algorithm)) {
      throw ArgumentError.value(
          algorithm,
          'algorithm',
          'not a key-establishment algorithm this build has: '
              '${SecretSharingAlgos.keyAlgos.join(', ')}');
    }
    final atSign = atClient.getCurrentAtSign();
    if (atSign == null) {
      throw StateError('Cannot retire a $algorithm key: this client has no '
          'current atSign');
    }
    final io = atClient.atKeysIo;
    if (io is! WrittenAtKeysIo) {
      throw StateError('Cannot retire a $algorithm key for $atSign: this '
          "client's AtKeysIo cannot write its keys, so the retirement could "
          'not be filed');
    }
    final enrolment = atClient.enrollmentId;
    if (enrolment == null || isAtSignCredential(enrolment)) {
      throw StateError('Cannot retire a $algorithm key for $atSign: this '
          'client runs as the primary enrollment, which advertises no key '
          'package of its own');
    }
    final own =
        atClient.getPreferences()?.keyEstablishmentAlgorithms ?? const [];
    if (own.contains(algorithm)) {
      throw StateError('Cannot retire the $algorithm key of $enrolment: this '
          "client's own keyEstablishmentAlgorithms names $algorithm, so its "
          'next start would add a $algorithm key again. Remove it from the '
          'list first');
    }

    await startupComplete;
    refuseIfStopped?.call();

    var retired = false;
    var filed = <PackageKey>[];
    await io.update(AtUtils.fixAtSign(atSign).toAtsign(), (keys) {
      retired = false;
      filed = advertisedKeysIn(keys, enrolment);
      final retiring = [
        for (final key in filed)
          if (key.alg == algorithm && key.offeredForNewOperations) key
      ];
      if (retiring.isEmpty) return false;
      if (!filed
          .any((key) => key.offeredForNewOperations && key.alg != algorithm)) {
        throw StateError('Cannot retire the $algorithm key of $enrolment: it '
            'is its last active encapsulation key, and with none active '
            'nothing new could be sealed to this enrollment');
      }
      for (final key in retiring) {
        if (_filedForEnrollment(keys, enrolment, key.kid)) {
          keys.retireKey(enrolment, key.kid);
        } else {
          keys.retireAtSignKey(key.kid);
        }
      }
      retired = true;
      return true;
    });

    final String why;
    if (retired) {
      why = 'retired its $algorithm key. A retired key stays advertised as '
          'retired, so what was already sealed to it still opens';
    } else {
      final stale = await _publishedPackageStale(enrolment, filed,
          unchecked: 'whether the published one names the keyfile\'s keys '
              'could not be checked');
      if (stale == null) return;
      why = stale;
    }
    await _publish(enrolment, atClient.getRemoteSecondary()!.atLookUp,
        await _filedNow(io, atSign, enrolment));
    logger.info('Published the key package for $enrolment: $why');
    // NOTE: after the publish, so a publish that fails leaves the client
    // holding what the published key package still says, until its periodic
    // sweep holds what is filed.
    try {
      await _holdWhatIsFiled();
    } catch (e) {
      logger.warning('Published the key package for $enrolment, but could '
          'not load its keys again to hold what is filed, so this client '
          'holds the $algorithm key as it did until its periodic sweep loads '
          'them: $e');
    }
  }

  /// Whether [kid]'s encapsulation key is filed under [enrolment] rather than
  /// in the atSign's own material.
  static bool _filedForEnrollment(AtKeys keys, String enrolment, String kid) =>
      keys.keys.any((material) =>
          material.enrollmentId == enrolment &&
          material.keyId == kid &&
          material.role == CryptographicMaterialRole.publicEncapsulation);

  /// Why the key package [enrolment] publishes has to be published again, or
  /// null when it already advertises [held]: peers refuse it, it is absent, or
  /// it names other keys, or other statuses, than the keyfile does.
  ///
  /// The last two are what a stop between filing a minted key and publishing
  /// it leaves behind, and nothing else would notice: the next reconcile finds
  /// the key already held and has nothing to mint.
  ///
  /// Read through the client's own namespace when it names one, else through a
  /// namespace its enrollment is granted — a package is listed under every
  /// namespace its enrollment may read. When there is none, when the read
  /// fails, when the enrollment is not listed, or when the package listed is
  /// one this build cannot read or could not verify, the package could not be
  /// checked and the answer is [unchecked]: null for a start, which the check
  /// never fails or makes publish, and a reason for a caller that publishes
  /// rather than report done what it cannot see published.
  Future<String?> _publishedPackageStale(
      String enrolment, List<PackageKey> held,
      {String? unchecked}) async {
    try {
      final own = atClient.getPreferences()?.namespace;
      final namespace = (own != null && own.isNotEmpty)
          ? own
          : ((await authorisedNamespacesOf(atClient, ownNamespace: own))
                  .toList()
                ..sort())
              .firstOrNull;
      if (namespace == null) return unchecked;
      final members = await (_directory ?? VerbEnrollmentDirectory(atClient))
          .listForNamespace(namespace);
      final member =
          members.where((m) => m.enrollmentId == enrolment).firstOrNull;
      if (member == null) return unchecked;
      switch (member.keyPackageStatus) {
        case KeyPackageStatus.rejected:
          return 'the published one no longer verified against its _apsk, so '
              'no peer would seal to this enrollment';
        case KeyPackageStatus.absent:
          return held.isEmpty
              ? null
              : 'none was published for the keys this enrollment holds';
        case KeyPackageStatus.present:
          final served = member.keyPackage;
          if (served == null || _sameEntries(served.keys, held)) return null;
          return 'the published one did not name the keys, or the statuses, '
              'this enrollment holds';
        case KeyPackageStatus.unsupported:
        case KeyPackageStatus.unverified:
          return unchecked;
      }
    } catch (e) {
      if (e is StoppedException) rethrow;
      logger.warning('Could not check whether the key package published for '
          '$enrolment still matches what it holds; '
          '${unchecked == null ? 'the next start checks again' : 'publishing '
              'it again from the keyfile'}: $e');
      return unchecked;
    }
  }

  /// Whether [served] and [held] name the same encapsulation keys with the
  /// same statuses, counting only entries this build implements, as [held]
  /// does.
  static bool _sameEntries(List<PackageKey> served, List<PackageKey> held) {
    Set<String> entries(Iterable<PackageKey> keys) => {
          for (final key in keys)
            if (key.use == SecretSharingAlgos.useEnc &&
                SecretSharingAlgos.keyAlgos.contains(key.alg))
              '${key.kid} ${key.status}'
        };
    final a = entries(served);
    final b = entries(held);
    return a.length == b.length && a.containsAll(b);
  }

  /// Every encapsulation key [enrolment] advertises in [keys] — active and
  /// retired, in that order — as the entries a key package carries.
  ///
  /// Read back from the keyfile rather than from the package being replaced:
  /// an entry in the old advertisement whose private half is not here is an
  /// address nothing opens, and republishing it would keep senders aiming at
  /// it.
  ///
  /// Material whose algorithm this build does not implement is skipped, and
  /// [CryptographicMaterialStatus.dead] material is left out entirely.
  ///
  /// ⚠️ **Tagged material wins and untagged material is the FALLBACK.** A
  /// keyfile a new device's enrollment wrote on a development build, before
  /// that path tagged its first key package, holds that package with no
  /// enrollment id; no published release writes one. A reader that took only
  /// tagged material would see that enrollment holding nothing and mint a
  /// duplicate key under the same algorithm.
  ///
  /// The two sets never mix: merging them would let this enrollment advertise
  /// a key another enrollment's record was built on.
  @visibleForTesting
  static List<PackageKey> advertisedKeysIn(AtKeys keys, String enrolment) {
    final own = _keysIn(keys, enrolment);
    return own.isNotEmpty ? own : _keysIn(keys, null);
  }

  /// The encapsulation keys [keys] files under [enrolment], or, when that is
  /// null, untagged; active first.
  static List<PackageKey> _keysIn(AtKeys keys, String? enrolment) {
    final entries = <PackageKey>[];
    for (final material in keys.keys) {
      if (material.enrollmentId != enrolment) continue;
      if (material.role != CryptographicMaterialRole.publicEncapsulation) {
        continue;
      }
      if (material.status == CryptographicMaterialStatus.dead) continue;
      final alg = SecretSharingAlgos.keyAlgoForMaterial(material.algorithm);
      if (alg == null) continue;
      entries.add(PackageKey.fromBytes(
        use: SecretSharingAlgos.useEnc,
        alg: alg,
        pub: Uint8List.fromList(material.bytes.bytes),
        // NOTE: the keyfile's own token, carried across rather than
        // collapsed to one of the two this build knows — a third value
        // written by a newer client says something narrower about the key,
        // and rewriting it would republish the record with that weakened.
        status: KeyEntryStatus.of(material.status),
      ));
    }
    entries.sort((a, b) {
      if (a.offeredForNewOperations != b.offeredForNewOperations) {
        return a.offeredForNewOperations ? -1 : 1;
      }
      return 0;
    });
    return entries;
  }

  /// Signs the amended package and sends it as the enrollment's own
  /// `enroll:update`.
  ///
  /// ⚠️ **Whichever key `_apsk` advertises must be the one that signs here.** A
  /// peer verifies this package against that record before sealing anything to
  /// the enrollment, so the two disagreeing leaves the enrollment advertising a
  /// package nobody will act on; the keys come from [ApkamSigning.signingKeys],
  /// which is what composes `_apsk`.
  ///
  /// Only `metadata` is named: the atServer merges it per key, so a sibling
  /// entry survives a write from this one, and the verb refuses `namespaces`
  /// and the approval state outright, so a key package amendment cannot widen
  /// the enrollment's own grant.
  Future<void> _publish(
      String enrolment, AtLookUp atLookUp, List<PackageKey> keys) async {
    final payload = KeyPackage.payloadFor(
      createdAt: DateTime.now().toUtc(),
      keys: keys,
    );
    await _updater.update(
        EnrollmentUpdateRequest(
          enrollmentId: enrolment,
          metadata: {
            // NOTE: toJson, not the envelope object — EnrollParams.metadata is
            // JSON-encoded onto the wire and read back as a Map.
            'keyPackage': signEnvelope(
              payload,
              type: EnvelopeType.keyPackage,
              atSign: atClient.getCurrentAtSign()!,
              keys: await signingKeys,
            ).toJson(),
          },
        ),
        atLookUp);
  }

  /// The key [_holder] already holds under [algorithm] and the keyfile does
  /// not, so the package it has been answering at is the one filed; else a
  /// fresh one.
  Future<_MintedEncKey> _heldOrMinted(
      String algorithm, List<PackageKey> filed) async {
    final filedKids = {for (final key in filed) key.kid};
    for (final entry in _holder?.heldApkamKeys.encKeys ?? const []) {
      if (entry.keyAlgo != algorithm || !entry.offeredForNewOperations) {
        continue;
      }
      final kem = SecretSharingAlgos.kemFor(algorithm);
      final materialAlgo = SecretSharingAlgos.materialAlgoFor(algorithm);
      if (kem == null || materialAlgo == null) break;
      final seed = base64Decode(entry.encSeed);
      final publicKey = (await kem.keyPairFromSeed(seed)).publicKey;
      final kpid = PackageKey.computeKid(base64Encode(publicKey));
      if (filedKids.contains(kpid)) continue;
      return _MintedEncKey(
        alg: algorithm,
        materialAlgo: materialAlgo,
        seed: seed,
        publicKey: publicKey,
        kpid: kpid,
        createdAt: DateTime.now().toUtc(),
      );
    }
    return _mint(algorithm);
  }

  /// Makes [_holder], once it holds keys, hold what its source now files
  /// (see [KeyPackageRegistration.reloadApkamKeys]).
  Future<void> _holdWhatIsFiled() async {
    final holder = _holder;
    if (holder == null || holder.heldKpids.isEmpty) return;
    await holder.reloadApkamKeys();
  }

  Future<_MintedEncKey> _mint(String algorithm) async {
    final kem = SecretSharingAlgos.kemFor(algorithm);
    final materialAlgo = SecretSharingAlgos.materialAlgoFor(algorithm);
    if (kem == null || materialAlgo == null) {
      // NOTE: unreachable — AtClientPreference refuses a list naming an
      // algorithm this build cannot mint.
      throw ArgumentError.value(
          algorithm,
          'algorithm',
          'no key-establishment implementation, though the preference '
              'accepted it. Supported: ${SecretSharingAlgos.keyAlgos}');
    }
    final Uint8List seed = kem.newSeed();
    final pair = await kem.keyPairFromSeed(seed);
    return _MintedEncKey(
      alg: algorithm,
      materialAlgo: materialAlgo,
      seed: seed,
      publicKey: pair.publicKey,
      kpid: PackageKey.computeKid(base64Encode(pair.publicKey)),
      createdAt: DateTime.now().toUtc(),
    );
  }
}

/// A freshly minted encapsulation keypair, before it is filed or advertised.
class _MintedEncKey {
  final String alg;

  /// The keyfile's spelling of [alg].
  final CryptographicMaterialAlgorithm materialAlgo;

  final Uint8List seed;
  final Uint8List publicKey;
  final String kpid;
  final DateTime createdAt;

  _MintedEncKey({
    required this.alg,
    required this.materialAlgo,
    required this.seed,
    required this.publicKey,
    required this.kpid,
    required this.createdAt,
  });
}
