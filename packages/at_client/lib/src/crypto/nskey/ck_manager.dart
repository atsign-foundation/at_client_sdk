import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/src/client/at_client_spec.dart' show AtClient;
import 'package:at_client/src/client/request_options.dart';
import 'package:at_client/src/crypto/crypto_seam.dart';
import 'package:at_client/src/crypto/nskey/content_key.dart';
import 'package:at_client/src/crypto/nskey/nskey_key_ring.dart';
import 'package:at_client/src/crypto/nskey/nskey_provider.dart';
import 'package:at_client/src/crypto/nskey/nskey_resolver.dart';
import 'package:at_client/src/crypto/nskey/rotation_policy.dart';
import 'package:at_client/src/crypto/nskey/symmetric_aes_gcm_provider.dart';
import 'package:at_client/src/crypto/record_encryption.dart'
    show encryptRecordForPut;
import 'package:at_client/src/crypto/nskey/current_ck_pointer.dart';
import 'package:at_client/src/crypto/nskey/start_up_seeding.dart';
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show
        ckConveyanceMarker,
        ckSiblingCopyKey,
        currentCkPointerRecordName,
        parseCkConveyanceKey,
        ownerAddressedCkConveyanceKey,
        nskeyCryptoProviderId;
import 'package:at_client/src/enroll/authorised_namespaces.dart'
    show grantCovering, mayWriteIn;
import 'package:at_client/src/secret_sharing/algo_ids.dart';
import 'package:at_client/src/secret_sharing/key_package.dart' show PackageKey;
import 'package:at_commons/at_commons.dart';
import 'package:at_client/src/service/sync_service.dart';
import 'package:at_utils/at_logger.dart' show AtSignLogger;
import 'package:meta/meta.dart' show internal, visibleForTesting;

final _logger = AtSignLogger('CkManager');

/// How long a superseded content key is kept, by default, once the key that
/// replaced it was cut: the longest an atServer keeps a notification.
const Duration defaultSupersededCkGrace = Duration(days: 8);

/// Collects unused content keys once [sync] reports this client caught up,
/// with whichever manager [manager] names by then, and again at each later
/// catch-up while a pass is refused because writes arrived in between.
///
/// A service that stops first ends the wait, and nothing is collected.
Future<void> collectUnusedOnceCaughtUp(SyncService sync,
    CkManager? Function() manager, CryptoContext context) async {
  while (true) {
    try {
      await sync.waitUntilCaughtUp();
    } on StoppedException {
      return;
    }
    if (await _ranOrGaveUp(manager(), context)) return;
  }
}

/// One collection pass: false when it was refused because sync had not caught
/// up, true when it ran or failed in a way a retry would not change.
Future<bool> _ranOrGaveUp(CkManager? manager, CryptoContext context) async {
  if (manager == null) return true;
  try {
    return await manager.tryCollect(context) != null;
  } on StoppedException {
    return true;
  } catch (e) {
    _logger.warning('Could not collect unused content keys; the next start '
        'tries again: $e');
    return true;
  }
}

/// Keeps a current content key in place for each destination a client writes to.
///
/// Content keys are scoped per recipient, and minting one writes a conveyance
/// record, which cannot happen inside `encrypt` — so this runs before the put
/// pipeline starts, via [PreparesWrites.prepareForWrite].
class CkManager {
  final ContentKeyCache cache;
  final NskeyKeyRing keyRing;

  /// Finds which level of a nested namespace holds the nskey to seal to, shared
  /// with the data provider so both ends of a write agree on where it lives.
  final NskeyResolver resolver;

  /// Remembers which CK is current for each destination, so a cold write
  /// resumes it rather than cutting another. Null disables that: every cold
  /// write then mints, leaving a permanent conveyance record behind each time.
  final CurrentCkPointer? pointer;

  /// Which of a destination's advertised KEM keys this client is willing to
  /// seal to, strongest first. Defaults to everything this build can seal
  /// under; a narrowed list is a deployment choosing to refuse.
  final List<String> sealsToKeyAlgorithms;

  /// Asked, on the write path, whether the current content key should be
  /// replaced before anything else is written under it; not by the first
  /// write under a key after a restart, as [CkRotationPolicy] says.
  final CkRotationPolicy ckRotationPolicy;

  /// How long a superseded content key is kept after the key that replaced it
  /// was cut, even when nothing in local storage cites it.
  ///
  /// A recipient may still need it for something only the recipient holds: a
  /// notification it has yet to open, or its cached copy of a shared value.
  final Duration supersededCkGrace;

  /// Asked, before a content key is conveyed to a namespace key this atSign
  /// owns, whether that namespace key should be replaced first: the key the
  /// content key is sealed to, and only by a client holding its private.
  ///
  /// Null asks nothing, and the answer says whether a replacement happened, so
  /// the caller knows to re-resolve.
  Future<bool> Function(String namespace)? rotateOwnNamespaceKeyIfAsked;

  /// The client's start-up seeding, which a write that finds no namespace key
  /// waits on while it is still to come. Null waits for nothing, and files
  /// every share's content key at the level of the recipient's key.
  StartUpSeeding? startUpSeeding;

  CkManager(
      {required this.cache,
      required this.keyRing,
      NskeyResolver? resolver,
      this.sealsToKeyAlgorithms = SecretSharingAlgos.keyAlgos,
      this.ckRotationPolicy = rotateCkAfterOneYear,
      this.supersededCkGrace = defaultSupersededCkGrace,
      this.pointer = const CurrentCkPointer()})
      : resolver = resolver ??
            NskeyResolver(keyRing, sealsToKeyAlgorithms: sealsToKeyAlgorithms);

  /// Ensure `(destination, namespace)` has a current CK sealed to the
  /// destination's live nskey generation, minting and conveying one if not.
  ///
  /// The destination's advertised generation is resolved on every call — from
  /// the key ring's cache while that is fresh — and compared with the one the
  /// current CK was conveyed to: a sender never sees a recipient's
  /// decapsulation fail, so that comparison is the only way it learns of a
  /// rotation. A shared CK is also compared with the sender's own generation,
  /// since its sibling copy is sealed there: a revocation on either atSign
  /// rotates the namespace keys of that atSign the revoked enrollment held,
  /// and either generation moving cuts a fresh CK, whatever
  /// [ckRotationPolicy] would say.
  ///
  /// Cuts are serialised within this manager only: two processes of one
  /// enrollment writing at once can each cut a key, and the pointer keeps
  /// whichever was recorded last.
  ///
  /// A share is sealed to the recipient's key at the most specific level of
  /// [valueKey]'s name the recipient advertises one at
  /// ([NskeyResolver.resolveShare]), or with [sealToNamespace] at that
  /// namespace alone; what this client holds does not enter into it, and that
  /// choice does not wait for start-up. The share's content key is filed at
  /// that level, unless this enrollment's grants, as
  /// `LocalSecondary.getEnrollmentDetails` reads them, say it may not write
  /// it there, when it is filed at the most specific namespace beneath it that
  /// the enrollment holds a grant on, may write at, and the name ends with.
  /// That read waits at most [StartUpSeeding.wait]; when it does not answer in
  /// time, or fails, the content key is filed at the recipient's level, with a
  /// warning. A recipient on at_client 4.1.0-rc.1 or earlier cannot open a
  /// value whose content key is filed beneath the level of its own key, and
  /// drops it.
  /// A write to this client's own atSign with [sealToNamespace] is sealed to
  /// this atSign's key at that namespace alone, never a broader one. Without
  /// it, the write is sealed to the most specific key advertised from its
  /// start level ([NskeyResolver.startLevelOf]) upward. Every write to this
  /// client's own atSign is sealed to the key advertised, whether or not this
  /// client holds its private, and its content key is filed as a share's
  /// is.
  /// [sealToNamespace] is refused for a namespace [valueKey]'s name does not
  /// end with after a dot.
  ///
  /// Throws [ContentKeyFilingRefusedException] for a write no grant lets this
  /// enrollment file at that level or any such namespace, before a content key
  /// is cut.
  ///
  /// When a write to this client's own atSign finds no key published and
  /// [startUpSeeding] is still to seed a namespace covering [valueKey], it
  /// waits for that seeding, at most [StartUpSeeding.wait], and resolves
  /// again. It waits the same way when the key it found is broader than a
  /// namespace start-up has said it will seed covering [valueKey]. With
  /// [sealToNamespace], finding no key there, it waits for seeding only when
  /// start-up seeds exactly that namespace, and otherwise only until start-up
  /// says what it seeds.
  /// A client that does not hold the private of its own atSign's key it seals
  /// to does not resume the content key it last wrote under after a restart,
  /// and never asks for that key's rotation; nor does one whose content key
  /// is filed beneath that key's level ask for its rotation.
  ///
  /// It writes nothing to the atServer for a content key it reuses, even when
  /// that key's record is still waiting in this client's sync queue.
  ///
  /// Returns the level this write starts at, which for a share is the value's
  /// own namespace as [NskeyResolver.startLevelOf] widens it, and the level
  /// the content key it is to be sealed under is filed at, or null for a key
  /// with no owner or namespace.
  Future<({String namespace, String ckNs})?> ensureCurrent(
      CryptoContext context, AtKey valueKey,
      {bool? useRemoteAtServer, String? sealToNamespace}) async {
    final chosen = await _ensureCurrent(context, valueKey,
        useRemoteAtServer: useRemoteAtServer, sealToNamespace: sealToNamespace);
    return chosen == null
        ? null
        : (namespace: chosen.namespace, ckNs: chosen.ckNs);
  }

