import 'package:at_auth/at_auth.dart' show AtKeysIo;
import 'package:at_client/src/client/at_client_spec.dart';
import 'package:at_client/src/crypto/era_defaults.dart';
import 'package:at_client/src/crypto/legacy_crypto_provider_id.dart';
import 'package:at_client/src/crypto/nskey/ck_manager.dart';
import 'package:at_client/src/crypto/nskey/content_key.dart';
import 'package:at_client/src/crypto/nskey/nskey_key_ring.dart';
import 'package:at_client/src/crypto/nskey/nskey_provider.dart';
import 'package:at_client/src/crypto/nskey/rotation_policy.dart';
import 'package:at_client/src/crypto/nskey/nskey_records.dart'
    show symmetricAesGcmCryptoProviderId;
import 'package:at_client/src/crypto/nskey/symmetric_aes_gcm_provider.dart';
import 'package:at_client/src/secret_sharing/algo_ids.dart'
    show SecretSharingAlgos;
import 'package:at_commons/at_commons.dart';
import 'package:meta/meta.dart' show internal, visibleForTesting;

/// A write refused because it would have been encrypted with the legacy
/// provider and this client sets
/// `AtClientPreference.disallowLegacyEncryption`.
class LegacyEncryptionRefusedException extends AtEncryptionException {
  /// The [AtKey.key] of the refused write.
  final String key;

  LegacyEncryptionRefusedException(this.key, String reason)
      : super('refusing to encrypt $key with the legacy provider: $reason. '
            'This client sets disallowLegacyEncryption, so a destination no '
            'post-quantum scheme can reach is refused rather than written in '
            'one that can be harvested now and opened later.');
}

/// A record sealed to an nskey generation whose private half this client does
/// not hold, so it cannot be opened now.
///
/// A retry can succeed once the private is filed, and the notification service
/// holds such a notification for a while to retry it. An enrollment whose
/// grants do not cover the namespace is never conveyed the private.
class NskeyPrivateUnavailableException extends AtDecryptionException {
  /// The Atsign whose namespace key this is, which need not be the reader's.
  final String owner;
  final String namespace;

  /// Identifies the generation the record was sealed to.
  final String nskeyKid;

  NskeyPrivateUnavailableException(
      this.owner, this.namespace, this.nskeyKid, String reason)
      : super('no nskey private held for $owner:$namespace generation '
            '$nskeyKid — $reason');
}

/// This client cannot seal the sibling copy of a content key it shares, which
/// is its own record of that key, because it does not hold the private half of
/// its Atsign's nskey generation [nskeyKid].
///
/// A sibling copy is sealed only to a generation this client can reopen.
/// Neither `put` nor `notify` falls back to legacy encryption on this refusal,
/// whatever `AtClientPreference.allowLegacyCryptoFallback` says, and a later
/// write can succeed once the private is filed.
class NskeyPrivateNotHeldException extends AtEncryptionException {
  final String atSign;
  final String namespace;
  final String nskeyKid;

  NskeyPrivateNotHeldException(this.atSign, this.namespace, this.nskeyKid)
      : super('the private key for $atSign:$namespace generation $nskeyKid '
            'has not yet been conveyed to this enrollment');
}

/// A write that cannot be sealed as asked.
///
/// Thrown when the provider its caller named cannot handle the key; when the
/// destination advertises no key under an algorithm the provider or this client
/// seals to, or none opening a seal construction the provider produces; or when
/// the generation a sender's own record names is a key of another algorithm.
/// Asking whether a destination is ready ([ReportsReadiness.isReadyFor]) can
/// throw it too.
class SealingSchemeMismatchException extends AtEncryptionException {
  SealingSchemeMismatchException(super.message);
}

/// Identifies one filed nskey private, as [SignalsPrivateFiling] reports it.
typedef FiledNskeyPrivate = ({String owner, String namespace, String nskeyKid});

