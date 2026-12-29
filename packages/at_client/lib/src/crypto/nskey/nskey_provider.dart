import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/src/crypto/backends/crypto_backends.dart'
    show xWingKem;
import 'package:at_client/src/crypto/crypto_seam.dart';
import 'package:at_client/src/crypto/nskey/content_key.dart';
import 'package:at_client/src/crypto/nskey/nskey_key_ring.dart'
    show NskeyKeyRing, ReadsHeldPrivates, heldOwnAfterStartUpAsk;
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show
        ckConveyanceMarker,
        mlKemNskeyCryptoProviderId,
        nskeyCryptoProviderId,
        requireRecordAtSign,
        requireRecordKid,
        requireRecordNamespace;
import 'package:at_client/src/crypto/nskey/start_up_seeding.dart'
    show StartUpSeeding;
import 'package:at_client/src/secret_sharing/algo_ids.dart'
    show SecretSharingAlgos;
import 'package:at_client/src/secret_sharing/pq_envelope.dart'
    show pqOpenFromBase64, pqSealToBase64;
import 'package:at_client/src/secret_sharing/key_package.dart' show PackageKey;
import 'package:at_client/src/signing/envelope_signature.dart' show quotedClaim;
import 'package:at_commons/at_commons.dart';

/// The provider id that conveys a content key sealed to a [keyAlgo] nskey, or
/// null for an algorithm this build cannot seal to.
String? nskeyProviderIdFor(String keyAlgo) => switch (keyAlgo) {
      SecretSharingAlgos.xWing => nskeyCryptoProviderId,
      SecretSharingAlgos.mlKem1024 => mlKemNskeyCryptoProviderId,
      _ => null,
    };

/// Which key class a CK was sealed to.
///
/// There is only one, and the field exists so a future one can be told apart on
/// a record already written. It is deliberately *not* a second provider id: an
/// alternative recipient class would still be an `at/nskey` conveyance.
///
/// The atSign-level `public:pq_signing_root@<atSign>` is **not** a member and
/// never will be. It is a signing root — ML-DSA-65, a verification key with no
/// encapsulation capability — so there is nothing to seal to it. Cold start
/// therefore has no PQ target at all, which is the design's intent rather than
/// a gap; see [NskeyProvider.encrypt].
class NskeyRecipientKind {
  /// The `(atSign, namespace)` nskey — the steady-state target for both the
  /// owner's own CKs and inbound ones.
  static const String nskey = 'nskey';
}

/// [atSign] has no published nskey for [namespace], so nothing can be sealed to
/// it under the post-quantum path.
///
/// Distinct from every other encryption failure because it is not one: nothing
/// went wrong, this client found no nskey published for the namespace. An app
/// that catches this can tell its user *"@bob hasn't enabled this yet"* instead
/// of surfacing an encryption error for a situation neither side has done
/// anything wrong in.
///
/// ⚠️ **It means "not found now", not "never published"** — it is raised only
/// after a probe that found nothing, never on the strength of a remembered
/// miss. [CryptoRuntime.isReadyFor] asks the same question ahead of composing
/// anything, and is as current as this is.
///
/// There is no post-quantum fallback to offer: the only atSign-level key is a
/// signing root, which cannot receive an encapsulation. Below
/// `PqPosture.pqActive`, `AtClientPreference.allowLegacyCryptoFallback` sends
/// such a write by the legacy path instead; at `pqActive` nothing does, since
/// a silent downgrade to RSA is what that posture refuses.
///
/// When this client's own start-up has yet to publish the key, a write waits
/// for it first, at most 30 seconds; this then says so, and a later write
/// succeeds once the key is published.
class NamespaceKeyUnavailableException extends AtEncryptionException {
  /// The atSign whose namespace key is missing — the recipient for a share, or
  /// the writer for self data.
  final String atSign;

  final String namespace;

  /// [because], when given, says why in place of the usual explanation.
  NamespaceKeyUnavailableException(this.atSign, this.namespace,
      {String? because})
      : super('$atSign has no published nskey for "$namespace" — '
            '${because ?? 'that namespace has not been used or authorised '
                'there, so there is no post-quantum key to seal a content key '
                'to'}.');
}

/// A write refused before any content key is cut: no grant of this enrollment
/// lets it write the content-key record at the level of the key it is sealed
/// to, nor at a namespace beneath that level which the value's name ends with.
/// The same for a share and for a write to this client's own atSign.
///
/// Callers receive it as it is thrown: from `put`, from a notification's
/// `NotificationResult.atClientException`, and as an `AtCollection` write's
/// failure. No legacy fallback takes it, whatever
/// `AtClientPreference.allowLegacyCryptoFallback` says.
class ContentKeyFilingRefusedException extends AtClientException {
  /// The Atsign the value is written to: a share's recipient, or this
  /// client's own.
  final String recipient;