  /// [ensureCurrent], also returning the level of the key the write is sealed
  /// to and the kid of the content key it is to be sealed under.
  ///
  /// With [useRemoteAtServer] true, when this client's sync queue still holds
  /// an update of that key's record, it first writes the record to the
  /// atServer as stored. When that write fails it throws an
  /// [AtClientException] saying this write was not sent, with the failure's
  /// message.
  @internal
  Future<({String namespace, String ckNs, String sealNs, String ckKid})?>
      ensureCurrentKey(CryptoContext context, AtKey valueKey,
          {bool? useRemoteAtServer, String? sealToNamespace}) async {
    final chosen = await _ensureCurrent(context, valueKey,
        useRemoteAtServer: useRemoteAtServer, sealToNamespace: sealToNamespace);
    if (chosen != null && useRemoteAtServer == true) {
      await _pushQueuedConveyance(context, valueKey, chosen.ckNs, chosen.ckKid);
    }
    return chosen;
  }

  /// Whether a rotation in this manager has retired the record conveying
  /// [ckKid] at [ckNs] for [valueKey]'s owner, to delete it.
  @internal
  bool isRetired(
          AtKey valueKey, String ckNs, String ckKid) =>
      _retired.containsKey(
          SymmetricAesGcmProvider.conveyanceKeyFor(valueKey, ckKid, ckNs)
              .toString());

  /// The refusal of a write that goes straight to the atServer whose content
  /// key [ckKid] at [ckNs] a rotation retired before the write was sealed.
  @internal
  static AtEncryptionException retiredContentKey(String ckKid, String ckNs) =>
      AtEncryptionException('The content key $ckKid at $ckNs was retired by '
          'a rotation before this write was sealed, so the write was not '
          'sent; sending it again chooses a new key');

  /// How many rotations in this manager have retired each conveyance record,
  /// by name; a rotation that fails takes back its own count for each key it
  /// left current.
  ///
  /// Kept for the manager's life, one entry per key the application's own
  /// deleting rotations removed.
  final Map<String, int> _retired = {};

  /// The write to the atServer of each conveyance record under way, by name.
  final Map<String, Future<void>> _pushing = {};

  /// `owner|sealNs|nskeyKid` of each own namespace key this manager has said
  /// it seals to without holding the private.
  final Set<String> _notHeldReported = {};

  /// Writes the conveyance of [ckKid] at [ckNs] to the atServer as local
  /// storage holds it, when this client's sync queue still holds an update of
  /// it, and takes that update off the queue; a write of the same record
  /// already under way is awaited rather than repeated.
  Future<void> _pushQueuedConveyance(
      CryptoContext context, AtKey valueKey, String ckNs, String ckKid) {
    final record =
        SymmetricAesGcmProvider.conveyanceKeyFor(valueKey, ckKid, ckNs);
    final name = record.toString();
    return _pushing[name] ??=
        _pushQueued(context, record, name).whenComplete(() {
      _pushing.remove(name);
    });
  }

  Future<void> _pushQueued(
      CryptoContext context, AtKey record, String name) async {
    final local = context.atClient.getLocalSecondary();
    if (local == null) return;
    final queued = await local.readSyncQueueEntry(name);
    if (queued == null) return;
    // NOTE: a record already deleted here must not be put back on the
    // atServer.
    final stored = await local.keyStore!
        .get(name)
        .onError<KeyNotFoundException>((_, __) => null);
    if (stored == null) return;
    try {
      await context.atClient.put(
          record..metadata = stored.metaData!.toCommonsMetadata(), stored.data,
          putRequestOptions: PutRequestOptions()
            ..shouldEncrypt = false
            ..alreadyEncrypted = true
            ..useRemoteAtServer = true);
    } on AtException catch (e) {
      throw AtClientException.message(
          'The record of the content key this write cites could not be '
          'written to the atServer, so the write was not sent; sending it '
          'again writes the record again. ${e.message}',
          intent: e.intent,
          exceptionScenario: e.exceptionScenario)
        ..fromException(e);
    }
    await local.removeFromSyncQueueIfUnchanged(name, queued.seq);
    _logger.info('Wrote $name to the atServer ahead of sync, for a write '
        'that goes there straight and cites it');
  }

  Future<({String namespace, String ckNs, String sealNs, String ckKid})?>
      _ensureCurrent(CryptoContext context, AtKey valueKey,
          {bool? useRemoteAtServer, String? sealToNamespace}) async {
    final owner = valueKey.sharedWith ?? valueKey.sharedBy;
    if (owner == null || owner.isEmpty || valueKey.namespace == null) {
      if (sealToNamespace != null) {
        throw ArgumentError.value(
            sealToNamespace,
            'sealToNamespace',
            'applies only to a key with an owner and a namespace, and '
                '${valueKey.key} has ${owner == null || owner.isEmpty ? 'no owner' : 'no namespace'}');
      }
      return null;
    }
    final until = StartUpSeeding.boundFromNow();
    final holder = context.atClient.getCurrentAtSign();
    final sharing = _isShare(owner, holder);
    if (sealToNamespace != null) {
      _refuseUnlessSealable(valueKey, sealToNamespace);
    }
    final found = sharing
        ? await _shareKey(owner, valueKey, sealToNamespace)
        : sealToNamespace != null
            ? await _ownRequiredKey(holder, owner, sealToNamespace)
            : await _ownKey(holder, owner, valueKey);
    final namespace = found.namespace;
    final advertised = found.advertised;
    if (advertised == null) {
      // NOTE: failing in this pre-pass is what keeps a cold start recoverable —
      // the caller can still route the write to legacy, which it could not do
      // mid-pipeline.
      throw NamespaceKeyUnavailableException(owner, namespace);
    }
    final sealNs = advertised.namespace;
    final ckNs =
        await _filingLevel(context, valueKey, owner, sealNs, until: until);
    final chosen = (
      namespace:
          sharing ? await resolver.startLevelOf(holder, valueKey) : namespace,
      ckNs: ckNs,
    );
    ({String namespace, String ckNs, String sealNs, String ckKid}) sealingUnder(
            String ckKid) =>
        (namespace: chosen.namespace, ckNs: ckNs, sealNs: sealNs, ckKid: ckKid);
    final ownGeneration =
        await _ownGenerationHeld(context, owner, ckNs, sealNs, valueKey);
    final current = cache.current(owner, ckNs, sealedAt: sealNs);
    if (current != null &&
        cache.currentNskeyKid(owner, ckNs, sealedAt: sealNs) ==
            advertised.nskeyKid) {
      if (ownGeneration != null &&
          ownGeneration !=
              cache.currentOwnNskeyKid(owner, ckNs, sealedAt: sealNs)) {
        _logger.info('This enrollment now holds its own namespace key '
            '$ownGeneration covering $ckNs, which the content key '
            '${current.ckKid} shared with $owner is not sealed to, so a fresh '
            'one is cut');
      } else {
        // `putAsCurrent` records a cut time with every current key.
        final cutAt = cache.currentCutAt(owner, ckNs, sealedAt: sealNs)!;
        final replace = await ckRotationPolicy(CkRotationContext(
          destination: owner,
          namespace: ckNs,
          ckKid: current.ckKid,
          cutAt: cutAt,
          now: DateTime.now().toUtc(),
        ));
        if (!replace) {
          // NOTE: re-read, as a rotation may have replaced or deleted the key
          // while the policy was deciding.
          final now = cache.current(owner, ckNs, sealedAt: sealNs);
          if (now != null) return sealingUnder(now.ckKid);
        } else {
          _logger.info('The rotation policy asked for a fresh content key for '
              '$owner:$ckNs, replacing ${current.ckKid} cut at $cutAt');
        }
      }
    }

    final holdsOwnKey = !sharing &&
        await keyRing.heldPublic(owner, sealNs, advertised.nskeyKid) != null;
    // NOTE: opening an own record sealed to a key this client does not hold
    // fetches and asks the other enrollments for a private it may never be
    // sent.
    if (current == null && (sharing || holdsOwnKey)) {
      final resumed = await _resumeCurrent(context, valueKey, owner, ckNs,
          sealNs, advertised.nskeyKid, ownGeneration);
      if (resumed != null) return sealingUnder(resumed);
    }

    var target = advertised;
    final rotate = rotateOwnNamespaceKeyIfAsked;
    // NOTE: a writer that does not hold the key it seals to, or may not write
    // at its level, never replaces it, so it cannot rotate a key another
    // enrollment depends on.
    if (rotate != null && holder != null && holdsOwnKey && ckNs == sealNs) {
      if (await rotate(sealNs)) {
        // NOTE: the rotation published a new generation; sealing to the one
        // read before it would convey to a key this atSign has moved off.
        final refreshed = sealToNamespace != null
            ? await resolver.resolveAt(owner, sealNs)
            : await resolver.resolve(owner, sealNs);
        if (refreshed != null) target = refreshed;
      }
    }
    if (!sharing &&
        !holdsOwnKey &&
        _notHeldReported.add('$owner|$sealNs|${target.nskeyKid}')) {
      final enrollmentId = context.atClient.enrollmentId;
      _logger.info(
          '${enrollmentId == null ? '' : 'Enrollment $enrollmentId of '}'
          '$holder holds no private for its own namespace key '
          '${target.nskeyKid} at $sealNs, so after a restart it cannot read '
          'back what it wrote there sealed to that key unless that private '
          'reaches it');
    }

    final cut = await _cutAndConvey(
        context, valueKey, owner, ckNs, target.nskeyKid,
        sealNs: sealNs,
        keyAlgo: target.alg,
        useRemoteAtServer: useRemoteAtServer,
        replacing: current?.ckKid,
        ownGeneration: ownGeneration);
    return sealingUnder(cut.ckKid);
  }

