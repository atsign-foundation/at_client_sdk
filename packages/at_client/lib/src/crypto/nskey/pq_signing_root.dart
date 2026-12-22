import 'dart:convert'
    show base64Decode, base64Encode, jsonDecode, jsonEncode, utf8;
import 'dart:typed_data' show Uint8List;

import 'package:at_auth/at_auth.dart'
    show
        ApskSigningKey,
        AtKeys,
        CryptographicMaterialAlgorithm,
        AtKeysIo,
        CryptographicMaterial,
        CryptographicMaterialRole,
        CryptographicMaterialStatus,
        WrittenAtKeysIo,
        apskAdvertisement,
        apskSigningKeys,
        publicKeyKid;
import 'package:at_chops/at_chops.dart'
    show MlDsa65PureDartAlgo, SigningAlgoType;
import 'package:at_client/src/enroll/at_sign_credential.dart';
import 'package:at_client/src/enroll/privilege_resolver.dart'
    show isFullyPrivileged;
import 'package:at_client/src/client/at_client_spec.dart' show AtClient;
import 'package:at_client/src/client/request_options.dart'
    show GetRequestOptions;
import 'package:at_client/src/client/server_mutex.dart'
    show ServerMutexLease, checkedServerMutexTtl;
import 'package:at_client/src/crypto/nskey/mint_lock.dart' show MintLock;
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show
        pqSigningRootKey,
        pqSigningRootMintLockKey,
        pqSigningRootRecordName,
        signingRootMintLockTtl;
import 'package:at_client/src/crypto/nskey/pq_signing_chain.dart'
    show PqSigningChain;
import 'package:at_client/src/secret_sharing/at_client_secret_sharing.dart'
    show AtClientSecretSharing;
import 'package:at_client/src/secret_sharing/enrollment_directory.dart'
    show KeyPackageStatus;
import 'package:at_client/src/secret_sharing/envelope_addressing.dart'
    show EnvelopeAddressing;
import 'package:at_client/src/secret_sharing/key_package.dart' show KeyPackage;
import 'package:at_client/src/secret_sharing/pairwise_secret_sharing.dart'
    show PairwiseSecretSharing;
import 'package:at_client/src/secret_sharing/secret_store.dart' show Secret;
import 'package:at_commons/at_builders.dart' show UpdateVerbBuilder;
import 'package:at_commons/at_commons.dart'
    show
        AtBytes,
        AtClientException,
        AtKey,
        EnrollmentConstants,
        EnrollmentStatus,
        AtKeyNotFoundException,
        AtValue,
        KeyNotFoundException,
        StoppedException;
import 'package:at_commons/atsign.dart' show AtsignString;
import 'package:at_utils/at_logger.dart' show AtSignLogger;
import 'package:meta/meta.dart' show internal;

final _logger = AtSignLogger('PqSigningRoot');

/// The atSign's user-owned root of trust — an ML-DSA-65 signer published at
/// `public:pq_signing_root@<atSign>` that anchors the chain vouching for
/// enrollment signing keys.
///
/// One root per atSign: only a fully privileged enrollment mints one, and a
/// short-ttl lock on `_rootlock@<atSign>` ([MintLock]) serialises them, the
/// mutable record itself refusing nothing.
class PqSigningRoot {
  static const String recordName = pqSigningRootRecordName;

  /// The `AtKeys` role every root keypair is filed under, completed by an
  /// algorithm and a generation: `root:mldsa65:1`, then `:2`, `:3`, …
  ///
  /// ⚠️ Not the record name: [recordName] is the wire value, this is at-rest.
  static const String keyIdRole = 'root';

  /// The `AtKeys` id prefix a root of [algorithm] is filed under.
  static String keyIdPrefixFor(CryptographicMaterialAlgorithm algorithm) =>
      AtKeys.keyIdPrefix(keyIdRole, algorithm);

  /// Reserved [Secret] name the private travels under.
  ///
  /// Per-enrollment, so [PairwiseSecretSharing.shareAllSecretsWith] never
  /// forwards it to a namespace-scoped enrollment, which has no business
  /// holding the key that vouches for every enrollment on the atSign.
  static const String secretName =
      '${PairwiseSecretSharing.perEnrollmentSecretPrefix}pqSigningRoot';

  /// The published record's version, so a later shape can be told from this
  /// one rather than guessed at.
  static const int currentVersion = 1;

  /// The algorithm a root key is published under.
  ///
  /// Its `.name` is what `_apsk` advertises — the root is an ordinary signing
  /// key and says so in the same word every other signing key uses — and it
  /// matches [PqSigningChain.rootLinkAlgo], so one algorithm has one spelling
  /// across both records.
  static const SigningAlgoType rootKeyAlgo = SigningAlgoType.mldsa65;

  /// [rootKeyAlgo] in the vocabulary `AtKeys` files material under — the same
  /// word, and the one this class composes slot ids from.
  ///
  /// Derived from [rootKeyAlgo] rather than written as
  /// `CryptographicMaterialAlgorithm.mlDsa65`: an id composed from one and
  /// material filed under the other would stop matching the moment either
  /// moved, and nothing would go red on the way past.
  static CryptographicMaterialAlgorithm get rootKeyAlgoToken =>
      CryptographicMaterialAlgorithm.of(rootKeyAlgo.name);

  /// The algorithms this build can check a root signature under.
  ///
  /// An advertised entry outside this set is skipped, not refused, so a record
  /// carrying a root this build has no code for stays readable.
  static const Set<SigningAlgoType> verifiableRootAlgos = {
    SigningAlgoType.mldsa65,
  };

  final AtClient atClient;
  final AtKeysIo? keysIo;

  /// Serialises minting between this atSign's own privileged enrollments.
  ///
  /// Injectable so a test can stage contention without a live atServer; null
  /// wires the real one.
  final MintLock mintLock;

  /// The other fully privileged enrollments a published root is pushed to;
  /// null reads them from the atServer.
  final Future<List<KeyPackage>> Function()? fullyPrivilegedRoster;