  /// The level of the key sealed to, where the record would be filed.
  final String namespace;

  ContentKeyFilingRefusedException(
      this.recipient, this.namespace, String message)
      : super.message(message);
}

/// Layer 2 of the nskey data path: conveys a symmetric content key.
///
/// A value routed here **is** a sealed CK — the `<ckKid>.__ck.<ns>@<owner>`
/// record. [encrypt] takes the CK's base64 bytes and returns the `pqSeal`
/// envelope; [decrypt] opens it with the namespace's nskey private and
/// caches the CK, so the `at/symmetric/AES/GCM` provider can resolve it by
/// `ckKid` when the data value arrives.
///
/// Application data never passes through this provider — an nskey encapsulates
/// content keys and nothing else.
class NskeyProvider implements CryptoProvider, HandlesSelectively {
  final NskeyKeyRing keyRing;
  final ContentKeyCache cache;

  /// The key-establishment algorithm this instance conveys under. One instance
  /// per KEM, each with its own [id], so a record routes back to the one that
  /// can open it.
  final String keyAlgo;

  final AtKemAlgorithm _kem;

  NskeyProvider({
    required this.keyRing,
    required this.cache,
    this.keyAlgo = SecretSharingAlgos.xWing,
    AtKemAlgorithm? kem,
  }) : _kem = kem ?? SecretSharingAlgos.kemFor(keyAlgo) ?? xWingKem;

  /// The nskey data path is scoped to `(owner, namespace)` throughout — the key
  /// ring, the CK cache and the HPKE binding all take a namespace — so a key
  /// without one cannot be served here at all.
  ///
  /// A `local:` key is declined too, for a different reason: it never syncs and
  /// is never shared, so encrypting it under a content key that is itself
  /// conveyed by a *synced* record would make device-local state depend on a
  /// mechanism built for data that leaves the device. Local state stays on the
  /// self-encryption path.
  @override
  bool canHandle(AtKey atKey) =>
      !atKey.isLocal && atKey.namespace != null && atKey.namespace!.isNotEmpty;

  @override
  String get id => nskeyProviderIdFor(keyAlgo) ?? nskeyCryptoProviderId;

  /// The strongest `pqSeal` construction both this provider and the
  /// destination can handle, given the [suites] the destination opens, or null
  /// if there is no overlap.
  ///
  /// No overlap is a refusal, not a fallback to this build's preference: the
  /// owner would get a conveyance it cannot unwrap, and the failure would
  /// surface on their side as an AEAD error naming nothing.
  int? _sealVersionFor(List<String> suites) {
    final suite = SecretSharingAlgos.bestSuiteBetween(
        SecretSharingAlgos.openableSuitesFor(keyAlgo), suites);
    return suite == null ? null : SecretSharingAlgos.sealVersionFor(suite);
  }

  /// The label the conveyance's HPKE key schedule binds, ahead of the record's
  /// sender and namespace.
  ///
  /// Names the role and nothing else — RFC 9180 folds `suite_id` (KEM, KDF and
  /// AEAD) into every label the schedule derives, so suites stay separated
  /// without help — and it is its own constant rather than a provider id, so
  /// that renaming a routing string cannot rewrite a key schedule.
  static const String _infoLabel = 'at/nskey';

  /// Binds the HPKE key schedule to the record's sender and namespace, so an
  /// envelope sealed for one namespace cannot be opened as another's.
  static Uint8List _info(String sharedBy, String namespace) =>
      Uint8List.fromList(utf8.encode('$_infoLabel:$sharedBy:$namespace'));