  /// Rotates the content key for the destination [valueKey] addresses: cuts a
  /// fresh CK, conveys it, and makes it what new writes encrypt under. It is
  /// filed at the level [ensureCurrent] would file it at, which is where the
  /// superseded one it replaces was filed, and sealed at the level a write of
  /// [valueKey] naming no namespace to seal to is sealed at; a key current at
  /// another seal level under that filing level stays current.
  ///
  /// [deleteSuperseded] deletes the record carrying the old CK, and that of
  /// the CK current at every other seal level under the same filing level, so
  /// nothing can unwrap them again and data written under them becomes
  /// undecryptable by design; a write at one of those levels then cuts a
  /// fresh CK. A write prepared under one of them before the rotation and
  /// encrypted after it is refused, saying a rotation retired its key, and
  /// sending it again chooses a new one.
  /// It is off by default, because retaining that record is what lets a
  /// late-joining enrollment read history. A client that already decapsulated
  /// the old CK keeps reading until it observes the deletion. The delete comes
  /// first and a failed one throws. With [deleteSuperseded], a client
  /// with an enrollment id needs its atServer: the rotation throws before
  /// deleting anything when it cannot reach it, or cannot read a pointer it
  /// needs to learn each level's current CK; when retiring one level's
  /// pointer fails, it throws having deleted only the CKs whose pointers it
  /// retired, and a retry deletes those it retired no pointer for. A delete
  /// that fails once the pointers are retired throws, leaving that CK's
  /// remaining records and those of every CK after it, and a later rotation
  /// does not find them, since no pointer names them any more. It also waits
  /// for a write of the old CK's record to the atServer already under way for
  /// another write.
  ///
  /// Throws [ContentKeyFilingRefusedException] for a write no grant lets this
  /// enrollment file, before anything is deleted or cut, as [ensureCurrent]
  /// does.
  ///
  /// Returns the CK new writes now use.
  Future<ContentKey> rotateContentKey(
    CryptoContext context,
    AtKey valueKey, {
    bool deleteSuperseded = false,
    bool? useRemoteAtServer,
  }) async {
    final owner = valueKey.sharedWith ?? valueKey.sharedBy;
    if (owner == null || owner.isEmpty || valueKey.namespace == null) {
      throw AtKeyException(
          'cannot rotate a content key for a record with no owner or '
          'namespace: $valueKey');
    }
    final until = StartUpSeeding.boundFromNow();
    final holder = context.atClient.getCurrentAtSign();
    final sharing = _isShare(owner, holder);
    final found = sharing
        ? await _shareKey(owner, valueKey, null)
        : await _rotationOwnKey(holder, owner, valueKey);
    final advertised = found.advertised;
    if (advertised == null) {
      throw NamespaceKeyUnavailableException(owner, found.namespace);
    }
    final sealNs = advertised.namespace;
    final ckNs =
        await _filingLevel(context, valueKey, owner, sealNs, until: until);

    if (deleteSuperseded) {
      final superseded =
          await _supersededAtEveryLevel(context, valueKey, owner, ckNs);
      // NOTE: before the successor is cut. A stop or failure between the two
      // then leaves no current CK, which the next write repairs by cutting
      // one; the other order could leave the superseded record readable for
      // good.
      await _deleteConveyances(context, valueKey, owner, ckNs, superseded);
    }

    return _cutAndConvey(context, valueKey, owner, ckNs, advertised.nskeyKid,
        sealNs: sealNs,
        keyAlgo: advertised.alg,
        useRemoteAtServer: useRemoteAtServer,
        force: true);
  }

  /// Cuts a fresh CK for `(owner, ckNs)`, conveys it sealed to [nskeyKid], and
  /// promotes it to current.
  ///
  /// [replacing] is the CK the caller found current, or null when it found
  /// none. A cut queued behind another that already replaced it, with a key
  /// sealed to [nskeyKid] whose sibling copy rests on [ownGeneration] where
  /// the caller holds one, returns that key instead of cutting a second one,
  /// unless [force] asks for a fresh one regardless.
  ///
  /// [sealNs] is the level of the key [nskeyKid] names, which [ckNs], the
  /// level the key is filed at, is or ends with.
  Future<ContentKey> _cutAndConvey(
    CryptoContext context,
    AtKey valueKey,
    String owner,
    String ckNs,
    String nskeyKid, {
    required String sealNs,
    required String keyAlgo,
    bool? useRemoteAtServer,
    String? replacing,
    String? ownGeneration,
    bool force = false,
  }) async {
    return _inTurn(() async {
      final current = cache.current(owner, ckNs, sealedAt: sealNs);
      if (!force &&
          current != null &&
          current.ckKid != replacing &&
          cache.currentNskeyKid(owner, ckNs, sealedAt: sealNs) == nskeyKid &&
          (ownGeneration == null ||
              cache.currentOwnNskeyKid(owner, ckNs, sealedAt: sealNs) ==
                  ownGeneration)) {
        return current;
      }
      return _cutAndConveyInTurn(context, valueKey, owner, ckNs, nskeyKid,
          sealNs: sealNs,
          keyAlgo: keyAlgo,
          useRemoteAtServer: useRemoteAtServer);
    });
  }

  Future<ContentKey> _cutAndConveyInTurn(
    CryptoContext context,
    AtKey valueKey,
    String owner,
    String ckNs,
    String nskeyKid, {
    required String sealNs,
    required String keyAlgo,
    bool? useRemoteAtServer,
  }) async {
    // NOTE: this must not recurse — the conveyance write routes to at/nskey,
    // which asks for no preparation of its own.
    final ck = ContentKey(_freshKeyBytes());
    final record =
        SymmetricAesGcmProvider.conveyanceKeyFor(valueKey, ck.ckKid, ckNs);
    final providerId = nskeyProviderIdFor(keyAlgo) ?? nskeyCryptoProviderId;
    // NOTE: the value about to be written cites this record, so it must not
    // outrun it — a remote-only value with a local-first conveyance reaches
    // the recipient before its key does.
    final route = useRemoteAtServer ?? false;
    if (ckNs == sealNs) {
      await context.atClient.put(record, ck.toBase64(),
          putRequestOptions: PutRequestOptions()
            ..cryptoProviderId = providerId
            ..useRemoteAtServer = route);
    } else {
      // NOTE: sealed before the put, because the put pipeline replaces the
      // appMetadata that names the level the record is sealed at.
      record.metadata.appMetadata =
          AppMetadata(providerId: providerId, additional: {'ns': sealNs});
      final sealed = await _seal(context, record, ck);
      await context.atClient.put(record, sealed,
          putRequestOptions: PutRequestOptions()
            ..shouldEncrypt = false
            ..alreadyEncrypted = true
            ..useRemoteAtServer = route);
    }
    final ownNskeyKid = await _conveySiblingCopy(
        context, valueKey, owner, ckNs, sealNs, ck,
        useRemoteAtServer: useRemoteAtServer ?? false);

    // NOTE: promoted only once the record is durable — a failed conveyance left
    // as the current key would make every later value cite a CK never sent.
    final replaced = cache.current(owner, ckNs, sealedAt: sealNs) != null;
    cache.putAsCurrent(owner, ckNs, ck, nskeyKid,
        ownNskeyKid: ownNskeyKid, sealedAt: sealNs);
    await pointer?.write(context.atClient, owner, ckNs, ck.ckKid, nskeyKid,
        sealNs: sealNs, ownNskeyKid: ownNskeyKid);
    // NOTE: queued behind this cut and not awaited, so the write it serves is
    // not held up by a pass over local storage.
    if (replaced) unawaited(_collectAfterReplacing(context));
    return ck;
  }