  PqSigningRoot(this.atClient,
      {this.keysIo,
      MintLock? mintLock,
      Duration lockTtl = signingRootMintLockTtl,
      this.fullyPrivilegedRoster})
      : lockTtl = checkedServerMutexTtl(lockTtl, 'lockTtl'),
        mintLock = mintLock ?? MintLock(atClient, releasesOnReturn: false);

  /// How long this client holds the root's mint lock once it has taken it.
  ///
  /// Expiry is the only thing that releases it, so this is both the cooldown
  /// before another election may be held for the root and the winner's own
  /// budget: a holder that overruns it abandons rather than publishing.
  final Duration lockTtl;

  /// The atKey the root record is published under for [atSign].
  AtKey keyFor(String atSign) => pqSigningRootKey(atSign);

  /// The active root public key the record advertises, or null when the
  /// atServer confirms there is no root; verification wants
  /// [publishedPublicKeys], which keeps the retired entries a signature made
  /// before a rotation verifies under.
  ///
  /// Throws when the record cannot be read or decoded: absent and unreadable
  /// are different answers, and a caller that mints on this must not guess.
  static Future<Uint8List?> publishedPublicKey(
          AtClient atClient, String atSign) async =>
      (await publishedPublicKeys(atClient, atSign, activeOnly: true))
          .firstOrNull;

  /// Every root public key the record advertises that this build can verify
  /// with — active first, then retired, in published order.
  ///
  /// Empty when the atServer confirms there is no root; [activeOnly] drops
  /// retired entries, which is what a signer wants.
  static Future<List<Uint8List>> publishedPublicKeys(
    AtClient atClient,
    String atSign, {
    bool activeOnly = false,
  }) async =>
      [
        for (final root
            in await publishedRoots(atClient, atSign, activeOnly: activeOnly))
          base64Decode(root.pub)
      ];

  /// The advertised root entries themselves — active first, then retired.
  ///
  /// What [publishedPublicKeys] decodes, kept whole for callers that need the
  /// entry's algorithm rather than only its bytes: assuming one is what pins an
  /// atSign to a single algorithm.
  static Future<List<ApskSigningKey>> publishedRoots(
    AtClient atClient,
    String atSign, {
    bool activeOnly = false,
  }) async {
    final AtValue value;
    try {
      value = await atClient.get(
        AtKey.fromString('public:$recordName$atSign'),
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
      );
    } on KeyNotFoundException {
      return const [];
    } on AtKeyNotFoundException {
      return const [];
    }
    final record = jsonDecode(value.value as String) as Map<String, dynamic>;
    return _rootsFrom(record, activeOnly: activeOnly);
  }

  /// The root entries in [record] this build can verify, active first
  /// regardless of published order, so a caller taking the head gets the
  /// current key rather than the earliest one.
  ///
  /// Retired entries are kept: they are what verify what they signed.
  static List<ApskSigningKey> _rootsFrom(
    Map<String, dynamic> record, {
    bool activeOnly = false,
  }) =>
      apskSigningKeys(record)
          .where((e) => verifiableRootAlgos.contains(e.alg))
          .where((e) => !activeOnly || e.offeredForNewOperations)
          .toList()
        ..sort((a, b) => a.offeredForNewOperations == b.offeredForNewOperations
            ? 0
            : a.offeredForNewOperations
                ? -1
                : 1);

  /// Mints and publishes the root if this atSign has none, filing both halves
  /// of the pair first.
  ///
  /// Returns the public half, or null when this client did not mint: it is not
  /// fully privileged, its key source cannot file a private, a root is already
  /// published, another client of this atSign holds the mint lock, or the
  /// publish failed or got no reply.
  ///
  /// The pair is kept for a later start to publish, unless the read-back after
  /// a failed publish finds another root: it is then set aside as dead, and a
  /// start files it again once the record lists it as active.
  ///
  /// Without a key source that can file the private, neither is the published
  /// root read nor the mint lock taken.
  Future<Uint8List?> mintIfAbsent({required bool isFullyPrivileged}) async {
    final atSign = atClient.getCurrentAtSign()?.toAtsign();
    if (atSign == null) return null;

    if (!isFullyPrivileged) {
      _logger.info('Not minting the signing root for $atSign: this enrollment '
          'is not fully privileged, so it receives the root rather than '
          'creating it');
      return null;
    }
    if (keysIo is! WrittenAtKeysIo) {
      _logger.warning('Not minting the signing root for $atSign: this '
          'client\'s key source cannot file a private, and a root whose '
          'private nothing holds cannot be replaced');
      return null;
    }

    // NOTE: confirmed-absent or throws — an unreadable record must abort the
    // mint rather than risk a second root.
    final roots = await publishedRoots(atClient, atSign);

    if (roots.isNotEmpty) {
      await _reconcileAgainstPublished(atSign, roots);
      _logger.info(
          'Not minting a signing root for $atSign: one is already published');
      return null;
    }

    final outcome = await mintLock.withLock(
        pqSigningRootMintLockKey(atSign, ttl: lockTtl),
        (lease) => _mintUnderLock(atSign, lease));
    if (outcome == null) {
      _logger.info('Not minting a signing root for $atSign: the mint lock is '
          'already held, by another of this atSign\'s enrollments or by this '
          'one from a run inside the last ${lockTtl.inSeconds} seconds');
      return null;
    }
    final publicKey = outcome.publicKey;
    if (publicKey == null) return null;

    await _anchorSelf(atSign);
    await pushToFullyPrivileged(atSign);
    return publicKey;
  }