  /// Seals the CK in [plaintext] into [atKey]'s conveyance record.
  ///
  /// A **sibling copy** — the sender's own record of a key it shares — arrives
  /// with `appMetadata` naming the recipient as `destination` and the level of
  /// the sender's key as `ns`; it is sealed at that level and records the scope
  /// it is filed under, since the pipeline that writes it cannot. One that also
  /// names `sealTo` is sealed to that generation of the sender's own key, whose
  /// private this client holds, instead of the one advertised; one that does
  /// not needs this client to hold the advertised generation's private.
  ///
  /// Every other record is sealed to the advertised key, this client's own
  /// atSign's included, whether or not this client holds its private.
  ///
  /// Any other record that arrives with `appMetadata` naming `ns` is sealed at
  /// that level, which the level it is filed at must be or end with: a
  /// recipient's record filed beneath the level of the recipient's key.
  @override
  Future<String> encrypt(
      CryptoContext context, AtKey atKey, String plaintext) async {
    final nskeyOwner = _nskeyOwnerOf(atKey);
    final sibling = _siblingCopyOf(atKey);
    final namespace =
        sibling?.sealNs ?? _sealedAboveOf(atKey) ?? _namespaceOf(atKey);
    final cutBy = context.atClient.enrollmentId;

    final ck = ContentKey.fromBase64(plaintext);

    final PackageKey entry;
    final List<String> suites;
    final sealTo = sibling?.sealTo;
    if (sealTo != null) {
      final held = await keyRing.heldPublic(nskeyOwner, namespace, sealTo);
      if (held == null) {
        throw NskeyPrivateNotHeldException(nskeyOwner, namespace, sealTo);
      }
      if (held.alg != keyAlgo) {
        throw SealingSchemeMismatchException('$nskeyOwner:$namespace '
            'generation $sealTo is a ${held.alg} key, and $id can only seal '
            'to $keyAlgo');
      }
      entry = held;
      suites = SecretSharingAlgos.openableSuitesFor(held.alg);
    } else {
      final advertised = await keyRing.currentPublic(nskeyOwner, namespace);
      if (advertised == null) {
        throw NamespaceKeyUnavailableException(nskeyOwner, namespace);
      }
      // NOTE: seal to the ENTRY under this provider's own KEM, never to
      // `NskeyAdvertisement.alg`/`.publicKey`/`.nskeyKid` — those answer for a
      // single entry, so on an advertisement carrying two they encapsulate to
      // the wrong key and stamp a kid the owner never looks for.
      final usable = advertised.usableFor([keyAlgo]);
      if (usable == null) {
        throw SealingSchemeMismatchException(
            '$nskeyOwner:$namespace advertises '
            '${advertised.keys.map((k) => k.alg).toSet().join(', ')}, '
            'and $id can only seal to $keyAlgo');
      }
      // NOTE: a sibling copy is sealed only to a generation this client holds,
      // so it can reopen what it shares.
      if (sibling != null) {
        final held = await heldOwnAfterStartUpAsk(
            keyRing, nskeyOwner, namespace, usable.kid,
            until: StartUpSeeding.boundFromNow());
        if (held == null) {
          throw NskeyPrivateNotHeldException(nskeyOwner, namespace, usable.kid);
        }
        entry = held;
      } else {
        entry = usable;
      }
      suites = advertised.suites;
    }
    final int? version = _sealVersionFor(suites);
    if (version == null) {
      throw SealingSchemeMismatchException(
          '$nskeyOwner:$namespace advertises a ${entry.alg} nskey opening '
          '$suites, and $id produces '
          '${SecretSharingAlgos.openableSuitesFor(keyAlgo)} — no shared '
          'construction, so nothing is sealed rather than sealing something '
          'they cannot open');
    }
    // NOTE: this binding must stay distinct from the pairwise substrate's, or
    // an envelope from one could be opened as the other's.
    final String envelope = await pqSealToBase64(
      _kem,
      entry.pubBytes,
      ck.bytes,
      info: _info(_recordOwnerOf(atKey), namespace),
      version: version,
    );

    atKey.metadata.appMetadata = AppMetadata(
      providerId: id,
      additional: {
        'recipientKind': NskeyRecipientKind.nskey,
        'ckKid': ck.ckKid,
        'nskeyKid': entry.kid,
        // NOTE: no reader can recover the namespace the nskey resolved to from
        // the wire string — AtKey.fromString cuts at the last dot, so
        // `<ckKid>.__ck.app_1.my_apps` parses back as `my_apps`.
        'ns': namespace,
        if (sibling != null) ...{
          'destination': sibling.destination,
          'ckNs': _namespaceOf(atKey),
        },
        // NOTE: only this enrollment collects the key once nothing cites it;
        // a sibling cannot tell a key about to be cited from an unused one.
        // `cutAt` keeps the cut on the record, so the key's age and grace
        // count from the cut wherever it is read, not from when it reached a
        // client's store; a restart does not resume a key stating none.
        if (cutBy != null) ...{
          'cutBy': cutBy,
          'cutAt': DateTime.now().toUtc().toIso8601String(),
        },
      },
    );

    // NOTE: cached but deliberately not made current — this runs inside the put
    // transformer, with the write still to come, so promoting a CK whose
    // conveyance never reaches storage leaves `CkManager.ensureCurrent`
    // skipping it forever. The manager promotes it once the write returns.
    cache.put(sibling?.destination ?? nskeyOwner,
        sibling == null ? _filedAtOf(atKey) : _namespaceOf(atKey), ck);

    return envelope;
  }