  /// Collects now, or at the next sync that leaves this client caught up when
  /// the cut's own writes are still waiting to push.
  Future<void> _collectAfterReplacing(CryptoContext context) async {
    if (await _ranOrGaveUp(this, context)) return;
    final SyncService sync;
    try {
      sync = context.atClient.syncService;
    } on StateError {
      return;
    } on StoppedException {
      return;
    }
    await collectUnusedOnceCaughtUp(sync, () => this, context);
  }

  /// Deletes the conveyances of every content key this enrollment cut that is
  /// neither current nor cited by a record in local storage, and was
  /// superseded at least [supersededCkGrace] ago, and returns how many keys
  /// went.
  ///
  /// A key is superseded when this enrollment cuts the next key for the same
  /// destination and namespace; one with no successor counts from its own cut.
  /// Each conveyance records when its key was cut (`cutAt`), which the grace
  /// counts from; one that names its cutter and states no `cutAt` is never
  /// collected. A key still inside its grace goes at a later start or
  /// replacement.
  ///
  /// Asks local storage only where it answers completely — the client keeps
  /// one, no `syncRegex` narrows it, and sync has caught up — and otherwise
  /// deletes nothing; the passes the SDK runs itself, at a start and after a
  /// replacement, try again at the next sync that catches up. A client with no
  /// enrollment id names no cutter on what it conveys, so it deletes nothing.
  Future<int> collectUnused(CryptoContext context) async =>
      await tryCollect(context) ?? 0;

  /// [collectUnused], answering null when it was refused because sync had not
  /// caught up, the one refusal a later pass can overcome; a pass that does not
  /// look for another reason answers 0, as [collectUnused] does.
  ///
  /// Passes run one at a time, and one asked for while another waits to start
  /// joins it. A pass checks sync and scans local storage without holding up
  /// cuts, and takes their turn only to delete.
  ///
  /// Visible so a test can tell a pass sync refused from one that answered.
  @visibleForTesting
  Future<int?> tryCollect(CryptoContext context) {
    final waiting = _waitingPass;
    if (waiting != null) return waiting;
    final pass = _collecting.then((_) {
      _waitingPass = null;
      return _collectUnused(context);
    });
    _waitingPass = pass;
    _collecting = pass.then((_) {}, onError: (_) {});
    return pass;
  }

  /// The pass waiting to start, which a pass asked for meanwhile joins.
  Future<int?>? _waitingPass;

  /// Completes once every pass begun here so far has finished.
  Future<void> _collecting = Future<void>.value();

  Future<int?> _collectUnused(CryptoContext context) async {
    final atClient = context.atClient;
    final me = atClient.getCurrentAtSign()?.toLowerCase();
    final enrollmentId = atClient.enrollmentId;
    final store = atClient.getLocalSecondary()?.keyStore;
    if (me == null || enrollmentId == null || store == null) return 0;
    final partial = await _whyLocalStorageIsPartial(atClient);
    if (partial != null) {
      _logger.info('Not collecting unused content keys for $me: '
          '${partial.why}');
      return partial.transient ? null : 0;
    }

    final now = DateTime.now();
    final cut = <String, List<({String key, Map<String, dynamic> about})>>{};
    final cutAt = <String, DateTime>{};
    final current = <String>{...cache.currentKids};
    final cited = <String>{};
    await for (final key in await store.getKeys()) {
      final lower = key.toLowerCase();
      if (!lower.endsWith(me)) continue;
      if (lower.startsWith('$currentCkPointerRecordName.')) {
        if (_isOwnPointer(lower, me, enrollmentId)) {
          final ckKid = _ckKidIn((await store.get(key))?.data);
          if (ckKid != null) current.add(ckKid);
        }
        continue;
      }
      final meta = await store.getMeta(key);
      final about = meta?.appMetadata?.additional;
      final ckKid = about?['ckKid'];
      if (ckKid is! String) continue;
      if (!key.contains(ckConveyanceMarker)) {
        cited.add(ckKid);
      } else if (about!['cutBy'] == enrollmentId) {
        final at = _cutAtOf(about);
        if (at == null) continue;
        (cut[ckKid] ??= []).add((key: key, about: about));
        final earliest = cutAt[ckKid];
        if (earliest == null || at.isBefore(earliest)) cutAt[ckKid] = at;
      }
    }
    final supersededAt = _supersededAt(cut, cutAt);
    cut.removeWhere((ckKid, _) =>
        current.contains(ckKid) ||
        cited.contains(ckKid) ||
        now.difference(supersededAt[ckKid]!) < supersededCkGrace);
    if (cut.isEmpty) return 0;
    return _inTurn(() => _deleteUnlessCurrent(context, cut));
  }

  /// Deletes each of [cut]'s records and evicts its key, unless the key is
  /// current now or this enrollment's pointer for its scope and seal level
  /// names it, and returns how many keys went.
  ///
  /// Runs in turn, where no cut is half done, so a key a cut conveyed while
  /// the scan ran is current by now. Deletes from local storage, whatever the
  /// app's preference, and sync carries them to the atServer.
  Future<int> _deleteUnlessCurrent(CryptoContext context,
      Map<String, List<({String key, Map<String, dynamic> about})>> cut) async {
    final current = cache.currentKids;
    final kept = <String>{};
    for (final MapEntry(key: ckKid, value: records) in cut.entries) {
      final scope = _scopeOf(records.first.key, records.first.about);
      if (current.contains(ckKid) ||
          (scope != null &&
              await _pointerNames(
                  context, scope, _sealedAtOf(records, scope.ckNs), ckKid))) {
        kept.add(ckKid);
      }
    }
    cut.removeWhere((ckKid, _) => kept.contains(ckKid));

    for (final MapEntry(key: ckKid, value: records) in cut.entries) {
      for (final record in records) {
        await context.atClient.delete(AtKey.fromString(record.key),
            deleteRequestOptions: DeleteRequestOptions()
              ..useRemoteAtServer = false);
        final scope = _scopeOf(record.key, record.about);
        if (scope != null) cache.evict(scope.owner, scope.ckNs, ckKid);
      }
    }
    if (cut.isNotEmpty) {
      _logger.info('Collected ${cut.length} content key(s) '
          '${context.atClient.enrollmentId} cut and nothing cites any more: '
          '${cut.keys.join(', ')}');
    }
    return cut.length;
  }

  /// Whether this enrollment's pointer for [scope] at [sealNs], read from
  /// local storage, names [ckKid].
  Future<bool> _pointerNames(CryptoContext context,
      ({String owner, String ckNs}) scope, String sealNs, String ckKid) async {
    final key = pointer?.keyFor(context.atClient, scope.owner, scope.ckNs,
        sealNs: sealNs);
    final store = context.atClient.getLocalSecondary()?.keyStore;
    if (key == null || store == null) return false;
    return _ckKidIn((await store.get(key.toString()))?.data) == ckKid;
  }

  /// [ck] encrypted for a put of [record] with the provider the record names.
  static Future<String> _seal(
      CryptoContext context, AtKey record, ContentKey ck) {
    // NOTE: the key source is read from the client, since [context] may have
    // been built without one.
    final client = context.atClient;
    return encryptRecordForPut(
        CryptoContext(atClient: client, atKeysIo: client.atKeysIo),
        record,
        ck.toBase64(),
        legacy: null);
  }

  /// Whether the folded record name [lower] is in [enrollmentId]'s reserved
  /// namespace of [me].
  static bool _isOwnPointer(String lower, String me, String enrollmentId) =>
      lower.endsWith(
          '.$enrollmentId.${EnrollmentConstants.perEnrollmentApproved}$me');

  /// Why local storage cannot answer "does any record cite this key?"
  /// completely, and whether a later pass might, or null when it can.
  static Future<({String why, bool transient})?> _whyLocalStorageIsPartial(
      AtClient atClient) async {
    final syncRegex = atClient.getPreferences()?.syncRegex;
    if (syncRegex != null && syncRegex.isNotEmpty) {
      return (
        why: 'syncRegex "$syncRegex" narrows what local storage holds',
        transient: false
      );
    }
    try {
      if (!await atClient.syncService.isInSync()) {
        return (why: 'sync has not caught up', transient: true);
      }
    } on StoppedException {
      rethrow;
    } catch (e) {
      return (
        why: 'could not ask whether sync has caught up: $e',
        transient: true
      );
    }
    return null;
  }

  static String? _ckKidIn(String? pointer) {
    if (pointer == null) return null;
    try {
      final ckKid = jsonDecode(pointer)['ckKid'];
      return ckKid is String ? ckKid : null;
    } on FormatException {
      return null;
    }
  }