  /// Publishes a root pair this client filed and has not published, when this
  /// enrollment is fully privileged and nothing is published; returns the
  /// public half published, or null.
  ///
  /// The pair is one a stop, a refused publish, a publish with no reply or an
  /// expired mint lock left filed.
  ///
  /// Unlike [mintIfAbsent] it mints nothing: an atSign whose activation ended
  /// before minting stays rootless until something that mints runs.
  Future<Uint8List?> resumeUnpublished(
      {required Future<bool> Function() isFullyPrivileged}) async {
    final atSign = atClient.getCurrentAtSign()?.toAtsign();
    if (atSign == null) return null;
    final keys = await _readKeys(atSign);
    if (keys == null || _activePrivates(keys).isEmpty) return null;
    if (!await isFullyPrivileged()) return null;
    if ((await publishedRoots(atClient, atSign)).isNotEmpty) return null;

    final outcome = await mintLock.withLock(
        pqSigningRootMintLockKey(atSign, ttl: lockTtl),
        (lease) => _mintUnderLock(atSign, lease, mintFresh: false));
    final publicKey = outcome?.publicKey;
    if (publicKey == null) return null;
    _logger.info('Published the signing root this client filed for $atSign '
        'and had not published');
    await _anchorSelf(atSign);
    await pushToFullyPrivileged(atSign);
    return publicKey;
  }

  /// Mints, or finishes publishing a pair a crash left filed, with the mint
  /// lock held. A null `publicKey` means this client published nothing;
  /// without [mintFresh] it only finishes publishing.
  Future<({Uint8List? publicKey})> _mintUnderLock(
      String atSign, ServerMutexLease lease,
      {bool mintFresh = true}) async {
    // NOTE: this re-read is not redundant — [mintIfAbsent] checked absence
    // before the lock was taken, and with a mutable record, minting on a stale
    // absence overwrites a root published in that window.
    final roots = await publishedRoots(atClient, atSign);
    if (roots.isNotEmpty) {
      await _reconcileAgainstPublished(atSign, roots);
      _logger.info('Not minting a signing root for $atSign: one was published '
          'between the absence check and this mint taking the lock');
      return (publicKey: null);
    }

    final AtKeys? keys = await _readKeys(atSign);
    final held = keys == null ? null : _activePrivates(keys).firstOrNull;

    if (held != null) {
      final heldPublic = keys!.getAtSignKey(
          held.keyId, CryptographicMaterialRole.publicVerification);
      if (heldPublic != null) {
        return (
          publicKey: await _publish(atSign, held.keyId,
              Uint8List.fromList(heldPublic.bytes.bytes), lease)
        );
      }
      await _retireSlot(atSign, held.keyId);
      _logger.warning('Retired a signing root private held for $atSign with '
          'no published record and no filed public half to republish'
          '${mintFresh ? '; minting a fresh root' : ''}');
    }
    if (!mintFresh) return (publicKey: null);

    final pair = await MlDsa65PureDartAlgo().generateKeyPair();

    final stored = await _storeFreshPair(atSign, pair);
    if (stored.overtaken) {
      _logger.info('Abandoned the signing root mint for $atSign: a root '
          'private arrived while this mint was generating, and it is the one '
          'a peer conveyed rather than the one this client just made');
      return (publicKey: null);
    }
    final slot = stored.slot;
    if (slot == null) {
      throw StateError(
          'could not store the signing root private for $atSign, so it is '
          'deliberately not published — a root whose private nobody holds '
          'cannot be replaced without a rotation, which is not built');
    }
    return (publicKey: await _publish(atSign, slot, pair.publicKey, lease));
  }

  /// Reconciles what this keyfile holds against a record that is published
  /// after all.
  ///
  /// An active private corresponding to no vouching entry is the leftover of a
  /// mint that lost, and while it stays active the pull's "already holding it"
  /// check can never fire.
  Future<void> _reconcileAgainstPublished(
      String atSign, List<ApskSigningKey> roots) async {
    final keys = await _readKeys(atSign);
    if (keys != null) await _retireUnadvertised(atSign, keys, roots);
  }

  /// Publishes [publicKey] as the root record, with the mint lock held, and
  /// returns it when the record ends up advertising it — null when nothing was
  /// published.
  ///
  /// The pair under [slot] is retired only when a failed write leaves the
  /// record advertising another root. A spent [lease] stops the write before
  /// it is attempted and keeps the pair.
  Future<Uint8List?> _publish(String atSign, String slot, Uint8List publicKey,
      ServerMutexLease lease) async {
    if (lease.isSpent) {
      // NOTE: no write was sent, so the next start settles the pair against
      // the record.
      _logger.warning('Did not publish a signing root for $atSign: the mint '
          'lock expired while this client was minting, and another enrollment '
          'may now hold it and be publishing its own. The pair is kept: a '
          'later start publishes it, or retires it if the record lists another '
          'root');
      return null;
    }
    try {
      await atClient.getRemoteSecondary()!.executeVerb(UpdateVerbBuilder()
        ..atKey = keyFor(atSign)
        ..value = jsonEncode(apskAdvertisement(keys: [
          ApskSigningKey.forPublicKey(
              alg: rootKeyAlgo, pub: base64Encode(publicKey))
        ])));
    } on StoppedException {
      // NOTE: kept, not retired — only the record could say whether the write
      // landed, and a later start reconciles the pair against it.
      rethrow;
    } catch (e) {
      // NOTE: a throw says the call failed, not what the atServer did, so only
      // the record can say whether the write landed — and it is judged against
      // EVERY advertised entry, since an active-only read answers no for a
      // record that has moved on, which is a different case entirely.
      final List<Uint8List> published;
      try {
        published = await publishedPublicKeys(atClient, atSign);
      } catch (e2) {
        if (e2 is StoppedException) rethrow;
        _logger.severe('Could not publish the signing root for $atSign, and '
            'cannot read the record to learn whether the write landed. The '
            'minted pair is kept; a later start settles it against the '
            'record. ($e / $e2)');
        return null;
      }

      if (published.any((p) => _sameBytes(p, publicKey))) {
        _logger.warning('The signing root write for $atSign reported a '
            'failure but the published record is this client\'s key, so the '
            'write landed: $e');
        return publicKey;
      }

      // NOTE: a write that got no reply may still land after this read.
      if (published.isEmpty) {
        _logger.warning('Did not publish a signing root for $atSign: the write '
            'failed or got no reply, and no root is published, so the minted '
            'pair is kept, and a later start publishes it, or uses it once the '
            'record lists it. $e');
        return null;
      }

      // NOTE: while active, the pair satisfies [requestPrivateIfAbsent]'s
      // cheapest guard.
      try {
        await _retireSlot(atSign, slot);
      } catch (e2) {
        _logger.severe('The record advertises a root this client did not mint '
            'for $atSign, and the minted pair could not be set aside; until a '
            'later start sets it aside, this enrollment wrongly reads as '
            'holding the root: $e2');
      }
      _logger.warning('Did not publish a signing root for $atSign: the record '
          'advertises a root this client did not mint, despite this mint '
          'holding the lock. $e');
      return null;
    }

    return publicKey;
  }