  @override
  Future<String> decrypt(
      CryptoContext context, AtKey atKey, String ciphertext) async {
    final nskeyOwner = _nskeyOwnerOf(atKey);
    final additional = atKey.metadata.appMetadata?.additional;
    // NOTE: the record states its own namespace, because a conveyance key
    // re-parsed from the wire mis-splits a multi-segment one — both the private
    // lookup and the HPKE binding would then be wrong.
    final sealedAt = additional?['ns'];
    if (sealedAt != null && sealedAt is! String) {
      throw AtDecryptionException('the record ${_fullNameOf(atKey)} of '
          '${atKey.sharedBy} names an ns that is not a string, so it names no '
          'level it is sealed at, and no content key is taken from it');
    }
    final namespace = requireRecordNamespace(
        sealedAt as String? ?? _namespaceOf(atKey), 'namespace');
    final filedUnder = _filingScopeOf(atKey, additional, nskeyOwner, namespace);

    final nskeyKid = additional?['nskeyKid'];
    if (nskeyKid is! String) {
      throw AtDecryptionException(
          'an $nskeyCryptoProviderId record must name the nskey generation it '
          'was sealed to in appMetadata.nskeyKid');
    }
    requireRecordKid(nskeyKid, 'nskeyKid');

    // NOTE: privateHalf may fetch a missing own private and ask for it, which
    // a read kept to local storage does not do.
    final Object ring = keyRing;
    final private = context.keepKeyLookupsLocal && ring is ReadsHeldPrivates
        ? await ring.heldPrivateHalf(nskeyOwner, namespace, nskeyKid)
        : await keyRing.privateHalf(nskeyOwner, namespace, nskeyKid,
            writtenBy: _recordOwnerOf(atKey));
    if (private == null) {
      // NOTE: the notification service parks on this type and re-drives it when
      // the private is filed, so the retry must not depend on the wording.
      throw NskeyPrivateUnavailableException(
          nskeyOwner,
          namespace,
          nskeyKid,
          'its private key has not yet been conveyed to this enrollment, or '
          'this enrollment is not authorised for the namespace');
    }

    final Uint8List ckBytes;
    try {
      ckBytes = await pqOpenFromBase64(
        _kem,
        private.bytes,
        ciphertext,
        info: _info(_recordOwnerOf(atKey), namespace),
      );
    } on PqOpenException catch (e) {
      throw AtDecryptionException('could not decapsulate the content key: $e');
    } on ArgumentError catch (e) {
      // NOTE: a stray ArgumentError must still surface as a decryption failure
      // rather than escaping as a raw error.
      throw AtDecryptionException('malformed at/nskey envelope: $e');
    }
    if (ckBytes.length != 32) {
      throw AtDecryptionException('the record ${_fullNameOf(atKey)} of '
          '${atKey.sharedBy} carries a content key of ${ckBytes.length} bytes, '
          'not 32, so no content key is taken from it');
    }

    // NOTE: cached but not made current — sync is unordered, so this conveyance
    // may be older than the CK new writes are already using.
    final ck = ContentKey(ckBytes);
    cache.put(filedUnder.owner, filedUnder.namespace, ck);
    return ck.toBase64();
  }

  /// The recipient, seal level and any held generation a sibling copy is being
  /// written with, or null for any other conveyance.
  static ({String destination, String sealNs, String? sealTo})? _siblingCopyOf(
      AtKey atKey) {
    final additional = atKey.metadata.appMetadata?.additional;
    final destination = additional?['destination'];
    if (destination == null) return null;
    if (destination is! String || _hasRecipient(atKey)) {
      throw AtEncryptionException('only a sender\'s own record can name the '
          'recipient of a content key it shares; ${atKey.sharedWith} is this '
          'record\'s recipient');
    }
    final sealTo = additional?['sealTo'];
    return (
      destination: destination,
      sealNs: additional?['ns'] as String? ?? _namespaceOf(atKey),
      sealTo: sealTo is String ? sealTo : null,
    );
  }