/// Implemented by an [NskeyKeyRing] that can say when a private half arrives,
/// so that what was waiting for it can be retried.
abstract interface class SignalsPrivateFiling {
  /// Fires once per private half filed, however it arrived, after it is stored
  /// and readable.
  ///
  /// Broadcast, so a late subscriber misses earlier events.
  Stream<FiledNskeyPrivate> get privatesFiled;
}

/// Selects and configures the crypto providers for an [AtClient].
class CryptoConfig {
  /// The provider an encrypted put or notification uses when it names neither a
  /// `cryptoProviderId` nor a `sealToNamespace`.
  ///
  /// A key this provider declines goes to the legacy provider, as
  /// [HandlesSelectively] describes.
  final String defaultProviderId;

  /// The providers the SDK resolves against, besides the built-in legacy one.
  ///
  /// One instance serves every client whose preference holds this config, so a
  /// provider holding per-client state needs a config of its own per client.
  final List<CryptoProvider> providers;

  /// The namespace key ring the providers share, or null.
  ///
  /// The SDK retries a notification waiting for a private only on a
  /// [SignalsPrivateFiling] signal from this ring.
  final NskeyKeyRing? keyRing;

  /// Asked on the write path whether to replace a destination's content key for
  /// a namespace, independently of [nskeyRotationPolicy].
  ///
  /// The [CryptoConfig.nskey] and [CryptoConfig.readsNskeyWritesLegacy]
  /// factories hand it to their [CkManager]; on a hand-built config the SDK
  /// does not read it. Defaults to [rotateCkAfterOneYear].
  final CkRotationPolicy ckRotationPolicy;

  /// How long a superseded content key is kept after its replacement was cut,
  /// even when nothing in local storage cites it.
  ///
  /// Reaches a [CkManager] as [ckRotationPolicy] does. Defaults to
  /// [defaultSupersededCkGrace], the longest an atServer keeps a notification,
  /// so that a recipient can still open one sent just before a rotation.
  final Duration supersededCkGrace;

  /// Asked whether a namespace key this Atsign owns should be replaced.
  ///
  /// After a replacement, each content key still in use that was conveyed to
  /// the replaced namespace key is replaced in turn, at a later write by its
  /// writer. Defaults to [rotateNskeyAfterOneYear].
  final NskeyRotationPolicy nskeyRotationPolicy;

  const CryptoConfig({
    required this.defaultProviderId,
    this.providers = const [],
    this.keyRing,
    this.ckRotationPolicy = rotateCkAfterOneYear,
    this.supersededCkGrace = defaultSupersededCkGrace,
    this.nskeyRotationPolicy = rotateNskeyAfterOneYear,
  });

  /// Only the built-in legacy provider: a client on this config reads no
  /// post-quantum data.
  ///
  /// It is the era default at `PqPosture.legacy`, the default posture.
  const CryptoConfig.legacy()
      : defaultProviderId = legacyCryptoProviderId,
        providers = const [],
        keyRing = null,
        ckRotationPolicy = rotateCkAfterOneYear,
        supersededCkGrace = defaultSupersededCkGrace,
        nskeyRotationPolicy = rotateNskeyAfterOneYear;

  /// The default of `AtClientPreference.crypto`: the app has named no config.
  ///
  /// [forClient] resolves it to the client's era default, while assigning any
  /// other config, [CryptoConfig.legacy] included, opts out of that. Read
  /// directly, it behaves as [CryptoConfig.legacy].
  const factory CryptoConfig.eraDefault() = _EraDefaultSentinel;