  /// Pushes the root private this client just published to every other fully
  /// privileged enrollment carrying a verified key package, and returns how
  /// many it reached.
  ///
  /// After the publish, so a receiver finds the root its private corresponds
  /// to. Never fails the mint: a failure is logged, and an enrollment the push
  /// missed still asks for the root at its next start, as one approved after
  /// the roster was read is conveyed it at its approval.
  Future<int> pushToFullyPrivileged(String atSign) async {
    try {
      final private = (await signingKey(atSign))?.private;
      if (private == null) {
        if (await privateHalf(atSign) != null) {
          _logger.warning('Did not push the signing root private for $atSign '
              'to any other enrollment: the record could not be read, or lists '
              'no active root this client holds. They ask for it at their next '
              'start');
        }
        return 0;
      }
      final putIn = atClient.getPreferences()?.namespace;
      if (putIn == null || putIn.isEmpty) {
        _logger.warning('Published the signing root for $atSign and pushed its '
            'private to no other enrollment: this client names no namespace '
            'to put the envelopes in, so they ask for it at their next start');
        return 0;
      }
      final roster = await (fullyPrivilegedRoster ?? _fullyPrivilegedRoster)();
      final sharing = AtClientSecretSharing.forClient(atClient);
      final secret = Secret(
          namespace: putIn, name: secretName, value: base64Encode(private));
      var pushed = 0;
      for (final to in roster) {
        try {
          await sharing.shareSecretWith(to, secret,
              inReplyTo: EnvelopeAddressing.unsolicited);
          pushed++;
        } catch (e) {
          if (e is StoppedException) rethrow;
          _logger.warning('Could not push the signing root private for '
              '$atSign to enrollment ${to.enrollmentId}; it asks for it at '
              'its next start: $e');
        }
      }
      return pushed;
    } catch (e) {
      if (e is StoppedException) rethrow;
      _logger.warning('Published the signing root for $atSign but could not '
          'push its private; the other fully privileged enrollments ask for '
          'it at their next start: $e');
      return 0;
    }
  }

  /// The key packages of this atSign's other approved, fully privileged
  /// enrollments, each verified against its `_apsk`; one that fails is named
  /// and left out, and one with none is left out silently.
  Future<List<KeyPackage>> _fullyPrivilegedRoster() async {
    final sharing = AtClientSecretSharing.forClient(atClient);
    final selfId = sharing.enrollmentId;
    final privileged = <String>{
      for (final enrollment
          in await atClient.enrollmentService!.fetchEnrollmentRequests())
        if (enrollment.enrollmentStatus == EnrollmentStatus.approved &&
            isFullyPrivileged(enrollment.namespace) &&
            enrollment.enrollmentId != null &&
            enrollment.enrollmentId != selfId)
          enrollment.enrollmentId!
    };
    final roster = <KeyPackage>[];
    for (final member in await sharing.directory
        .listForNamespace(EnrollmentConstants.enrollManageNamespace)) {
      if (!privileged.contains(member.enrollmentId)) continue;
      if (member.keyPackageStatus == KeyPackageStatus.rejected) {
        _logger.warning('Not pushing the signing root private to enrollment '
            '${member.enrollmentId}: its key package did not verify');
        continue;
      }
      final package = member.keyPackage;
      if (package != null) roster.add(package);
    }
    return roster;
  }

  /// Links this enrollment's keys to the root it just published.
  ///
  /// Swallows its own failure: the root is published and the private filed, so
  /// the next start is free to retry.
  Future<void> _anchorSelf(String atSign) async {
    try {
      await PqSigningChain(atClient).linkOwnKeys(
          AtClientSecretSharing.forClient(atClient),
          isFullyPrivileged: () async => true,
          keysIo: keysIo);
    } catch (e) {
      if (e is StoppedException) rethrow;
      _logger.warning('Minted the signing root for $atSign but could not '
          'anchor this enrollment to it; the next start retries: $e');
    }
  }

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Files [private] into `AtKeys`, with [public] as its public half when the
  /// caller has one, and returns whether **this** private — not merely some
  /// root private — is durably held and active afterwards.
  ///
  /// Passing [heldCorrespondence], the advertised entry each already-held
  /// active private corresponds to, asserts [private] is the root the record
  /// calls active and retires all of them as it is filed.
  Future<bool> store(
    String atSign,
    Uint8List private, {
    Uint8List? public,
    Map<String, ApskSigningKey>? heldCorrespondence,
  }) =>
      _store(atSign, private,
          public: public,
          heldCorrespondence: heldCorrespondence,
          throwIfUnsaved: false);