  /// When a conveyance says its key was cut, or null when it does not say.
  static DateTime? _cutAtOf(Map<String, dynamic>? about) {
    final cutAt = about?['cutAt'];
    return cutAt is String ? DateTime.tryParse(cutAt) : null;
  }

  /// When each of [cut] was superseded: the cut of the next key for the same
  /// scope and seal level, or its own cut when it has no successor.
  static Map<String, DateTime> _supersededAt(
      Map<String, List<({String key, Map<String, dynamic> about})>> cut,
      Map<String, DateTime> cutAt) {
    final byScope = <String, List<String>>{};
    for (final MapEntry(key: ckKid, value: records) in cut.entries) {
      final record = records.first;
      final scope = _scopeOf(record.key, record.about);
      final scopeId = scope == null
          ? ckKid
          : '${scope.owner}|${scope.ckNs}|${_sealedAtOf(records, scope.ckNs)}';
      (byScope[scopeId] ??= []).add(ckKid);
    }
    final supersededAt = <String, DateTime>{};
    for (final kids in byScope.values) {
      kids.sort((a, b) => cutAt[a]!.compareTo(cutAt[b]!));
      for (var i = 0; i < kids.length; i++) {
        supersededAt[kids[i]] = cutAt[kids[i < kids.length - 1 ? i + 1 : i]]!;
      }
    }
    return supersededAt;
  }

  /// The level [records], one key's conveyances, say it is sealed at: the
  /// `ns` of the one that is not a sibling copy, whose `ns` is the sender's
  /// own level, or [ckNs] when none says.
  static String _sealedAtOf(
      List<({String key, Map<String, dynamic> about})> records, String ckNs) {
    for (final record in records) {
      final ns = record.about['ns'];
      if (record.about['destination'] == null && ns is String) {
        return ns.toLowerCase();
      }
    }
    return ckNs;
  }

  /// The CK cache scope a conveyance record filed its key under.
  static ({String owner, String ckNs})? _scopeOf(
      String key, Map<String, dynamic> about) {
    final destination = about['destination'];
    final ckNs = about['ckNs'];
    if (destination is String && ckNs is String) {
      return (owner: destination, ckNs: ckNs);
    }
    final parsed = parseCkConveyanceKey(key);
    return parsed == null
        ? null
        : (owner: parsed.nskeyOwner, ckNs: parsed.ckNs);
  }

  Future<void> _turn = Future<void>.value();

  /// Completes once every cut and collection begun here so far has finished.
  @visibleForTesting
  Future<void> get idle async {
    await _collecting;
    await _turn;
  }