  /// The level a record that is not a sibling copy is to be sealed at when
  /// its `appMetadata` names one as `ns`, or null when it names none.
  ///
  /// Throws [AtEncryptionException] when that level is not the level the
  /// record is filed at, or one that level ends with after a dot.
  static String? _sealedAboveOf(AtKey atKey) {
    final sealNs = atKey.metadata.appMetadata?.additional?['ns'];
    if (sealNs == null) return null;
    final filed = _filedAtOf(atKey);
    if (sealNs is! String || !_isAtOrBeneath(filed, sealNs)) {
      throw AtEncryptionException('the record ${_fullNameOf(atKey)} is filed '
          'at $filed, so it can be sealed only at a level $filed is or ends '
          'with, not at $sealNs');
    }
    return sealNs;
  }

  /// Whose CK cache scope an opened conveyance belongs to: the recipient a
  /// sibling copy names, at the level its `ckNs` names, folded, as a value's
  /// `ckNs` is read; else the nskey owner's own, at the level the record is
  /// filed at, which is the level in its name.
  ///
  /// Throws [AtDecryptionException] naming both levels when a record that is
  /// not a sibling copy is filed at a level that is not [namespace], the one
  /// it is sealed at, and does not end with it after a dot.
  static ({String owner, String namespace}) _filingScopeOf(AtKey atKey,
      Map<String, dynamic>? additional, String nskeyOwner, String namespace) {
    final destination = additional?['destination'];
    if (destination == null) {
      final filed = _filedAtOf(atKey);
      if (!_isAtOrBeneath(filed, namespace)) {
        throw AtDecryptionException('the record ${_fullNameOf(atKey)} of '
            '${atKey.sharedBy} is filed at $filed and sealed at '
            '${quotedClaim(namespace)}, which $filed does not end with, so '
            'no content key is taken from it');
      }
      return (owner: nskeyOwner, namespace: filed);
    }
    final ckNs = additional?['ckNs'];
    if (_hasRecipient(atKey)) {
      throw AtDecryptionException('only a sender\'s own record can name the '
          'recipient of a content key it shares, and this one has a recipient, '
          '${atKey.sharedWith}');
    }
    if (destination is! String || ckNs is! String) {
      throw AtDecryptionException('a sibling copy must name the recipient and '
          'the namespace its key is filed under, as destination and ckNs');
    }
    return (
      owner: requireRecordAtSign(destination, 'destination'),
      namespace: requireRecordNamespace(ckNs, 'ckNs').toLowerCase(),
    );
  }

  static bool _hasRecipient(AtKey atKey) {
    final sharedWith = atKey.sharedWith;
    return sharedWith != null &&
        sharedWith.isNotEmpty &&
        sharedWith != atKey.sharedBy;
  }

  /// Who owns the *record* — what the HPKE `info` binds, so an envelope sealed
  /// for one sender cannot be reinterpreted as another's under the same nskey.
  static String _recordOwnerOf(AtKey atKey) {
    final owner = atKey.sharedBy;
    if (owner == null || owner.isEmpty) {
      throw AtKeyException('an at/nskey record must carry sharedBy');
    }
    return owner;
  }

  /// Whose *nskey* seals or opens it, and the CK cache's scope. On an inbound
  /// record this is the recipient, not the sender that owns the record — reading
  /// the ring by `sharedBy` is why cross-atSign reads would fail.
  static String _nskeyOwnerOf(AtKey atKey) =>
      atKey.sharedWith ?? _recordOwnerOf(atKey);

  static String _namespaceOf(AtKey atKey) {
    final namespace = atKey.namespace;
    if (namespace == null || namespace.isEmpty) {
      throw AtKeyException('an at/nskey record must carry a namespace');
    }
    return namespace;
  }

  /// `<key>.<namespace>` of [atKey], wherever the two were split.
  static String _fullNameOf(AtKey atKey) =>
      '${atKey.key}.${_namespaceOf(atKey)}';

  /// The level [atKey], a conveyance record, is filed at, folded: what
  /// follows `.__ck.` in its name, which a key re-parsed from the wire splits
  /// at its last dot instead, or its namespace for a name without one.
  static String _filedAtOf(AtKey atKey) {
    final name = _fullNameOf(atKey);
    final marker = name.indexOf(ckConveyanceMarker);
    return (marker > 0
            ? name.substring(marker + ckConveyanceMarker.length)
            : _namespaceOf(atKey))
        .toLowerCase();
  }

  /// Whether [filed] is [sealed], or a level that ends with it after a dot,
  /// folded.
  static bool _isAtOrBeneath(String filed, String sealed) {
    final level = sealed.toLowerCase();
    return filed == level || filed.endsWith('.$level');
  }
}
