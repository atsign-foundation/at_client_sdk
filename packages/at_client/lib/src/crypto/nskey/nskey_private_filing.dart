import 'dart:async' show StreamController;
import 'dart:convert' show base64Decode, utf8;
import 'dart:typed_data' show Uint8List;

import 'package:at_auth/at_auth.dart'
    show
        AtKeys,
        AtKeysSourceAbsentException,
        AtKeysIo,
        CryptographicMaterial,
        CryptographicMaterialRole,
        CryptographicMaterialStatus,
        WrittenAtKeysIo;
import 'package:at_client/src/crypto/crypto_config.dart' show FiledNskeyPrivate;
import 'package:at_client/src/crypto/nskey/nskey_key_ring.dart'
    show NskeyAdvertisement, NskeyDecapsulationKey, NskeyKeyRing, NskeySeed;
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show nskeyKeyfileIdFor, nskeyKeyfileIdPrefix, nskeySecretNamePrefix;
import 'package:at_client/src/secret_sharing/algo_ids.dart'
    show SecretSharingAlgos;
import 'package:at_client/src/secret_sharing/key_package.dart' show PackageKey;
import 'package:at_client/src/secret_sharing/pairwise_secret_sharing.dart'
    show PairwiseSecretSharing;
import 'package:at_client/src/secret_sharing/secret_store.dart' show Secret;
import 'package:at_commons/at_commons.dart'
    show AtBytes, AtClientException, StoppedException;
import 'package:at_commons/atsign.dart' show AtsignString;
import 'package:at_utils/at_logger.dart' show AtSignLogger;
import 'package:meta/meta.dart' show internal, visibleForTesting;

final _logger = AtSignLogger('NskeyPrivateFiling');

/// One private filed for a namespace: the generation it opens, its seed, the
/// algorithm it expands under, and when it was filed.
typedef FiledNskeySeed = ({
  String nskeyKid,
  NskeySeed seed,
  String keyAlgo,
  DateTime createdAt,
});

/// Moves an arriving nskey private out of the secret-sharing transit buffer
/// and into [AtKeys], where key material that must survive a restart belongs.
///
/// The substrate carries opaque secrets and knows nothing about keys; this is
/// the crypto layer recognising its own material on the way past. Filing it
/// here rather than leaving it in the `SecretStore` puts it under `AtKeysIo`'s
/// never-lose contract, which is what the rest of the crypto layer reads from.
///
/// ⛔ Filing is not at-rest protection. `FileAtKeysIo` encrypts nothing without
/// a passphrase, and typed post-quantum material is not among the four legacy
/// fields it self-encrypts, so with no passphrase this is written as plaintext
/// base64. Filing also leaves the secret in the `SecretStore`, which persists
/// to whatever backend an app supplied — see [SecretStorePersistence].
///
/// Losing an nskey private is not recoverable: every conveyance record sealed
/// to it becomes unopenable, and with it every value those content keys
/// protect. That is what separates it from a content key, which is only ever
/// a cache — a reader re-fetches any CK from its conveyance record.
class NskeyPrivateFiling {
  /// How long a pull for a conveyed nskey private waits for a holder to
  /// answer.
  ///
  /// The lower bound on how long anything holding out for that key must be
  /// willing to wait: `NotificationServiceImpl.parkTtl` is asserted to exceed
  /// it, because a park that expires first drops a notification whose key is
  /// still legitimately on its way.
  static const Duration conveyanceWait = Duration(minutes: 5);

  /// The reserved [Secret] name an nskey private arrives under:
  /// `__nskey.<nskeyKid>`, in the namespace the key belongs to.
  ///
  /// The kid is in the name and the namespace is the secret's own, which
  /// together with the receiving atSign gives the
  /// `(owner, namespace, nskeyKid)` the design keys these by. The owner is
  /// implicit: the substrate only ever moves secrets between APKAM keypairs of
  /// **one** atSign, so an arriving nskey private is always this atSign's.
  static const String secretNamePrefix = nskeySecretNamePrefix;