  Future<bool> _store(
    String atSign,
    Uint8List private, {
    required Uint8List? public,
    required Map<String, ApskSigningKey>? heldCorrespondence,
    required bool throwIfUnsaved,
  }) async {
    final io = keysIo;
    if (io == null) return false;
    if (io is! WrittenAtKeysIo) {
      _logger.severe('Filed the signing root for $atSign in memory only — '
          'this AtKeysIo cannot persist, and a root private that does not '
          'survive the process is no root at all');
      return false;
    }
    final superseded = <({String keyId, String? advertisedAs})>[];
    try {
      // NOTE: one read-mutate-write, not three steps — a client's start fires
      // this and the namespace-key seeding as sibling unawaited tasks, and two
      // read-then-flush pairs on one keyfile lose whichever addition flushes
      // first.
      await io.update(atSign.toAtsign(), (keys) {
        // NOTE: update may run this again on a fresh read; only the last run
        // counts.
        superseded.clear();
        final active = _activePrivates(keys).toList();
        if (active.any((m) => _sameBytes(m.bytes.bytes, private))) return false;

        if (heldCorrespondence == null && active.isNotEmpty) return false;

        if (heldCorrespondence != null) {
          for (final material in active) {
            keys.retireAtSignKey(material.keyId);
            superseded.add((
              keyId: material.keyId,
              advertisedAs: heldCorrespondence[material.keyId]?.status,
            ));
          }
        }

        final slot = _freeSlot(keys, rootKeyAlgoToken);
        final createdAt = DateTime.now().toUtc();
        keys.addKey(CryptographicMaterial(
          keyId: slot,
          role: CryptographicMaterialRole.privateSigning,
          algorithm: rootKeyAlgoToken,
          bytes: AtBytes(private),
          createdAt: createdAt,
        ));
        if (public != null) {
          keys.addKey(CryptographicMaterial(
            keyId: slot,
            role: CryptographicMaterialRole.publicVerification,
            algorithm: rootKeyAlgoToken,
            bytes: AtBytes(public),
            createdAt: createdAt,
          ));
        }
        return true;
      });
    } catch (e) {
      if (throwIfUnsaved) {
        throw AtClientException.message('the key store could not save the '
            'signing root private for $atSign: $e');
      }
      _logger.severe('Cannot store the signing root private for $atSign: $e');
      return false;
    }
    for (final entry in superseded) {
      final because = entry.advertisedAs != null
          ? 'the record advertises it as "${entry.advertisedAs}"'
          : 'it corresponds to no root the record advertises, so it is the '
              'leftover of a lost create';
      final message = 'Retired the signing root private in ${entry.keyId} for '
          '$atSign: $because, and the private just filed corresponds to the '
          'active entry';
      entry.advertisedAs != null
          ? _logger.info(message)
          : _logger.warning(message);
    }
    final keys = await _readKeys(atSign);
    return keys != null &&
        _activePrivates(keys).any((m) => _sameBytes(m.bytes.bytes, private));
  }

  /// The root private this client holds as active, or null if it holds none;
  /// of several, the one corresponding to the record's active entry.
  ///
  /// With several held, the first filed is returned when the record cannot be
  /// read or advertises no root this build can verify, and null when it lists
  /// none of them as active.
  ///
  /// Answers from the keyfile alone when it holds one, so asking whether this
  /// client holds the root costs no round trip, and it can be non-null while
  /// [signingKey], which asks the record whether that private may sign, is
  /// null.
  Future<Uint8List?> privateHalf(String atSign) async {
    final AtKeys? keys = await _readKeys(atSign);
    if (keys == null) return null;
    final material = await _signingPrivate(atSign, keys);
    return material == null ? null : Uint8List.fromList(material.bytes.bytes);
  }

  /// The root private this client signs with, together with the `kid` naming
  /// which advertised key it is — null when this client holds none, when the
  /// record lists no active root whose public half is that private's, and
  /// when the record cannot be read: a link signed with a root the record does
  /// not advertise verifies against nothing.
  ///
  /// The `kid` is the public half's filed beside the private, else that of
  /// the active root the private corresponds to.
  Future<({Uint8List private, String kid})?> signingKey(String atSign) async {
    final AtKeys? keys = await _readKeys(atSign);
    if (keys == null) return null;
    final held = _activePrivates(keys).toList();
    if (held.isEmpty) return null;
    final List<ApskSigningKey> roots;
    try {
      roots = await publishedRoots(atClient, atSign);
    } catch (e) {
      if (e is StoppedException) rethrow;
      _logger.warning('Could not read whether the signing root $atSign holds '
          'is published, so nothing is signed with it until the record can be '
          'read: $e');
      return null;
    }
    for (final material in held) {
      final private = Uint8List.fromList(material.bytes.bytes);
      final public = _filedPublicOf(keys, material);
      final listed =
          await _activeEntryFor(private, public: public, roots: roots);
      if (listed != null) {
        return (
          private: private,
          kid: public != null ? publicKeyKid(public) : listed.kid,
        );
      }
    }
    _logger.info('$atSign holds no signing root private the record lists as '
        'active, so nothing is signed with the root until the record lists one '
        'it holds');
    return null;
  }

  /// The entry in [roots] listed as active whose public half is [public] when
  /// one is filed, else whose private half is [private]; null when none is.
  static Future<ApskSigningKey?> _activeEntryFor(Uint8List private,
      {required Uint8List? public, required List<ApskSigningKey> roots}) async {
    final active = roots.where((r) => r.offeredForNewOperations);
    if (public == null) return _correspondingRoot(private, active);
    return active
        .where((r) => _sameBytes(base64Decode(r.pub), public))
        .firstOrNull;
  }

  /// The public half filed beside [material] in [keys], whatever its status,
  /// or null when none is.
  static Uint8List? _filedPublicOf(
      AtKeys keys, CryptographicMaterial material) {
    final filed = keys.getAtSignKey(
        material.keyId, CryptographicMaterialRole.publicVerification);
    return filed == null ? null : Uint8List.fromList(filed.bytes.bytes);
  }

  /// Files a root private that arrived over the substrate, if it corresponds to
  /// a root the record advertises; returns whether it was stored.
  ///
  /// Ignores anything that is not a root private, so it can be pointed at the
  /// whole arrival stream, and files nothing whose correspondence it cannot
  /// establish.
  ///
  /// False also when the published root cannot be read or the key store
  /// cannot save the private; [fileArrived] tells those apart from a refusal.
  Future<bool> file(String atSign, Secret secret) =>
      _file(atSign, secret, throwIfNotFiled: false);