  /// Runs [work] once every cut and collection delete already begun here has
  /// finished, so a collection never deletes a key conveyed but not yet
  /// current.
  Future<T> _inTurn<T>(Future<T> Function() work) {
    final result = _turn.then((_) => work());
    _turn = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// The key a rotation of [valueKey]'s content key in this client's own
  /// atSign [owner] is sealed to, found from its start level with no wait.
  Future<({String namespace, ResolvedNskey? advertised})> _rotationOwnKey(
      String? holder, String owner, AtKey valueKey) async {
    final namespace = await resolver.startLevelOf(holder, valueKey);
    return (
      namespace: namespace,
      advertised: await resolver.resolve(owner, namespace)
    );
  }

  /// Whether a write whose owner is [owner], by a client of [holder], is a
  /// share: the owner is another atSign.
  static bool _isShare(String owner, String? holder) =>
      holder != null && owner.toAtsign() != holder.toAtsign();

  /// Throws unless [sealToNamespace] can apply to a write of [valueKey], whose
  /// key's name must end with it after a dot.
  static void _refuseUnlessSealable(AtKey valueKey, String sealToNamespace) {
    if (!NskeyResolver.shareLevelsOf(valueKey)
        .contains(sealToNamespace.toLowerCase())) {
      throw ArgumentError.value(
          sealToNamespace,
          'sealToNamespace',
          'is not a namespace the name ${valueKey.key}.${valueKey.namespace} '
              'ends with');
    }
  }

  /// The recipient's key a share of [valueKey] to [owner] is sealed to, and
  /// the level its search started at: [sealToNamespace] alone when set, the
  /// most specific level of the key's name otherwise.
  Future<({String namespace, ResolvedNskey? advertised})> _shareKey(
      String owner, AtKey valueKey, String? sealToNamespace) async {
    if (sealToNamespace != null) {
      final namespace = sealToNamespace.toLowerCase();
      return (
        namespace: namespace,
        advertised: await resolver.resolveRequired(owner, namespace)
      );
    }
    final levels = NskeyResolver.shareLevelsOf(valueKey);
    return (
      namespace:
          levels.isEmpty ? valueKey.namespace!.toLowerCase() : levels.first,
      advertised: await resolver.resolveShare(owner, valueKey)
    );
  }

  /// Stands in for a content key's id when asking, before the key is cut,
  /// whether its record may be written: an id carries no dot, so it changes
  /// neither the namespace the atServer reads from the name nor which grant
  /// the name ends with.
  static const String _anyCkKid = '0000000000000000';

  /// The level a write of [valueKey] to [owner], sealed to [owner]'s key at
  /// [sealNs], files its content key at: [sealNs] when this enrollment may
  /// write the record there, else the most specific namespace
  /// beneath [sealNs] that this enrollment holds a grant on and may write in,
  /// as start-up decides what it seeds, that [valueKey]'s name ends with, and
  /// at which it may write the record.
  ///
  /// A grant's namespace, never a level of the name beneath it, so a writer
  /// keeps one content key per recipient per grant, and the key start-up
  /// seeded at that grant seals its own copy at exactly the level the copy is
  /// filed at; a value with an item or session label beneath the grant files
  /// there too.
  ///
  /// Decided from this enrollment's grants as [_ownGrants] reads them, named
  /// as the atServer holds them, and for the record, whose name is folded, as
  /// the atServer decides a write, by the first grant the record's name ends
  /// with. A reserved namespace is never one. It needs start-up seeding
  /// (`AtClientPreference.seedNamespaceKeys`): with none, this is [sealNs],
  /// where the atServer refuses a narrow share's record. It is [sealNs] too
  /// for the primary enrollment (`*:rw`), and, with a warning, when the
  /// grants cannot be read by [until].
  ///
  /// Throws [ContentKeyFilingRefusedException] when no such namespace lets this
  /// enrollment write the record, before any content key is cut.
  Future<String> _filingLevel(
      CryptoContext context, AtKey valueKey, String owner, String sealNs,
      {required DateTime until}) async {
    if (startUpSeeding == null) return sealNs;
    final holder = context.atClient.getCurrentAtSign();
    final name = '${valueKey.key}.${valueKey.namespace}';
    final grants = await _ownGrants(context, name, owner, sealNs, until);
    if (grants == null) return sealNs;
    bool mayWriteAt(String level) =>
        grantCovering(
                grants,
                SymmetricAesGcmProvider.conveyanceKeyFor(
                        valueKey, _anyCkKid, level)
                    .toString())
            ?.access
            .contains('w') ??
        false;
    if (mayWriteAt(sealNs)) return sealNs;
    final folded = name.toLowerCase();
    String? filing;
    for (final namespace in grants.keys) {
      if (!NskeyResolver.isReserved(namespace) &&
          namespace.endsWith('.$sealNs') &&
          folded.endsWith('.$namespace') &&
          (filing == null || namespace.length > filing.length) &&
          mayWriteIn(grants, namespace) &&
          mayWriteAt(namespace)) {
        filing = namespace;
      }
    }
    if (filing != null) return filing;
    throw ContentKeyFilingRefusedException(
        owner,
        sealNs,
        'enrollment ${context.atClient.enrollmentId} '
        'of $holder holds no grant that lets it write the content key for '
        '$name, written to $owner, at $sealNs or at a namespace beneath it '
        'that the name ends with, so the write is refused before a content '
        'key is cut');
  }

  /// This enrollment's grants as `LocalSecondary.getEnrollmentDetails` reads
  /// them, the read the client's own write check shares, each named as the
  /// atServer holds it; null for the primary enrollment (`*:rw`) and for a
  /// record that names none. When the read fails, or has not answered by
  /// [until], this logs a warning and answers null, so the write of [name]
  /// to [owner] files its content key at [sealNs]. A stop is not caught.
  Future<Map<String, String>?> _ownGrants(CryptoContext context, String name,
      String owner, String sealNs, DateTime until) async {
    final local = context.atClient.getLocalSecondary();
    if (local == null) return null;
    final Map<String, dynamic>? grants;
    try {
      grants = (await local
              .getEnrollmentDetails()
              .timeout(until.difference(DateTime.now())))
          ?.namespace;
    } on StoppedException {
      rethrow;
    } on Exception catch (e) {
      _logger.warning('${context.atClient.getCurrentAtSign()} files the '
          'content key for $name, written to $owner, at $sealNs, because '
          'the grants of enrollment ${context.atClient.enrollmentId} could '
          'not be read, so the atServer refuses the write if that enrollment '
          'may not write there: $e');
      return null;
    }
    if (grants == null || grants.isEmpty) return null;
    return {
      for (final MapEntry(key: grant, value: access) in grants.entries)
        grant: '$access'
    };
  }

  /// This client's own atSign [owner]'s key at exactly [sealToNamespace], for
  /// a write that requires it, and that namespace as the level it starts at.
  ///
  /// Asked of the key ring each time, never from a remembered miss. Waits for
  /// [startUpSeeding] only when start-up seeds exactly that namespace, never
  /// for a broader one, whose seeding publishes nothing there.
  Future<({String namespace, ResolvedNskey? advertised})> _ownRequiredKey(
      String? holder, String owner, String sealToNamespace) async {
    final namespace = sealToNamespace.toLowerCase();
    // NOTE: read before the lookup, so a seeding that ends during it is
    // looked for again rather than missed.
    final seeding = startUpSeeding?.isFinished == false;
    var advertised = await resolver.resolveAt(owner, namespace);
    if (advertised != null || !seeding || holder == null) {
      _refuseIfStartUpFailed(owner, namespace, advertised);
      return (namespace: namespace, advertised: advertised);
    }
    TimeoutException? waitedOut;
    try {
      if (!await startUpSeeding!.seedsExactly(namespace)) {
        _refuseIfStartUpFailed(owner, namespace, null);
        return (namespace: namespace, advertised: null);
      }
    } on TimeoutException catch (e) {
      waitedOut = e;
    }
    advertised = await resolver.resolveAt(owner, namespace);
    _refuseIfStartUpFailed(owner, namespace, advertised);
    if (advertised == null && waitedOut != null) {
      final seconds = waitedOut.duration?.inSeconds;
      throw NamespaceKeyUnavailableException(owner, namespace,
          because: waitedOut.message == null
              ? 'this client\'s start-up had not said which namespaces it '
                  'publishes $seconds seconds after the write began waiting'
              : 'this client\'s start-up has not yet published it, $seconds '
                  'seconds after the write began waiting; a later write '
                  'succeeds once it is published');
    }
    return (namespace: namespace, advertised: advertised);
  }

  /// Throws, carrying start-up's reason, when nothing is [advertised] at
  /// [namespace] and start-up could not publish it.
  void _refuseIfStartUpFailed(
      String owner, String namespace, ResolvedNskey? advertised) {
    if (advertised != null) return;
    final failure = startUpSeeding?.failureFor(namespace);
    if (failure != null) {
      throw NamespaceKeyUnavailableException(owner, namespace,
          because: 'this client\'s start-up could not publish it: $failure');
    }
  }

  /// The key a write of [valueKey] to this client's own atSign [owner] is
  /// sealed to, and the level its search started at, after waiting for
  /// [startUpSeeding] as [ensureCurrent] describes.
  Future<({String namespace, ResolvedNskey? advertised})> _ownKey(
      String? holder, String owner, AtKey valueKey) async {
    // NOTE: read before the search, so a seeding that ends during it is
    // searched for again rather than missed.
    final seeding = startUpSeeding?.isFinished == false;
    var namespace = await resolver.startLevelOf(holder, valueKey);

    var advertised = await resolver.resolve(owner, namespace);
    if (advertised == null) {
      final waited = seeding
          ? await _afterStartUpSeeding(holder, valueKey, namespace)
          : null;
      if (waited != null) {
        namespace = await resolver.startLevelOf(holder, valueKey);
        advertised = await resolver.resolve(owner, namespace);
        if (advertised == null) {
          final failure = startUpSeeding?.failureFor(waited.covering);
          if (failure != null) {
            throw NamespaceKeyUnavailableException(owner, waited.covering,
                because: 'this client\'s start-up could not publish it: '
                    '$failure');
          }
          if (waited.timedOut) {
            throw NamespaceKeyUnavailableException(owner, waited.covering,
                because: 'this client\'s start-up has not yet published it, '
                    '${waited.waited?.inSeconds} seconds after the write '
                    'began waiting; a later write succeeds once it is '
                    'published');
          }
        }
      } else {
        final failure = startUpSeeding?.failureFor(namespace);
        if (failure != null) {
          throw NamespaceKeyUnavailableException(owner, namespace,
              because: 'this client\'s start-up could not publish it: '
                  '$failure');
        }
      }
    } else if (seeding &&
        await _seedingBeyond(holder, valueKey, advertised.namespace)) {
      namespace = await resolver.startLevelOf(holder, valueKey);
      advertised = await resolver.resolve(owner, namespace);
    }
    return (namespace: namespace, advertised: advertised);
  }

  /// The namespace [startUpSeeding] seeds that covers [valueKey], once its
  /// seeding step has finished or [StartUpSeeding.wait] has passed, or null
  /// at once when it seeds none. `timedOut` says the wait passed first, after
  /// `waited`.
  Future<({String covering, bool timedOut, Duration? waited})?>
      _afterStartUpSeeding(
          String? holder, AtKey valueKey, String namespace) async {
    final seeding = startUpSeeding;
    if (seeding == null || holder == null) return null;
    try {
      final covering =
          await seeding.covering('${valueKey.key}.${valueKey.namespace}');
      return covering == null
          ? null
          : (covering: covering, timedOut: false, waited: null);
    } on TimeoutException catch (e) {
      return (
        covering: e.message ?? namespace,
        timedOut: true,
        waited: e.duration
      );
    }
  }

  /// Whether [startUpSeeding] was still to seed a namespace that covers
  /// [valueKey] more specifically than [found], and has since finished or run
  /// out of time, so the write resolves again.
  Future<bool> _seedingBeyond(
      String? holder, AtKey valueKey, String found) async {
    final seeding = startUpSeeding;
    if (seeding == null || holder == null) return false;
    try {
      return await seeding.coveringBeyond(
              '${valueKey.key}.${valueKey.namespace}', found) !=
          null;
    } on TimeoutException {
      return true;
    }
  }

  /// The level [sender]'s copy of a key it shares in [valueKey] is sealed
  /// at: the most specific namespace it holds a namespace private for that
  /// the key's whole name ends with after a dot, never a reserved one, or
  /// null when it holds none.
  ///
  /// Read from the namespaces this enrollment holds, so it asks nothing of the
  /// atServer.
  Future<String?> _ownLevel(String sender, AtKey valueKey) async {
    final name = '${valueKey.key}.${valueKey.namespace}'.toLowerCase();
    String? level;
    for (final held in await keyRing.heldNamespaces(sender)) {
      final namespace = held.toLowerCase();
      if (NskeyResolver.isReserved(namespace)) continue;
      if (name.endsWith('.$namespace') &&
          (level == null || namespace.length > level.length)) {
        level = namespace;
      }
    }
    return level;
  }

  /// The level [sender]'s copy of a key it shares in [valueKey], filed at
  /// [ckNs], is sealed at: exactly [ckNs] when [ckNs] is beneath [sealNs],
  /// the level of the recipient's key, since this enrollment may not write
  /// at [sealNs] and start-up seeds its own key at [ckNs]; else
  /// [_ownLevel].
  Future<String?> _copyLevel(
          String sender, AtKey valueKey, String ckNs, String sealNs) async =>
      ckNs == sealNs ? await _ownLevel(sender, valueKey) : ckNs;

  /// Whether a key at [level] covers [ckNs]: is it, or a namespace it ends
  /// with after a dot.
  static bool _covers(String level, String ckNs) =>
      ckNs == level || ckNs.endsWith('.$level');

  /// The sender's own nskey generation at the level its copy of a CK shared
  /// with [destination], filed at [ckNs] and sealed to the recipient's key at
  /// [sealNs], is sealed at ([_copyLevel]) that the CK should now rest on:
  /// the advertised one, once this enrollment holds its private.
  ///
  /// Null for a CK that is not shared, when the sender holds no level covering
  /// both, and while the advertised generation's private has not reached this
  /// enrollment; a null never replaces a CK. Asking for the private is what
  /// pulls a generation this enrollment missed from its sibling enrollments.
  Future<String?> _ownGenerationHeld(CryptoContext context, String destination,
      String ckNs, String sealNs, AtKey valueKey) async {
    final sender = context.atClient.getCurrentAtSign();
    if (sender == null || !_isShare(destination, sender)) return null;
    try {
      final level = await _copyLevel(sender, valueKey, ckNs, sealNs);
      if (level == null || !_covers(level, ckNs)) return null;
      final own = await resolver.resolveAt(sender, level);
      if (own == null) return null;
      final held =
          await keyRing.privateHalf(sender, own.namespace, own.nskeyKid);
      return held == null ? null : own.nskeyKid;
    } on StoppedException {
      rethrow;
    } catch (e) {
      _logger.info('Could not tell which of its own namespace keys covering '
          '$ckNs $sender holds, so the content key it shares with '
          '$destination there is kept: $e');
      return null;
    }
  }

  /// Conveys [ck], shared with [destination], a second time — to this atSign's
  /// own key at the level [_copyLevel] gives — so its other enrollments, and
  /// this one after a restart, can open it, and returns the own generation it
  /// was sealed to.
  ///
  /// Sealed here and written as it is, because the put pipeline replaces the
  /// `appMetadata` that names the recipient; the record keeps [ckNs], the
  /// level the CK is filed at, in its name, and its `ns` names the level it
  /// was sealed to. [sealNs] is the level of the recipient's key. Nothing is
  /// minted for it. The share goes without a copy, and this returns null,
  /// while this client's start-up has yet to publish the key the copy is
  /// sealed to, when no namespace it holds covers [valueKey], and, for a CK
  /// filed at [sealNs], when [sealNs] is broader than this client's own
  /// level. While the advertised generation's private has not reached this
  /// enrollment, the copy is sealed to the generation its keys in [ckNs]
  /// already rest on, or goes without one when none is recorded.
  Future<String?> _conveySiblingCopy(CryptoContext context, AtKey valueKey,
      String destination, String ckNs, String sealNs, ContentKey ck,
      {required bool useRemoteAtServer}) async {
    final sender = context.atClient.getCurrentAtSign();
    if (sender == null || !_isShare(destination, sender)) return null;
    final name = '${valueKey.key}.${valueKey.namespace}';
    final String? level;
    try {
      level = await _copyLevel(sender, valueKey, ckNs, sealNs);
    } on StoppedException {
      rethrow;
    } catch (e) {
      _logger.warning('Could not read which namespace keys $sender holds, so '
          'the content key ${ck.ckKid} shared with $destination has no sibling '
          'copy: $e');
      return null;
    }
    if (level == null) {
      _logger.warning(startUpSeeding?.isFinished == false
          ? '$sender\'s start-up has not yet published a namespace key '
              'covering $name, so the content key ${ck.ckKid} shared with '
              '$destination goes without a sibling copy; the first share after '
              'it has gets a fresh key with one'
          : 'No namespace key $sender holds covers $name, so the content key '
              '${ck.ckKid} shared with $destination has no sibling copy: no '
              'other enrollment of $sender can open what it shares, and this '
              'one cuts a fresh key after a restart');
      return null;
    }
    if (!_covers(level, ckNs)) {
      _logger.warning('$destination\'s key for $name is at $sealNs, broader '
          'than $sender\'s own level $level, and the content key ${ck.ckKid} '
          'shared with $destination is filed at $ckNs, so it has no sibling '
          'copy: no other enrollment of $sender can open what it shares, and '
          'this one cuts a fresh key after a restart');
      return null;
    }
    final own = await resolver.resolveAt(sender, level);
    if (own == null) {
      _logger.warning(ckNs == sealNs
          ? '$sender holds a namespace private for $level and advertises no '
              'key there, so the content key ${ck.ckKid} shared with '
              '$destination has no sibling copy'
          : startUpSeeding?.isFinished == false
              ? '$sender\'s start-up has not yet published its namespace key '
                  'at $level, where the content key ${ck.ckKid} shared with '
                  '$destination is filed, so it goes without a sibling copy; '
                  'the first share after it has gets a fresh key with one'
              : '$sender advertises no namespace key at $level, where the '
                  'content key ${ck.ckKid} shared with $destination is filed, '
                  'so it has no sibling copy: no other enrollment of $sender '
                  'can open what it shares, and this one cuts a fresh key '
                  'after a restart');
      return null;
    }
    var alg = own.alg;
    String? sealTo;
    if (await keyRing.privateHalf(sender, own.namespace, own.nskeyKid) ==
        null) {
      final held = await _recordedOwnGeneration(
          context, sender, destination, ckNs, sealNs, own.namespace);
      if (held == null) {
        _logger.warning('$sender holds no private for its namespace key '
            '${own.nskeyKid} covering $ckNs yet, and none of its content keys '
            'there rests on another, so the content key ${ck.ckKid} shared '
            'with $destination has no sibling copy until a fresh one is cut '
            'once that private arrives');
        return null;
      }
      _logger.info('$sender holds no private for its advertised namespace '
          'key ${own.nskeyKid} covering $ckNs yet, so the sibling copy of the '
          'content key ${ck.ckKid} shared with $destination is sealed to its '
          'generation ${held.kid}');
      alg = held.alg;
      sealTo = held.kid;
    }
    final key = ckSiblingCopyKey(sender: sender, ckKid: ck.ckKid, ckNs: ckNs)
      ..metadata.appMetadata = AppMetadata(
          providerId: nskeyProviderIdFor(alg) ?? nskeyCryptoProviderId,
          additional: {
            'destination': destination,
            'ns': own.namespace,
            if (sealTo != null) 'sealTo': sealTo,
          });
    final sealed = await _seal(context, key, ck);
    await context.atClient.put(key, sealed,
        putRequestOptions: PutRequestOptions()
          ..shouldEncrypt = false
          ..alreadyEncrypted = true
          ..useRemoteAtServer = useRemoteAtServer);
    return key.metadata.appMetadata?.additional?['nskeyKid'] as String?;
  }

  /// The public half of the own generation this enrollment's content keys in
  /// [ckNs] already rest on and whose private it holds: the one toward
  /// [destination] first, from the cache or the pointer for its key sealed
  /// at [sealNs], then any other.
  Future<PackageKey?> _recordedOwnGeneration(
      CryptoContext context,
      String sender,
      String destination,
      String ckNs,
      String sealNs,
      String ownNs) async {
    final candidates = <String>{
      if (cache.currentOwnNskeyKid(destination, ckNs, sealedAt: sealNs)
          case final kid?)
        kid,
      ...cache.currentOwnNskeyKidsIn(ckNs),
      if ((await _remembered(context, destination, ckNs, sealNs))?.ownNskeyKid
          case final kid?)
        kid,
    };
    for (final kid in candidates) {
      final held = await keyRing.heldPublic(sender, ownNs, kid);
      if (held != null) return held;
    }
    return null;
  }

  /// The CK current at each seal level under [ckNs] for [owner], by kid, with
  /// the level it is sealed at and whether a pointer at the filing level's
  /// own name names it for a level above it.
  ///
  /// The pointers are read as well as the cache, because the process that
  /// cut a CK may have been a different one. The pointer at the filing
  /// level's own name may be one at_client 4.1.0-rc.2 to 4.2.0 wrote for a
  /// key sealed above it, so it is read once, and its key taken only at the
  /// level the record conveying it says: at the filing level when it says no
  /// other, and at a level above where the atServer answers that the
  /// pointer for that level does not exist.
  ///
  /// Throws, naming the pointer, when a pointer it needs cannot be read.
  Future<Map<String, ({String sealNs, bool atFilingLevelsName})>>
      _supersededAtEveryLevel(CryptoContext context, AtKey valueKey,
          String owner, String ckNs) async {
    final superseded = <String, ({String sealNs, bool atFilingLevelsName})>{};
    final pointer = this.pointer;
    ({CurrentCk ck, String sealedAt})? filingLevels;
    var filingLevelsRead = false;
    Future<({CurrentCk ck, String sealedAt})?> readFilingLevels() async {
      if (filingLevelsRead) return filingLevels;
      final found =
          await _readOrThrow(context, pointer!, owner, ckNs, sealNs: ckNs);
      filingLevelsRead = true;
      final ck = found.ck;
      if (ck == null) return null;
      return filingLevels = (
        ck: ck,
        sealedAt:
            await _conveyanceSealedAt(context, valueKey, ckNs, ck.ckKid) ??
                ckNs,
      );
    }

    for (final level in NskeyResolver.candidates(ckNs)) {
      var found = cache.current(owner, ckNs, sealedAt: level)?.ckKid;
      var atFilingLevelsName = false;
      if (found != null && level != ckNs && pointer != null) {
        atFilingLevelsName = (await readFilingLevels())?.ck.ckKid == found;
      } else if (found == null && pointer != null) {
        if (level == ckNs) {
          final named = await readFilingLevels();
          if (named?.sealedAt == ckNs) found = named!.ck.ckKid;
        } else {
          final own =
              await _readOrThrow(context, pointer, owner, ckNs, sealNs: level);
          found = own.ck?.ckKid;
          if (own.absent) {
            final named = await readFilingLevels();
            if (named?.sealedAt == level) {
              found = named!.ck.ckKid;
              atFilingLevelsName = true;
            }
          }
        }
      }
      if (found != null) {
        superseded.putIfAbsent(found,
            () => (sealNs: level, atFilingLevelsName: atFilingLevelsName));
      }
    }
    return superseded;
  }

  /// [pointer]'s record for `(owner, ckNs)` at [sealNs], throwing when it
  /// could not be read.
  Future<({CurrentCk? ck, bool absent, Object? failure})> _readOrThrow(
      CryptoContext context,
      CurrentCkPointer pointer,
      String owner,
      String ckNs,
      {required String sealNs}) async {
    final found =
        await pointer.readRecord(context.atClient, owner, ckNs, sealNs: sealNs);
    final failure = found.failure;
    if (failure != null) {
      throw AtClientException.message('Could not read the current content '
          'key pointer for $owner:$ckNs sealed at $sealNs, so nothing was '
          'deleted or rotated: $failure');
    }
    return found;
  }

  /// Deletes the conveyance records carrying each CK in [superseded] — for a
  /// shared key, the recipient's and the sibling copy, for an own key, its one
  /// name and the name at_client 4.0 to 4.2 may have filed it under — drops
  /// each from this client's cache, and retires this enrollment's pointer for
  /// `(owner, ckNs)` at each key's seal level, and the one at the filing
  /// level's own name where that names a key sealed above it.
  ///
  /// Neither half is sufficient alone: the deletion stops anyone unwrapping the
  /// CK again, the eviction stops this client using the copy it already has.
  /// Every key is marked retired and every pointer retired before anything is
  /// evicted or deleted. A failure to retire a pointer throws, having evicted
  /// and deleted the keys whose pointers it retired and kept them marked, and
  /// left every other key current and unmarked. Another enrollment of this atSign evicts when it syncs the
  /// recipient's record going, whose name carries the recipient's scope.
  Future<void> _deleteConveyances(
      CryptoContext context,
      AtKey valueKey,
      String owner,
      String ckNs,
      Map<String, ({String sealNs, bool atFilingLevelsName})>
          superseded) async {
    String nameOf(String ckKid) =>
        SymmetricAesGcmProvider.conveyanceKeyFor(valueKey, ckKid, ckNs)
            .toString();
    for (final ckKid in superseded.keys) {
      _retired.update(nameOf(ckKid), (n) => n + 1, ifAbsent: () => 1);
    }
    final retired = <String>{};
    try {
      for (final MapEntry(key: ckKid, value: at) in superseded.entries) {
        await pointer?.retire(context.atClient, owner, ckNs, sealNs: at.sealNs);
        if (at.atFilingLevelsName) {
          await pointer?.retire(context.atClient, owner, ckNs, sealNs: ckNs);
        }
        retired.add(ckKid);
      }
    } catch (_) {
      for (final ckKid in superseded.keys) {
        if (retired.contains(ckKid)) continue;
        final name = nameOf(ckKid);
        if (_retired.update(name, (n) => n - 1) == 0) _retired.remove(name);
      }
      // NOTE: a key whose pointer is retired is named by nothing any more, so
      // a retried rotation cannot find it; it is deleted now or never.
      await _evictAndDelete(context, valueKey, owner, ckNs, retired);
      rethrow;
    }
    await _evictAndDelete(context, valueKey, owner, ckNs, superseded.keys);
  }

  /// Drops each CK in [ckKids] from this client's cache, then deletes the
  /// conveyance records carrying it.
  Future<void> _evictAndDelete(CryptoContext context, AtKey valueKey,
      String owner, String ckNs, Iterable<String> ckKids) async {
    for (final ckKid in ckKids) {
      cache.evict(owner, ckNs, ckKid);
    }
    for (final ckKid in ckKids) {
      final record =
          SymmetricAesGcmProvider.conveyanceKeyFor(valueKey, ckKid, ckNs);
      // NOTE: a write of this record to the atServer still under way must
      // land before its delete is queued, or sync can send the delete first.
      await _pushing[record.toString()]?.then((_) {}, onError: (Object _) {});
      await context.atClient.delete(record);
      final ownerAddressed =
          ownerAddressedCkConveyanceKey(valueKey, ckKid, ckNs);
      if (ownerAddressed != null) {
        await context.atClient.delete(ownerAddressed);
      }
      final sender = context.atClient.getCurrentAtSign();
      if (sender != null && owner != sender) {
        await context.atClient
            .delete(ckSiblingCopyKey(sender: sender, ckKid: ckKid, ckNs: ckNs));
      }
    }
  }

  /// The CK this enrollment's pointer for `(owner, ckNs)` at [sealNs] names,
  /// or, where the atServer answers that no pointer for [sealNs] above [ckNs]
  /// exists, the one at the filing level's own name, which at_client
  /// 4.1.0-rc.2 to 4.2.0 wrote whatever level its key was sealed at.
  ///
  /// It may name a key sealed at another level; a resume tells them apart by
  /// its generation.
  Future<CurrentCk?> _remembered(
      CryptoContext context, String owner, String ckNs, String sealNs) async {
    final pointer = this.pointer;
    if (pointer == null) return null;
    final own =
        await pointer.readRecord(context.atClient, owner, ckNs, sealNs: sealNs);
    if (sealNs == ckNs || !own.absent) return own.ck;
    return pointer.read(context.atClient, owner, ckNs, sealNs: ckNs);
  }

  /// The level the record conveying [ckKid] at [ckNs] for [valueKey] says it
  /// is sealed at: its `ns`, or [ckNs] for one naming none; null when the
  /// record is not found or cannot be read.
  Future<String?> _conveyanceSealedAt(
      CryptoContext context, AtKey valueKey, String ckNs, String ckKid) async {
    final record =
        SymmetricAesGcmProvider.conveyanceKeyFor(valueKey, ckKid, ckNs);
    for (final remote in const [false, true]) {
      try {
        final meta = await context.atClient.getMeta(record,
            getRequestOptions: GetRequestOptions()..useRemoteAtServer = remote);
        if (meta == null) continue;
        final ns = meta.appMetadata?.additional?['ns'];
        return ns is String ? ns.toLowerCase() : ckNs;
      } on StoppedException {
        rethrow;
      } on Exception catch (e) {
        _logger.finer('Could not read which level $record is sealed at '
            '(remote: $remote): $e');
      }
    }
    return null;
  }

  /// Re-adopts the CK this sender was last writing under for `(owner, ckNs)`
  /// sealed at [sealNs], as current for keys sealed there,
  /// if the pointer names one, it is still sealed to [nskeyKid], and its
  /// sibling copy rests on [ownGeneration] whenever that is known.
  ///
  /// Returns the kid of the CK the cache now holds as current, or null when it
  /// resumed none. A pointer to a stale generation is ignored rather than
  /// repaired, so a fresh CK gets cut, and so is a pointer with no
  /// `ownNskeyKid` field, or one naming a key a rotation in this process has
  /// retired.
  ///
  /// The key's cut time is the `cutAt` its conveyance states; a key whose
  /// conveyance states none is not resumed, so a fresh one is cut.
  Future<String?> _resumeCurrent(
      CryptoContext context,
      AtKey valueKey,
      String owner,
      String ckNs,
      String sealNs,
      String nskeyKid,
      String? ownGeneration) async {
    final remembered = await _remembered(context, owner, ckNs, sealNs);
    if (remembered == null ||
        remembered.nskeyKid != nskeyKid ||
        !remembered.ownRecorded ||
        (ownGeneration != null && remembered.ownNskeyKid != ownGeneration)) {
      return null;
    }

    // NOTE: reading the conveyance record routes back through the at/nskey
    // provider, which decapsulates and caches the CK as a side effect. The
    // atServer is asked when local storage has nothing, which is all an
    // ephemeral store ever has.
    final record = SymmetricAesGcmProvider.openableConveyanceKeyFor(
        valueKey, remembered.ckKid, ckNs, context.atClient.getCurrentAtSign());
    DateTime? cutAt;
    for (final remote in const [false, true]) {
      try {
        final read = await context.atClient.get(record,
            getRequestOptions: GetRequestOptions()..useRemoteAtServer = remote);
        cutAt = _cutAtOf(read.metadata?.appMetadata?.additional);
        if (cutAt == null) {
          _logger.info('Not resuming content key ${remembered.ckKid} for '
              '$owner:$ckNs: $record states no cutAt, so a fresh key is cut');
        }
        break;
      } on StoppedException {
        rethrow;
      } catch (e) {
        _logger.info('Could not open $record to resume content key '
            '${remembered.ckKid} for $owner:$ckNs (remote: $remote): $e');
      }
    }
    if (cutAt == null) return null;

    final resumed = cache.get(owner, ckNs, remembered.ckKid);
    if (resumed == null || isRetired(valueKey, ckNs, resumed.ckKid)) {
      return null;
    }
    cache.putAsCurrent(owner, ckNs, resumed, nskeyKid,
        ownNskeyKid: remembered.ownNskeyKid, cutAt: cutAt, sealedAt: sealNs);
    return resumed.ckKid;
  }

  static Uint8List _freshKeyBytes() =>
      Uint8List.fromList(base64Decode(AESKey.generate(32).key));
}