  /// The `AtKeys` key id a filed private is stored under. The namespace is
  /// part of it deliberately — kids are truncated hashes and are not unique
  /// across namespaces, the same reason the content-key cache is never keyed
  /// by `ckKid` alone.
  static String keyIdFor(String namespace, String nskeyKid) =>
      nskeyKeyfileIdFor(namespace.toLowerCase(), nskeyKid);

  /// What [keys] holds in [role] for `(namespace, nskeyKid)`, however the
  /// namespace was spelt when it was filed.
  static CryptographicMaterial? _materialFor(AtKeys keys, String namespace,
      String nskeyKid, CryptographicMaterialRole role) {
    final keyId = keyIdFor(namespace, nskeyKid);
    return keys.getAtSignKey(keyId, role) ??
        keys.atSignKeys
            .where((m) => m.role == role && m.keyId.toLowerCase() == keyId)
            .firstOrNull;
  }

  final AtKeysIo keysIo;
  final String atSign;

  /// The published generation for `(namespace, nskeyKid)`, consulted to check
  /// that an arriving seed corresponds to the key peers are sealing to —
  /// and to learn which KEM it is a seed for, since the seed arrives as bare
  /// bytes. With nothing published under the kid, the seed's length names the
  /// KEM.
  ///
  /// A secondary check, subordinate to the signature that already
  /// authenticated the envelope, and the only thing that catches a private
  /// that is genuinely from this atSign and simply wrong: the wrong
  /// generation, or a truncation. Filing that would leave the client believing
  /// it can open a namespace it cannot, and the failure would surface later,
  /// on data, as corruption rather than as a bad key.
  final Future<NskeyAdvertisement?> Function(String namespace, String nskeyKid)?
      publishedGeneration;

  /// How long [filedNamespaces] answers from its last read of the keyfile
  /// before reading it again.
  final Duration namespacesReadEvery;

  /// How long [filedNamespaces] answers with a failed read's error before
  /// reading the keyfile again.
  final Duration namespacesRetryEvery;

  NskeyPrivateFiling({
    required this.keysIo,
    required String atSign,
    this.publishedGeneration,
    this.namespacesReadEvery = const Duration(minutes: 1),
    this.namespacesRetryEvery = const Duration(seconds: 10),
  }) : atSign = atSign.toAtsign();

  /// A filing that checks each arriving private against the generation
  /// [atSign] publishes for its namespace, as [ring] answers it.
  ///
  /// [ring] is asked only when a private arrives, so a ring built around this
  /// filing can be the one it asks. A private whose kid the published
  /// generation does not carry is filed unchecked, as an earlier generation's
  /// is.
  factory NskeyPrivateFiling.checkedAgainst(NskeyKeyRing Function() ring,
          {required AtKeysIo keysIo, required String atSign}) =>
      NskeyPrivateFiling(
        keysIo: keysIo,
        atSign: atSign,
        publishedGeneration: (namespace, nskeyKid) async {
          final advertised =
              await ring().currentPublic(atSign.toAtsign(), namespace);
          if (advertised == null || advertised.entryWithKid(nskeyKid) == null) {
            return null;
          }
          return advertised;
        },
      );

  final StreamController<FiledNskeyPrivate> _filed =
      StreamController<FiledNskeyPrivate>.broadcast();

  /// Awaited immediately before a private is stored, so a test can hold the
  /// filing open. Null in production.
  @visibleForTesting
  Future<void> Function()? holdBeforeStore;

  /// Fires once per private filed, **after** it is stored and readable.
  ///
  /// The signal a reader that came up empty waits on. It fires at the point of
  /// filing rather than where a secret arrives, because the start-time sweep
  /// consumes secrets that were already in the inbox and a signal keyed on
  /// arrival would miss them.
  ///
  /// Broadcast, and therefore not replayed. A caller subscribes before the read
  /// it expects to fail, or it can miss the event it is waiting for.
  Stream<FiledNskeyPrivate> get privatesFiled => _filed.stream;