  /// Files [secret] as [file] does when it is a root private, for the hook a
  /// sweep runs before it deletes the envelope the secret arrived in.
  ///
  /// Throws an [AtClientException] when the published root cannot be read or
  /// the key store cannot save the private, so the envelope is kept for the
  /// next start; a refused secret returns normally.
  @internal
  Future<void> fileArrived(String atSign, Secret secret) =>
      _file(atSign, secret, throwIfNotFiled: true);

  Future<bool> _file(String atSign, Secret secret,
      {required bool throwIfNotFiled}) async {
    if (secret.name != secretName) return false;
    final Uint8List private;
    try {
      private = base64Decode(secret.value);
    } on FormatException catch (e) {
      _logger.warning('Discarding a malformed signing root private: it is not '
          'base64 (${e.message} at ${e.offset})');
      return false;
    }

    final List<ApskSigningKey> roots;
    try {
      roots = await publishedRoots(atClient, atSign);
    } catch (e) {
      if (e is StoppedException) rethrow;
      if (throwIfNotFiled) {
        throw AtClientException.message('could not read the published signing '
            'root for $atSign, so the conveyed private was not filed: $e');
      }
      _logger.info('Cannot read the published signing root for $atSign right '
          'now, so the arriving private is not filed; it is re-requested at '
          'a later start: $e');
      return false;
    }
    if (roots.isEmpty) {
      _logger.warning('Discarding a signing root private conveyed to $atSign: '
          'the atSign publishes no root for it to correspond to');
      return false;
    }
    final matched = await _correspondingRoot(private, roots);
    if (matched == null) {
      _logger.warning('Discarding a signing root private conveyed to $atSign: '
          'it corresponds to no root the record advertises');
      return false;
    }

    // NOTE: a private matching only a retired entry is filed nowhere, even in
    // an empty keyfile: `store` would file it active, so the pull never asks.
    if (!matched.offeredForNewOperations) {
      _logger.info('Not filing a signing root private conveyed to $atSign: the '
          'record advertises it as "${matched.status}", so it can sign '
          'nothing. The pull asks again and a holder of the active root can '
          'answer');
      return false;
    }

    final stored = await _store(atSign, private,
        public: base64Decode(matched.pub),
        heldCorrespondence: await _correspondenceByKeyId(atSign, roots),
        throwIfUnsaved: throwIfNotFiled);
    if (stored) {
      _logger.info('Filed the signing root private for $atSign');
    }
    return stored;
  }

  /// For each active root slot this keyfile holds, the advertised entry it
  /// corresponds to — absent from the map when it corresponds to none.
  ///
  /// Computed before the store update rather than inside it: correspondence is
  /// an async signature probe and the update's callback is synchronous.
  Future<Map<String, ApskSigningKey>> _correspondenceByKeyId(
      String atSign, Iterable<ApskSigningKey> roots) async {
    final keys = await _readKeys(atSign);
    if (keys == null) return const {};
    final verdict = <String, ApskSigningKey>{};
    for (final material in _activePrivates(keys)) {
      final matched = await _correspondingRoot(
          Uint8List.fromList(material.bytes.bytes), roots);
      if (matched != null) verdict[material.keyId] = matched;
    }
    return verdict;
  }

  /// Asks the atSign's other enrollments for the root private when this one is
  /// entitled to hold it and does not, returning how many key packages were
  /// asked — 0 when nothing was needed or nobody could be asked.
  ///
  /// A broadcast rather than a wait: the answer arrives later as an ordinary
  /// secret that [filePendingPrivate] files at this or a later start.
  Future<int> requestPrivateIfAbsent({
    required Future<bool> Function() isFullyPrivileged,
    required PairwiseSecretSharing sharing,
    required String namespace,
  }) async {
    final atSign = atClient.getCurrentAtSign()?.toAtsign();
    if (atSign == null) return 0;

    if (await privateHalf(atSign) != null) return 0;

    // NOTE: the primary enrollment does not ask: it advertises no key
    // package, so no holder could seal the answer to it.
    if (isAtSignCredential(atClient.enrollmentId)) {
      return 0;
    }

    if (!await isFullyPrivileged()) {
      _logger.info('Not requesting the signing root for $atSign: this '
          'enrollment is not fully privileged, so it is not entitled to hold '
          'it');
      return 0;
    }

    final asked = await sharing
        .requestSecretsFromNamespace(namespace, names: [secretName]);
    _logger.info(asked == 0
        ? 'Wanted the signing root private for $atSign but found no other key '
            'package in $namespace to ask; the next start retries'
        : 'Asked $asked key package(s) in $namespace for the signing root '
            'private for $atSign; the answer is filed when it arrives');
    return asked;
  }

  /// Retires **every** held root private that corresponds to no root the
  /// record advertises, then files again as active a dead or retired one the
  /// record lists as active, and returns whether either changed the keyfile.
  ///
  /// A held private is filed again only when the record lists its root as
  /// active and no active private already corresponds to that root; one the
  /// record lists as retired, or does not list, stays as it is.
  ///
  /// Reads the record only when the keyfile holds a root private, and changes
  /// nothing when the atSign publishes no root or the record cannot be read: a
  /// private held before its record is published is the ordinary
  /// crash-recovery state, and an unreadable record is no evidence at all.
  Future<bool> reconcileHeldPrivate(String atSign) async {
    final AtKeys? keys = await _readKeys(atSign);
    if (keys == null) return false;
    if (!keys.atSignKeys.any(_isRootPrivate)) return false;

    final List<ApskSigningKey> roots;
    try {
      roots = await publishedRoots(atClient, atSign);
    } catch (e) {
      if (e is StoppedException) rethrow;
      _logger.info('Cannot check the signing root private held for $atSign '
          'against the published record right now: $e');
      return false;
    }
    if (roots.isEmpty) return false;
    final retired = await _retireUnadvertised(atSign, keys, roots);
    final adopted = await _adoptAdvertised(atSign, roots);
    return retired || adopted;
  }