  /// The nskey data path: data under `at/symmetric/AES/GCM`, with content keys
  /// conveyed by [NskeyProvider] and minted by a [CkManager] when a destination
  /// needs one.
  ///
  /// Each call returns a fresh set sharing one [ContentKeyCache], which is
  /// per-client state, so each client needs its own call; a set assembled by
  /// hand must share one cache too. [keyRing] supplies the namespace keys.
  /// [sealsToKeyAlgorithms] names the KEM algorithms this client seals to
  /// (`AtClientPreference.sealsToKeyAlgorithms`), by default all that this
  /// build can seal to.
  factory CryptoConfig.nskey(
          {required NskeyKeyRing keyRing,
          List<String> sealsToKeyAlgorithms = SecretSharingAlgos.keyAlgos,
          CkRotationPolicy ckRotationPolicy = rotateCkAfterOneYear,
          Duration supersededCkGrace = defaultSupersededCkGrace,
          NskeyRotationPolicy nskeyRotationPolicy = rotateNskeyAfterOneYear}) =>
      _nskeySet(keyRing, symmetricAesGcmCryptoProviderId, sealsToKeyAlgorithms,
          ckRotationPolicy, supersededCkGrace, nskeyRotationPolicy);

  /// As [CryptoConfig.nskey], except that [defaultProviderId] is
  /// [legacyCryptoProviderId]. Post-quantum records are read, and a write goes
  /// out legacy unless it names another provider or a `sealToNamespace`.
  factory CryptoConfig.readsNskeyWritesLegacy(
          {required NskeyKeyRing keyRing,
          List<String> sealsToKeyAlgorithms = SecretSharingAlgos.keyAlgos,
          CkRotationPolicy ckRotationPolicy = rotateCkAfterOneYear,
          Duration supersededCkGrace = defaultSupersededCkGrace,
          NskeyRotationPolicy nskeyRotationPolicy = rotateNskeyAfterOneYear}) =>
      _nskeySet(keyRing, legacyCryptoProviderId, sealsToKeyAlgorithms,
          ckRotationPolicy, supersededCkGrace, nskeyRotationPolicy);

  /// The manager and every provider share one [ContentKeyCache].
  static CryptoConfig _nskeySet(
      NskeyKeyRing keyRing,
      String defaultProviderId,
      List<String> sealsToKeyAlgorithms,
      CkRotationPolicy ckRotationPolicy,
      Duration supersededCkGrace,
      NskeyRotationPolicy nskeyRotationPolicy) {
    final cache = ContentKeyCache();
    return CryptoConfig(
      defaultProviderId: defaultProviderId,
      keyRing: keyRing,
      ckRotationPolicy: ckRotationPolicy,
      supersededCkGrace: supersededCkGrace,
      nskeyRotationPolicy: nskeyRotationPolicy,
      providers: [
        // NOTE: register both KEM providers whatever this Atsign mints: the
        // KEM is the recipient's choice.
        NskeyProvider(
            keyRing: keyRing, cache: cache, keyAlgo: SecretSharingAlgos.xWing),
        NskeyProvider(
            keyRing: keyRing,
            cache: cache,
            keyAlgo: SecretSharingAlgos.mlKem1024),
        SymmetricAesGcmProvider(
          cache: cache,
          ckManager: CkManager(
              cache: cache,
              keyRing: keyRing,
              sealsToKeyAlgorithms: sealsToKeyAlgorithms,
              ckRotationPolicy: ckRotationPolicy,
              supersededCkGrace: supersededCkGrace),
        ),
      ],
    );
  }

  /// The config [atClient] encrypts and decrypts with: the one its app named,
  /// else the client's era default.
  ///
  /// The era default follows the client's `PqPosture`: [CryptoConfig.legacy]
  /// where `configuresPqProviders` is false,
  /// [CryptoConfig.readsNskeyWritesLegacy] where `writesPqByDefault` is false,
  /// and [CryptoConfig.nskey] otherwise. With no named config, a null
  /// [atClient], or one given no era default (as during construction, or when
  /// its app named a config when it was built), gets [CryptoConfig.legacy].
  static CryptoConfig forClient(AtClient? atClient) {
    final named = namedFor(atClient);
    if (named != null) return named;
    if (atClient == null) return const CryptoConfig.legacy();
    return _eraDefaults.of(atClient) ?? const CryptoConfig.legacy();
  }