  /// Emitted after the material is readable, never before: a listener that
  /// re-reads on this signal must find what the signal says is there.
  void _announceFiled(String namespace, String nskeyKid) {
    _namespacesFiledSince.add(namespace);
    if (_filed.isClosed) return;
    _filed.add((owner: atSign, namespace: namespace, nskeyKid: nskeyKid));
  }

  /// The namespaces the keyfile held privates for at [filedNamespaces]'s last
  /// read that succeeded, and when its last read, failed or not, ended.
  Set<String> _namespacesOnFile = const {};
  DateTime? _namespacesReadAt;

  /// The namespaces of every private filed through this filing.
  final Set<String> _namespacesFiledSince = {};

  /// Releases the signal. A filing whose owner is gone announces to nobody.
  Future<void> close() => _filed.close();

  /// Files every conveyed nskey private waiting in the secret store. Returns
  /// how many were filed.
  ///
  /// A private that arrives later is filed as it arrives, by the client's
  /// `fileReceivedSecret` hook.
  ///
  /// The caller must have swept first. The store is in memory and its only
  /// populator is [PairwiseSecretSharing.sweepOnce], so draining it before a
  /// sweep drains nothing.
  Future<int> filePending(Iterable<Secret> heldSecrets) async {
    int filed = 0;
    for (final secret
        in heldSecrets.where((s) => s.name.startsWith(secretNamePrefix))) {
      if (await file(secret)) filed++;
    }
    return filed;
  }

  /// Files one arriving [secret] as this atSign's nskey private for its
  /// namespace. Returns whether it was stored, which it is only when its seed
  /// derives the generation its kid names.
  ///
  /// False also when the key store cannot save it; [fileArrived] tells the
  /// two apart.
  Future<bool> file(Secret secret) => _file(secret, throwIfUnsaved: false);

  /// Files [secret] as [file] does when it is an nskey private, for the hook
  /// a sweep runs before it deletes the envelope the secret arrived in.
  ///
  /// Throws an [AtClientException] when the key store cannot save it, so the
  /// envelope is kept for the next start; a refused secret returns normally.
  @internal
  Future<void> fileArrived(Secret secret) async {
    if (!secret.name.startsWith(secretNamePrefix)) return;
    await _file(secret, throwIfUnsaved: true);
  }

  Future<bool> _file(Secret secret, {required bool throwIfUnsaved}) async {
    final nskeyKid = secret.name.substring(secretNamePrefix.length);
    if (nskeyKid.isEmpty) {
      _logger.warning('Ignoring an nskey private with no kid in its name '
          '("${secret.name}"): there would be no way to tell which generation '
          'it opens');
      return false;
    }
    final NskeySeed seed;
    try {
      seed = NskeySeed(Uint8List.fromList(base64Decode(secret.value)));
    } on FormatException catch (e) {
      _logger.warning('Refusing the nskey private for ${secret.namespace}:'
          '$nskeyKid: its value is not base64 (${e.message} at ${e.offset})');
      return false;
    }
    final advertised = await _publishedFor(secret.namespace, nskeyKid);
    // NOTE: an arriving seed carries no algorithm, so the ENTRY under this kid
    // names it — never the document's own `alg`, which answers for whichever
    // entry a sender with no preference would take and would expand the seed
    // under the wrong KEM. A lookup that answers with a generation carrying no
    // entry under this kid falls back to that single-key answer; the one
    // `checkedAgainst` builds answers null instead, and with nothing published
    // to name the KEM the seed's length does.
    final entry = advertised == null
        ? null
        : (advertised.entryWithKid(nskeyKid) ??
            advertised.usableFor(SecretSharingAlgos.keyAlgos));
    final keyAlgo = entry?.alg ??
        SecretSharingAlgos.keyAlgoForSeedLength(seed.bytes.length);
    if (keyAlgo == null) {
      _logger.severe('Refusing the nskey private for ${secret.namespace}:'
          '$nskeyKid — nothing published names its KEM, and at '
          '${seed.bytes.length} bytes it is a seed for none this build has');
      return false;
    }
    if (!await _corresponds(secret.namespace, nskeyKid, seed, keyAlgo, entry)) {
      return false;
    }

    return _store(
      namespace: secret.namespace,
      nskeyKid: nskeyKid,
      seed: seed,
      keyAlgo: keyAlgo,
      createdAt: secret.createdAt,
      throwIfUnsaved: throwIfUnsaved,
    );
  }