  /// Files again, as active and in a new slot, a dead or retired root private
  /// whose root [roots] lists as active, when no active private already
  /// corresponds to one; returns whether it filed one.
  ///
  /// A private is matched by the public half filed beside it, as [signingKey]
  /// matches one, and only one with none filed is matched by signing.
  Future<bool> _adoptAdvertised(
      String atSign, List<ApskSigningKey> roots) async {
    final active = roots.where((r) => r.offeredForNewOperations).toList();
    if (active.isEmpty) return false;
    final keys = await _readKeys(atSign);
    if (keys == null) return false;
    final setAside = keys.atSignKeys
        .where((m) =>
            _isRootPrivate(m) &&
            (m.status == CryptographicMaterialStatus.dead ||
                m.status == CryptographicMaterialStatus.retired))
        .toList();
    if (setAside.isEmpty) return false;
    for (final held in _activePrivates(keys)) {
      if (await _activeEntryFor(Uint8List.fromList(held.bytes.bytes),
              public: _filedPublicOf(keys, held), roots: active) !=
          null) {
        return false;
      }
    }
    for (final material in setAside) {
      final private = Uint8List.fromList(material.bytes.bytes);
      final matched = await _activeEntryFor(private,
          public: _filedPublicOf(keys, material), roots: active);
      if (matched == null) continue;
      final stored = await _store(atSign, private,
          public: base64Decode(matched.pub),
          heldCorrespondence: await _correspondenceByKeyId(atSign, roots),
          throwIfUnsaved: false);
      if (stored) {
        _logger.warning('Filed again, as active, the signing root private '
            'held in ${material.keyId} as "${material.status.value}" for '
            '$atSign, because the record lists its root as active; the '
            'atSign\'s other fully privileged enrollments get it when they '
            'next start');
      }
      return stored;
    }
    return false;
  }

  /// Retires every active root private in [keys] corresponding to no entry in
  /// [roots] that still vouches for what a key did, and returns whether
  /// anything was retired.
  ///
  /// Active and retired entries both vouch, while one whose status this build
  /// cannot read does not — the same judgement `PqSigningChain`'s verifier
  /// makes about the entries it checks a signature against.
  Future<bool> _retireUnadvertised(
      String atSign, AtKeys keys, List<ApskSigningKey> roots) async {
    final vouching =
        roots.where((root) => root.vouchesForPastOperations).toList();
    // NOTE: materialised before any retire — _retireSlot writes through the
    // same store this was read from, so a lazy filter on `status == active`
    // would be re-evaluated against material it had just moved.
    final held = _activePrivates(keys).toList();
    var retired = false;
    for (final material in held) {
      if (await _correspondingRoot(
              Uint8List.fromList(material.bytes.bytes), vouching) !=
          null) {
        continue;
      }
      await _retireSlot(atSign, material.keyId);
      _logger.warning('Retired the signing root private in ${material.keyId} '
          'held for $atSign: it corresponds to no root the record advertises. '
          'This enrollment can now ask a holder for the real one');
      retired = true;
    }
    return retired;
  }

  /// Primes the held root private into [sharing]'s secret store under
  /// [namespace] so this client can answer other enrollments' pulls — serving
  /// it stays gated by
  /// [PairwiseSecretSharing.perEnrollmentSecretRequestGate] — and returns
  /// whether anything was primed.
  ///
  /// Has to run at every start: the secret store is in memory, and a restart
  /// empties it.
  Future<bool> hydrateStore(
      PairwiseSecretSharing sharing, String namespace) async {
    final atSign = atClient.getCurrentAtSign()?.toAtsign();
    if (atSign == null) return false;
    final private = await privateHalf(atSign);
    if (private == null) return false;
    await sharing.secretStore.putIfNewer(Secret(
      namespace: namespace,
      name: secretName,
      value: base64Encode(private),
    ));
    return true;
  }

  /// Files a conveyed root private waiting in the secret store, if there is one
  /// this client does not already hold, and returns whether it filed.
  ///
  /// A one-shot check of the store rather than a subscription; a private
  /// arriving later is filed as it arrives, by the client's
  /// `fileReceivedSecret` hook.
  Future<bool> filePendingPrivate(
      String atSign, Iterable<Secret> heldSecrets) async {
    final secret = heldSecrets.where((s) => s.name == secretName).firstOrNull;
    if (secret == null) return false;
    return file(atSign, secret);
  }

  /// The entry in [roots] that [private] is the private half of, or null —
  /// settling whether this is a root private for this atSign without trusting
  /// whoever supplied it.
  ///
  /// Any entry, not only the active one: mid-rotation the record advertises a
  /// successor beside its retired predecessor, and both are the atSign's own.
  static Future<ApskSigningKey?> _correspondingRoot(
      Uint8List private, Iterable<ApskSigningKey> roots) async {
    for (final root in roots) {
      if (await _corresponds(private, root)) return root;
    }
    return null;
  }

  /// Whether [private] signs something [root] verifies. Bytes of the wrong
  /// shape cannot be that root's private, so a throwing sign or verify is
  /// simply false.
  static Future<bool> _corresponds(
      Uint8List private, ApskSigningKey root) async {
    final algo = verifierFor(root.alg);
    if (algo == null) return false;
    try {
      final signature = await algo.signBytes(_probe, secretKey: private);
      return await algo.verifyBytes(_probe,
          signature: signature, publicKey: base64Decode(root.pub));
    } catch (e) {
      return false;
    }
  }

  /// The signer/verifier for [alg], or null when this build has none.
  ///
  /// Every root-link verifier comes here rather than constructing its own.
  static MlDsa65PureDartAlgo? verifierFor(SigningAlgoType alg) =>
      alg == SigningAlgoType.mldsa65 ? MlDsa65PureDartAlgo() : null;