  /// The config [atClient]'s app named, or null when it takes its era's
  /// default.
  @internal
  static CryptoConfig? namedFor(AtClient? atClient) {
    final named = atClient?.getPreferences()?.crypto;
    return named is _EraDefaultSentinel ? null : named;
  }

  // NOTE: never write an era default into the preference, which clients can
  // share.
  static final EraDefaults<CryptoConfig> _eraDefaults =
      EraDefaults<CryptoConfig>();

  /// Gives [atClient] the era default [config], unless its app named a config
  /// or it already has a default.
  static void adoptEraDefault(AtClient atClient, CryptoConfig config) {
    if (namedFor(atClient) != null) return;
    _eraDefaults.adoptIfAbsent(atClient, config);
  }

  /// The era default [atClient] holds, or null if it was never given one.
  @visibleForTesting
  static CryptoConfig? eraDefaultFor(AtClient atClient) =>
      _eraDefaults.of(atClient);

  /// Forgets [atClient]'s era default, so that a test can rebuild it.
  @visibleForTesting
  static void clearEraDefault(AtClient atClient) =>
      _eraDefaults.clear(atClient);

  /// The content-key cache of the first [NskeyProvider] in [providers], or null
  /// when there is none.
  ContentKeyCache? get contentKeyCache {
    for (final provider in providers) {
      if (provider is NskeyProvider) return provider.cache;
    }
    return null;
  }

  /// The [CkManager] of the first [SymmetricAesGcmProvider] in [providers], or
  /// null when there is none or it has no manager.
  CkManager? get ckManager {
    for (final provider in providers) {
      if (provider is SymmetricAesGcmProvider) return provider.ckManager;
    }
    return null;
  }

  /// The first of [providers] with [id], or null if none matches.
  ///
  /// The SDK falls back to its built-in legacy provider for
  /// [legacyCryptoProviderId], so null for that id is not a failure.
  CryptoProvider? lookup(String id) {
    for (final provider in providers) {
      if (provider.id == id) return provider;
    }
    return null;
  }
}

/// The type behind [CryptoConfig.eraDefault].
class _EraDefaultSentinel extends CryptoConfig {
  const _EraDefaultSentinel()
      : super(defaultProviderId: legacyCryptoProviderId);
}

/// What a [CryptoProvider] is handed for one operation.
class CryptoContext {
  final AtClient atClient;

  /// The client's key source, whose `read(atSign)` yields its `AtKeys`.
  ///
  /// The SDK passes [AtClient.atKeysIo] with each operation it routes to a
  /// provider; a context built without one holds null.
  final AtKeysIo? atKeysIo;

  /// Whether the value being decrypted came from a get that set
  /// `useRemoteAtServer` to false and was answered by local storage.
  ///
  /// When true, a provider that fetches keys keeps its lookups to what the
  /// client holds and local storage.
  final bool keepKeyLookupsLocal;

  const CryptoContext(
      {required this.atClient,
      this.atKeysIo,
      this.keepKeyLookupsLocal = false});
}

/// Encrypts and decrypts record values. A read goes to the provider the
/// record's `appMetadata.providerId` names, or to the legacy provider when it
/// names none; a write goes to the one its options or
/// [CryptoConfig.defaultProviderId] choose.
///
/// One instance serves every client whose config holds it, so a provider
/// holding per-client state needs an instance per client.
abstract class CryptoProvider {
  /// Stable wire id, stamped into `appMetadata.providerId`.
  String get id;