  /// The published generation, or null when there is no lookup or it fails.
  Future<NskeyAdvertisement?> _publishedFor(
      String namespace, String nskeyKid) async {
    final lookup = publishedGeneration;
    if (lookup == null) return null;
    try {
      return await lookup(namespace, nskeyKid);
    } on StoppedException {
      rethrow;
    } catch (e) {
      _logger.info('Could not fetch the published nskey for '
          '$namespace:$nskeyKid: $e');
      return null;
    }
  }

  /// Whether [seed] derives the generation `(namespace, nskeyKid)`: the public
  /// half published under that kid or, with nothing published there, a public
  /// half whose kid is [nskeyKid].
  Future<bool> _corresponds(String namespace, String nskeyKid, NskeySeed seed,
      String keyAlgo, PackageKey? advertised) async {
    final kem = SecretSharingAlgos.kemFor(keyAlgo);
    if (kem == null) {
      _logger.severe('Refusing the nskey seed for $namespace:$nskeyKid — it '
          'is a "$keyAlgo" seed, which this build cannot expand');
      return false;
    }

    final Uint8List derived;
    try {
      derived = (await kem.keyPairFromSeed(seed.bytes)).publicKey;
    } on ArgumentError catch (e) {
      _logger.severe('Refusing the nskey seed for $namespace:$nskeyKid — it is '
          'not a valid $keyAlgo seed: $e');
      return false;
    }
    if (advertised == null) {
      final derivedKid = PackageKey.fromBytes(
              use: SecretSharingAlgos.useEnc, alg: keyAlgo, pub: derived)
          .kid;
      if (derivedKid == nskeyKid) return true;
      _logger.severe('Refusing the nskey private for $namespace:$nskeyKid — '
          'nothing is published under that kid, and the seed derives the kid '
          '$derivedKid, so it is not that generation\'s');
      return false;
    }
    if (_sameBytes(derived, advertised.pubBytes)) return true;

    _logger.severe('Refusing the nskey private for $namespace:$nskeyKid — it '
        'does not derive the published public half, so filing it would leave '
        'this client believing it can open a namespace it cannot, and the '
        'failure would surface later on data as corruption');
    return false;
  }

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Reads the key source, separating "nothing here yet" from "this process
  /// cannot read what is here".
  ///
  /// Null means a genuine absence — no key source has been written for this
  /// atSign — and every caller answers it as "holds nothing", which is the
  /// truth. Anything else is re-thrown after being logged at `severe`,
  /// because the material may well exist and be unreadable: a truncated or
  /// corrupt document, a passphrase that was not supplied, a validation
  /// refusal. Reporting that as "holds nothing" makes an unreadable keyfile
  /// indistinguishable from an empty one, and a parked notification then waits
  /// for a filing that can never arrive.
  ///
  /// `severe` and not `warning`: it is unactionable from here and permanent
  /// until somebody repairs the file.
  Future<AtKeys?> _readSourceOrNull(String context) async {
    try {
      return await keysIo.read(atSign);
    } on AtKeysSourceAbsentException {
      return null;
    } on StoppedException {
      rethrow;
    } catch (e) {
      _logger.severe('Cannot read this atSign\'s key source while looking up '
          '$context, so no nskey private can be found — the material may be '
          'present and unreadable rather than absent: $e');
      rethrow;
    }
  }