  static final Uint8List _probe =
      Uint8List.fromList(utf8.encode('pq_signing_root correspondence probe'));

  /// Whether [id] is a root slot: [keyIdRole], any algorithm, then a generation
  /// number.
  static bool _isRootSlot(String id) => AtKeys.isRoleKeyId(id, keyIdRole);

  static bool _isRootPrivate(CryptographicMaterial material) =>
      material.role == CryptographicMaterialRole.privateSigning &&
      _isRootSlot(material.keyId);

  /// Every active root private this keyfile holds, in filed order; callers that
  /// need *the* one to sign with go through [signingKey].
  ///
  /// Must stay local and synchronous: [store] asks this inside the keyfile
  /// update's callback, where no round trip is possible.
  Iterable<CryptographicMaterial> _activePrivates(AtKeys keys) =>
      keys.atSignKeys.where((m) =>
          m.role == CryptographicMaterialRole.privateSigning &&
          m.status == CryptographicMaterialStatus.active &&
          _isRootSlot(m.keyId));

  /// The active root private this client counts as held, for possession and
  /// for priming other enrollments' pulls; [signingKey] decides what signs.
  ///
  /// A lone active private is the answer without asking the record. With
  /// several, it is the one corresponding to an **active** advertised entry:
  /// the first filed when the record cannot be read or advertises no root
  /// this build can verify, and none when the record lists none of them as
  /// active.
  Future<CryptographicMaterial?> _signingPrivate(
      String atSign, AtKeys keys) async {
    final held = _activePrivates(keys).toList();
    if (held.length <= 1) return held.firstOrNull;

    final List<ApskSigningKey> advertised;
    try {
      advertised = await publishedRoots(atClient, atSign);
    } catch (e) {
      if (e is StoppedException) rethrow;
      _logger.warning('$atSign holds ${held.length} active signing root '
          'privates and the record cannot be read to say which corresponds to '
          'its active root, so the first filed counts as held: $e');
      return held.first;
    }
    if (advertised.isEmpty) {
      _logger.warning('$atSign holds ${held.length} active signing root '
          'privates and the record advertises no root this build can verify; '
          'the first filed counts as held');
      return held.first;
    }
    final active = advertised.where((e) => e.offeredForNewOperations).toList();

    for (final entry in active) {
      for (final material in held) {
        if (await _corresponds(
            Uint8List.fromList(material.bytes.bytes), entry)) {
          return material;
        }
      }
    }
    _logger.warning('None of the ${held.length} active signing root privates '
        '$atSign holds corresponds to an active entry on the record, so none '
        'counts as held and none is offered to other enrollments');
    return null;
  }

  /// The next free slot for a root of [algorithm] — retired remains keep their
  /// generation forever, so a new private lands beside them, never over them.
  /// Generations count per algorithm rather than sharing one counter.
  String _freeSlot(AtKeys keys, CryptographicMaterialAlgorithm algorithm) =>
      '${keyIdPrefixFor(algorithm)}'
      '${keys.nextAtSignGeneration(keyIdRole, algorithm)}';

  Future<AtKeys?> _readKeys(String atSign) async {
    final io = keysIo;
    if (io == null) return null;
    try {
      return await io.read(atSign);
    } catch (e) {
      _logger.info('No signing root material readable for $atSign: $e');
      return null;
    }
  }

  /// Files both halves of a freshly minted pair under one slot, durably.
  ///
  /// Returns the slot; a null slot means the pair could not be persisted, and
  /// `overtaken` means an active root private appeared while the mint was
  /// deciding, so nothing was filed.
  Future<({String? slot, bool overtaken})> _storeFreshPair(
      String atSign, ({Uint8List publicKey, Uint8List secretKey}) pair) async {
    final io = keysIo;
    if (io == null) return (slot: null, overtaken: false);
    if (io is! WrittenAtKeysIo) {
      _logger.severe('Filed the signing root for $atSign in memory only — '
          'this AtKeysIo cannot persist, and a root private that does not '
          'survive the process is no root at all');
      return (slot: null, overtaken: false);
    }
    try {
      // NOTE: the slot is chosen inside the update — picked from a snapshot
      // read outside, a sibling could take the same free slot, and `addKey`
      // refuses a duplicate keyId.
      String? slot;
      var overtaken = false;
      await io.update(atSign.toAtsign(), (keys) {
        if (_activePrivates(keys).isNotEmpty) {
          overtaken = true;
          return false;
        }
        slot = _freeSlot(keys, rootKeyAlgoToken);
        final createdAt = DateTime.now().toUtc();
        keys.addKey(CryptographicMaterial(
          keyId: slot!,
          role: CryptographicMaterialRole.privateSigning,
          algorithm: rootKeyAlgoToken,
          bytes: AtBytes(pair.secretKey),
          createdAt: createdAt,
        ));
        keys.addKey(CryptographicMaterial(
          keyId: slot!,
          role: CryptographicMaterialRole.publicVerification,
          algorithm: rootKeyAlgoToken,
          bytes: AtBytes(pair.publicKey),
          createdAt: createdAt,
        ));
        return true;
      });
      return (slot: slot, overtaken: overtaken);
    } catch (e) {
      _logger.severe('Cannot store the signing root pair for $atSign: $e');
      return (slot: null, overtaken: false);
    }
  }

  /// Marks every material under [slot] dead and flushes. The bytes stay, so
  /// [reconcileHeldPrivate] can file them again if the record comes to list
  /// their root as active.
  Future<void> _retireSlot(String atSign, String slot) async {
    final io = keysIo;
    if (io is! WrittenAtKeysIo) return;
    await io.update(atSign.toAtsign(), (keys) {
      keys.retireAtSignKey(slot, to: CryptographicMaterialStatus.dead);
      return true;
    });
  }
}