  /// Encrypt [plaintext] for [atKey], returning the wire ciphertext.
  ///
  /// [plaintext] is opaque: for a binary record it is a `Base2e15`-encoded
  /// string, not readable text. Throw an [AtException] subclass, such as
  /// [AtEncryptionException], on failure so that the SDK can chain diagnostics.
  ///
  /// After this returns, the SDK sets `appMetadata.providerId` to [id],
  /// `isEncrypted` to true and, for every provider but the legacy one,
  /// `pubKeyHash` to `post-quantum-not-legacy` (algorithm `sha512`), replacing
  /// any value set here. Put what [decrypt] needs for this record (an IV, a key
  /// id, a format version) in [AppMetadata.additional] on
  /// `atKey.metadata.appMetadata`; it travels with the record unencrypted, so
  /// the atServer can read it. No entry there may be named `providerId`, the
  /// key the SDK's routing id is written under.
  Future<String> encrypt(CryptoContext context, AtKey atKey, String plaintext);

  /// Decrypt wire [ciphertext] for [atKey], returning the plaintext.
  ///
  /// What [encrypt] stored for this record is in
  /// `atKey.metadata.appMetadata.additional`. The returned plaintext is opaque
  /// (a `Base2e15`-encoded string for a binary record). Throw an [AtException]
  /// subclass, such as [AtDecryptionException], on failure.
  ///
  /// When another Atsign owns the record and the caller's key names no
  /// recipient, [atKey] is a copy naming this client as recipient, the record
  /// the atServer serves for that read. The copy carries only the caller's
  /// `key`, `namespace`, `sharedBy` and the same `metadata` object; the
  /// caller's key is not changed.
  Future<String> decrypt(CryptoContext context, AtKey atKey, String ciphertext);
}

/// Implemented by a [CryptoProvider] that must do work, such as writing records
/// of its own, before a write.
///
/// Write those records from [prepareForWrite], not from
/// [CryptoProvider.encrypt], which runs part-way through building the write.
/// The SDK calls [prepareForWrite] ahead of [CryptoProvider.encrypt], with the
/// fully resolved [AtKey] and nothing yet in flight, for each put or
/// notification it routes to this provider.
abstract interface class PreparesWrites {
  /// Prepare for a write of [atKey].
  ///
  /// A write issued from here must not itself need preparing, or the recursion
  /// never ends.
  ///
  /// [useRemoteAtServer] is how the outer write is routed, and a record that
  /// write will depend on must be routed the same way, since a local-first
  /// record does not reach the atServer until the next sync. Null means the
  /// caller gave no preference; the SDK's own puts and notifications always
  /// give one.
  ///
  /// [sealToNamespace], when given, is the namespace of the owner's namespace
  /// key the write must be sealed to, with no other level tried: the
  /// recipient's key for a share, else this client's own Atsign's.
  Future<void> prepareForWrite(CryptoContext context, AtKey atKey,
      {bool? useRemoteAtServer, String? sealToNamespace});
}

/// Implemented by a [CryptoProvider] that can only handle some keys.
///
/// It is asked only when a write's provider is chosen. A declined default, or
/// a declined provider chosen for a `sealToNamespace`, falls back to the legacy
/// provider (or the write is refused with [LegacyEncryptionRefusedException]);
/// the legacy provider seals to no namespace key, so a write naming a
/// `sealToNamespace` then throws [ArgumentError]. A declined provider the
/// caller named throws [SealingSchemeMismatchException]. A read routes by the
/// record's id regardless.
abstract interface class HandlesSelectively {
  /// Whether this provider can encrypt [atKey].
  bool canHandle(AtKey atKey);
}

/// Implemented by a [CryptoProvider] that can encrypt for a destination only
/// once that destination has published something, so that a caller can ask
/// before writing.
abstract interface class ReportsReadiness {
  /// Whether this provider could encrypt for [atSign] in [namespace] right now.
  ///
  /// Throws rather than answering false when that cannot be established: an
  /// unreachable atServer is not a recipient who has not enabled the namespace.
  /// The built-in `at/symmetric/AES/GCM` provider, where it has a [CkManager],
  /// also throws [SealingSchemeMismatchException] when the namespace key it
  /// finds for [atSign] offers no algorithm this client seals to.
  Future<bool> isReadyFor(
      CryptoContext context, String atSign, String namespace);
}