  /// The **decapsulation key** for `(namespace, nskeyKid)`, or null if this
  /// client does not hold it — expanded from the stored seed, ready for
  /// `pqOpen`.
  ///
  /// Read from `AtKeys` rather than from memory, so it survives the restart
  /// that is the whole reason for filing it there.
  Future<NskeyDecapsulationKey?> read(String namespace, String nskeyKid) async {
    // NOTE: outside the try below, deliberately — that catch names one cause,
    // "no nskey private", and a key source this process cannot read is a
    // different one.
    final keys = await _readSourceOrNull('$namespace:$nskeyKid');
    if (keys == null) return null;
    try {
      final material = _materialFor(keys, namespace, nskeyKid,
          CryptographicMaterialRole.privateDecapsulation);
      if (material == null) return null;
      final keyAlgo = _keyAlgoOf(material);
      final kem = keyAlgo == null ? null : SecretSharingAlgos.kemFor(keyAlgo);
      if (kem == null) {
        _logger.info('The nskey seed for $namespace:$nskeyKid is a '
            '"${material.algorithm}" key this build cannot expand');
        return null;
      }
      try {
        return NskeyDecapsulationKey((await kem
                .keyPairFromSeed(Uint8List.fromList(material.bytes.bytes)))
            .secretKey);
      } on ArgumentError catch (e) {
        _logger.severe('The nskey material filed for $namespace:$nskeyKid '
            'under "${material.algorithm}" is not a valid seed for it, '
            'so this namespace cannot be opened: $e');
        return null;
      }
    } catch (e) {
      _logger.finer('No nskey private for $namespace:$nskeyKid ($e)');
      return null;
    }
  }

  /// The stored **seed** for `(namespace, nskeyKid)`, or null if this client
  /// does not hold it — the form that is conveyed to other enrollments, who
  /// validate an arrival by re-deriving the published public half from it.
  /// [read] is the expanded flavour for opening; this is the durable one for
  /// conveying.
  Future<NskeySeed?> readSeed(String namespace, String nskeyKid) async {
    final keys = await _readSourceOrNull('$namespace:$nskeyKid');
    if (keys == null) return null;
    try {
      final material = _materialFor(keys, namespace, nskeyKid,
          CryptographicMaterialRole.privateDecapsulation);
      if (material == null) return null;
      return NskeySeed(Uint8List.fromList(material.bytes.bytes));
    } catch (e) {
      _logger.finer('No nskey private for $namespace:$nskeyKid ($e)');
      return null;
    }
  }

  /// The key algorithm [material]'s seed expands under, or null for a label
  /// this build does not know.
  ///
  /// The seed's length decides wherever it names a KEM, and otherwise the
  /// label: every at_client 3.15.0 prerelease up to rc5 filed a seed nothing
  /// published named as X-Wing whatever its length, and a keyfile refuses to
  /// relabel a material.
  static String? _keyAlgoOf(CryptographicMaterial material) {
    final labelled = SecretSharingAlgos.keyAlgoForMaterial(material.algorithm);
    if (labelled == null) return null;
    return SecretSharingAlgos.keyAlgoForSeedLength(
            material.bytes.bytes.length) ??
        labelled;
  }

  /// Every private filed for [namespace], with the algorithm it expands under
  /// and when it was filed; an entry under an algorithm this build cannot
  /// expand is left out, and so is one [retire] retired.
  Future<List<FiledNskeySeed>> filedFor(String namespace) async {
    final keys = await _readSourceOrNull('every private for $namespace');
    if (keys == null) return const [];
    final prefix = '$nskeyKeyfileIdPrefix${namespace.toLowerCase()}.';
    return [
      for (final material in keys.atSignKeys)
        if (material.role == CryptographicMaterialRole.privateDecapsulation &&
            material.status == CryptographicMaterialStatus.active &&
            material.keyId.toLowerCase().startsWith(prefix) &&
            !material.keyId.substring(prefix.length).contains('.'))
          if (_keyAlgoOf(material) case final keyAlgo?)
            (
              nskeyKid: material.keyId.substring(prefix.length),
              seed: NskeySeed(Uint8List.fromList(material.bytes.bytes)),
              keyAlgo: keyAlgo,
              createdAt: material.createdAt,
            )
    ];
  }

  /// The kid of every private filed for [namespace], retired ones included,
  /// whatever algorithm it expands under.
  Future<List<String>> kidsFiledFor(String namespace) async {
    final keys = await _readSourceOrNull('the privates filed for $namespace');
    if (keys == null) return const [];
    final prefix = '$nskeyKeyfileIdPrefix${namespace.toLowerCase()}.';
    return [
      for (final material in keys.atSignKeys)
        if (material.role == CryptographicMaterialRole.privateDecapsulation &&
            material.keyId.startsWith(prefix) &&
            !material.keyId.substring(prefix.length).contains('.'))
          material.keyId.substring(prefix.length)
    ];
  }

  /// Every private this keyfile holds, grouped by namespace: `{namespace:
  /// {nskeyKid: private}}`.
  ///
  /// Reads only the keyfile — no atServer round trip and no enrollment lookup —
  /// so it can run during client construction, before the services an
  /// enrollment lookup needs exist. What a holder can *answer* with is what it
  /// holds, not what it is authorised for.
  Future<Map<String, Map<String, NskeySeed>>> readAll() async {
    final AtKeys? keys;
    try {
      keys = await _readSourceOrNull('every held private');
    } catch (e) {
      // NOTE: tolerated here and nowhere else — this runs during client
      // construction, where a client that cannot be built at all is worse than
      // one that starts holding nothing, and `_readSourceOrNull` has already
      // reported the failure at `severe`.
      _logger.finer('No nskey privates held ($e)');
      return const {};
    }
    return keys == null ? const {} : _heldIn(keys, (_) => true);
  }

  /// The namespaces this atSign holds a filed private for, spelt as filed.
  ///
  /// The keyfile is read at most once every [namespacesReadEvery], so another
  /// process's filings show within that window; a call made while it is being
  /// read waits for that read. A read that fails is thrown to every call for
  /// [namespacesRetryEvery] after it, rather than answered as holding nothing,
  /// and then tried again; a keyfile that does not exist holds nothing. Every
  /// private this filing files or finds already filed is added at once.
  Future<Set<String>> filedNamespaces() async {
    final readAt = _namespacesReadAt;
    final failed = _namespacesReadFailure;
    final every = failed == null ? namespacesReadEvery : namespacesRetryEvery;
    if (readAt == null || DateTime.now().difference(readAt) >= every) {
      await (_namespacesReading ??= _readNamespaces());
    } else if (failed != null) {
      Error.throwWithStackTrace(failed.error, failed.stackTrace);
    }
    return {..._namespacesOnFile, ..._namespacesFiledSince};
  }

  Future<void>? _namespacesReading;

  /// How the last read failed, or null when it succeeded.
  ({Object error, StackTrace stackTrace})? _namespacesReadFailure;

  Future<void> _readNamespaces() async {
    try {
      final keys =
          await _readSourceOrNull('the namespaces of every held private');
      _namespacesOnFile =
          keys == null ? {} : _heldIn(keys, (_) => true).keys.toSet();
      _namespacesReadFailure = null;
      _namespacesReadAt = DateTime.now();
    } on StoppedException {
      rethrow;
    } catch (e, stackTrace) {
      _namespacesReadFailure = (error: e, stackTrace: stackTrace);
      _namespacesReadAt = DateTime.now();
      rethrow;
    } finally {
      _namespacesReading = null;
    }
  }

  /// Every private this client holds in a namespace [include] accepts, grouped
  /// as [readAll] groups them.
  ///
  /// All generations, not just the current one: data written under a
  /// superseded key is still readable, and only its own private opens it. A
  /// client given the current generation alone could read nothing written
  /// before the last rotation.
  Future<Map<String, Map<String, NskeySeed>>> readAllWhere(
      bool Function(String namespace) include) async {
    final keys = await _readSourceOrNull('every held private');
    return keys == null ? const {} : _heldIn(keys, include);
  }

  static Map<String, Map<String, NskeySeed>> _heldIn(
      AtKeys keys, bool Function(String namespace) include) {
    const prefix = nskeyKeyfileIdPrefix;
    final held = <String, Map<String, NskeySeed>>{};
    for (final material in keys.atSignKeys) {
      if (material.role != CryptographicMaterialRole.privateDecapsulation ||
          !material.keyId.startsWith(prefix)) {
        continue;
      }
      // NOTE: in `nskey.<namespace>.<kid>` the namespace may itself contain
      // dots and the kid, a truncated hash, never does — so the LAST dot is
      // the boundary.
      final rest = material.keyId.substring(prefix.length);
      final cut = rest.lastIndexOf('.');
      if (cut <= 0) continue;
      final namespace = rest.substring(0, cut);
      if (!include(namespace)) continue;
      held.putIfAbsent(namespace, () => {})[rest.substring(cut + 1)] =
          NskeySeed(Uint8List.fromList(material.bytes.bytes));
    }
    return held;
  }

  /// Retires the privates filed for [nskeyKids] in [namespace], so that
  /// [filedFor] no longer offers them; [read] and [readSeed] still return
  /// them, so what was sealed to them still opens.
  Future<void> retire(String namespace, Iterable<String> nskeyKids) async {
    final io = keysIo;
    if (io is! WrittenAtKeysIo) return;
    await io.update(atSign.toAtsign(), (keys) {
      var retired = false;
      for (final nskeyKid in nskeyKids) {
        final private = _materialFor(keys, namespace, nskeyKid,
            CryptographicMaterialRole.privateDecapsulation);
        if (private == null) continue;
        keys.retireAtSignKey(private.keyId);
        retired = true;
      }
      return retired;
    });
  }

  /// The keyfile role of the record [markRotationOwed] files beside a
  /// generation's private.
  static const CryptographicMaterialRole rotationOwedRole =
      CryptographicMaterialRole.of('nskeyRotationOwed');

  /// Records in the keyfile, in one update, that the generation of each of
  /// [nskeyKids] owes a rotation for the revocation at [revokedAt]. Returns
  /// whether the keyfile now says so for at least one of them.
  ///
  /// A kid whose private this keyfile does not hold is skipped.
  Future<bool> markRotationOwed(
      String namespace, Iterable<String> nskeyKids, DateTime revokedAt) async {
    final io = keysIo;
    if (io is! WrittenAtKeysIo) return false;
    var owed = false;
    await io.update(atSign.toAtsign(), (keys) {
      // NOTE: update may run this again on a fresh read; only the last run
      // counts.
      owed = false;
      var added = false;
      for (final nskeyKid in nskeyKids) {
        final private = _materialFor(keys, namespace, nskeyKid,
            CryptographicMaterialRole.privateDecapsulation);
        if (private == null) continue;
        owed = true;
        if (_materialFor(keys, namespace, nskeyKid, rotationOwedRole) != null) {
          continue;
        }
        keys.addKey(CryptographicMaterial(
          keyId: private.keyId,
          role: rotationOwedRole,
          algorithm: private.algorithm,
          // NOTE: never empty; a keyfile holding a material with no bytes is
          // refused whole when it is next read.
          bytes: AtBytes(utf8.encode(revokedAt.toUtc().toIso8601String())),
          createdAt: DateTime.now().toUtc(),
        ));
        added = true;
      }
      return added;
    });
    return owed;
  }

  /// Whether the keyfile records, for any of [nskeyKids], that its
  /// generation owes a rotation; see [markRotationOwed].
  Future<bool> rotationOwed(
      String namespace, Iterable<String> nskeyKids) async {
    final keys = await _readSourceOrNull('the rotations owed in $namespace');
    if (keys == null) return false;
    return nskeyKids.any((nskeyKid) =>
        _materialFor(keys, namespace, nskeyKid, rotationOwedRole) != null);
  }

  /// Stores an nskey **seed** this client either minted or was conveyed.
  ///
  /// The seed, not the decapsulation key: they are the same bytes for X-Wing
  /// but not for ML-KEM, whose decapsulation key is expanded and cannot be
  /// turned back into a public half. [read] expands it again on the way out.
  ///
  /// [keyAlgo] is stored with it as the material's algorithm, though a reader
  /// goes by the seed's length wherever that names a KEM.
  ///
  /// The minting path calls this **before publishing the public half**: a
  /// published key whose private did not survive leaves every sender sealing
  /// to something nobody can open, and no later repair recovers the data
  /// written in between.
  Future<bool> store({
    required String namespace,
    required String nskeyKid,
    required NskeySeed seed,
    String keyAlgo = SecretSharingAlgos.xWing,
    DateTime? createdAt,
  }) =>
      _store(
          namespace: namespace,
          nskeyKid: nskeyKid,
          seed: seed,
          keyAlgo: keyAlgo,
          createdAt: createdAt,
          throwIfUnsaved: false);

  Future<bool> _store({
    required String namespace,
    required String nskeyKid,
    required NskeySeed seed,
    required String keyAlgo,
    required DateTime? createdAt,
    required bool throwIfUnsaved,
  }) async {
    final hold = holdBeforeStore;
    if (hold != null) await hold();

    final materialAlgo = SecretSharingAlgos.materialAlgoFor(keyAlgo);
    if (materialAlgo == null) {
      _logger.severe('Refusing to file an nskey seed for $namespace:$nskeyKid '
          'under unknown algorithm "$keyAlgo" — it could not be expanded back '
          'into a usable key');
      return false;
    }

    final keyId = keyIdFor(namespace, nskeyKid);
    final io = keysIo;
    if (io is! WrittenAtKeysIo) {
      _logger.severe('Filed the nskey private for $namespace:$nskeyKid in '
          'memory only — this AtKeysIo cannot persist, so a restart will lose '
          'it and every value its content keys protect becomes unreadable');
      _announceFiled(namespace, nskeyKid);
      return true;
    }

    // NOTE: one read-mutate-write. Read-then-flush loses whichever of this and
    // the signing-root filing writes first — a client's start runs both as
    // sibling unawaited tasks.
    var filed = false;
    var alreadyFiled = false;
    try {
      await io.update(atSign.toAtsign(), (keys) {
        // NOTE: update may run this again on a fresh read; only the last run
        // counts.
        filed = false;
        alreadyFiled = false;
        if (_materialFor(keys, namespace, nskeyKid,
                CryptographicMaterialRole.privateDecapsulation) !=
            null) {
          alreadyFiled = true;
          return false;
        }
        keys.addKey(CryptographicMaterial(
          keyId: keyId,
          role: CryptographicMaterialRole.privateDecapsulation,
          algorithm: materialAlgo,
          bytes: AtBytes(seed.bytes),
          createdAt: createdAt ?? DateTime.now().toUtc(),
        ));
        filed = true;
        return true;
      });
    } catch (e) {
      if (throwIfUnsaved) {
        throw AtClientException.message('the key store could not save the '
            'nskey private for $namespace:$nskeyKid: $e');
      }
      _logger.severe('Cannot file the nskey private for '
          '$namespace:$nskeyKid — the key store could not save it: $e');
      return false;
    }
    if (filed) _announceFiled(namespace, nskeyKid);
    if (alreadyFiled) _namespacesFiledSince.add(namespace);
    return filed;
  }
}
