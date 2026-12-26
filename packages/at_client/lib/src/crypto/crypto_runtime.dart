import 'package:at_chops/at_chops.dart' show HashingAlgoType;
import 'package:at_client/src/client/at_client_spec.dart';
import 'package:at_client/src/crypto/crypto_seam.dart';
import 'package:at_client/src/crypto/legacy_crypto_provider_id.dart';
import 'package:at_client/src/crypto/nskey/nskey_records.dart';
import 'package:at_client/src/crypto/nskey/published_nskey_key_ring.dart';
import 'package:at_client/src/crypto/legacy/legacy_crypto_provider.dart';
import 'package:at_client/src/crypto/read_as_shared.dart';
import 'package:at_client/src/preference/at_client_preference.dart';
import 'package:at_client/src/preference/posture_floor.dart' show postureName;
import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_logger.dart';

final AtSignLogger _logger = AtSignLogger('CryptoRuntime');

/// Routes encryption/decryption to the [CryptoProvider] named by an [AtKey]'s
/// `appMetadata.providerId`.
class CryptoRuntime {
  static const String legacyProviderId = legacyCryptoProviderId;

  /// Whether this client may route a write to legacy when the destination has
  /// no post-quantum key.
  ///
  /// Two preferences, and they can disagree: `allowLegacyCryptoFallback` says
  /// "reach them somehow", `disallowLegacyEncryption` says "never write
  /// legacy". The second wins.
  ///
  /// Shared by **every** write path, so `put` and `notify` cannot answer
  /// differently for the same recipient and namespace.
  static bool mayFallBackToLegacy(AtClientPreference? preference) =>
      (preference?.allowLegacyCryptoFallback ?? false) &&
      preference?.disallowLegacyEncryption != true;

  final AtClient _atClient;

  CryptoRuntime(this._atClient);

  /// The resolve/stamp/prepare sequence every encrypting write path runs
  /// before composing anything: resolves the provider this write will use
  /// ([providerIdFor]), stamps it into the key's `appMetadata` when the key
  /// carries none, and gives the provider its pre-write step
  /// ([prepareForPut]). Returns the resolved provider id.
  ///
  /// [useRemoteAtServer] carries how this write is being routed, so a record
  /// the provider writes travels the same route as the write that will cite
  /// it. A notification passes `true` unconditionally: it is remote-only by
  /// construction, so a conveyance left to reach the atServer by sync would
  /// be announced before it exists.
  ///
  /// [stampProviderId] is false for a caller that may re-route the write to
  /// legacy after the prepare step, because a key stamped with a provider that
  /// then declined would claim a scheme its value was never sealed under.
  ///
  /// [sealToNamespace] is the namespace of the namespace key the write is
  /// sealed to; see `PutRequestOptions.sealToNamespace`.
  Future<String> prepareWrite(AtKey atKey,
      {String? requestedProviderId,
      String? sealToNamespace,
      bool? useRemoteAtServer,
      bool stampProviderId = true}) async {
    final providerId = providerIdFor(_atClient, requestedProviderId,
        atKey: atKey, sealToNamespace: sealToNamespace);
    if (stampProviderId) {
      atKey.metadata.appMetadata ??= AppMetadata(providerId: providerId);
    }
    await prepareForPut(atKey, providerId,
        sealToNamespace: sealToNamespace, useRemoteAtServer: useRemoteAtServer);
    return providerId;
  }

  /// Give the provider that will handle this write a chance to act *before* the
  /// pipeline starts — see [PreparesWrites]. Providers that do not implement it
  /// are skipped.
  ///
  /// [providerId] is resolved from the request options rather than from the
  /// key's `appMetadata`, because at this point nothing has stamped it yet.
  /// [useRemoteAtServer] carries how this write is being routed, so a provider
  /// writing a record the write will depend on can route it the same way.
  /// [sealToNamespace] is refused for a provider that prepares nothing, since
  /// such a provider seals to no namespace key.
  Future<void> prepareForPut(AtKey atKey, String providerId,
      {String? sealToNamespace, bool? useRemoteAtServer}) async {
    final config = CryptoConfig.forClient(_atClient);
    final provider = config.lookup(providerId);
    if (provider is PreparesWrites) {
      await (provider as PreparesWrites).prepareForWrite(_context(), atKey,
          sealToNamespace: sealToNamespace,
          useRemoteAtServer: useRemoteAtServer);
    } else if (sealToNamespace != null) {
      throw ArgumentError.value(sealToNamespace, 'sealToNamespace',
          'the $providerId provider seals to no namespace key');
    }
  }

  /// Whether a write to [atSign] in [namespace] can go out under this client's
  /// default scheme, asked *before* anything is composed.
  ///
  /// A post-quantum share needs the recipient to have published a key for the
  /// namespace, and there is no fallback that keeps it post-quantum. Schemes
  /// with no such precondition — legacy among them — answer true.
  ///
  /// Throws if the answer cannot be established (an unreachable atServer is not
  /// the same as an unready recipient), and — like every other read of a peer's
  /// advertised key — if what came back cannot be verified as theirs.
  Future<bool> isReadyFor(String atSign, String namespace) => isReadyUnder(
      CryptoConfig.forClient(_atClient).defaultProviderId, atSign, namespace);

  /// Whether [atSign] advertises a namespace key at exactly [namespace] that
  /// this client can seal to: what a share with that `sealToNamespace` needs.
  /// A key at a broader namespace does not count. For this client's own
  /// atSign, true does not say this client holds that key's private, without
  /// which this client cannot read back what it wrote there after a restart.
  ///
  /// Asked of the atServer whatever a share found missing, and answered from
  /// a key found within the key ring's cache. Never throws: false also for a
  /// client configured with no namespace-key provider, for an advertisement
  /// that does not verify as [atSign]'s, and when the asking fails, such as
  /// when [atSign]'s atServer cannot be reached; those last two log a warning
  /// naming the cause. To tell "none" from "could not ask", use
  /// [advertisesKeyAt].
  Future<bool> canSealTo(String atSign, String namespace) async {
    final ckManager = CryptoConfig.forClient(_atClient).ckManager;
    if (ckManager == null) return false;
    try {
      return await ckManager.resolver.resolveAt(atSign, namespace) != null;
    } on AtSigningVerificationException catch (e) {
      _logger.warning('canSealTo answers false for $atSign:$namespace '
          'because its advertisement there does not verify: $e');
    } catch (e) {
      _logger.warning('canSealTo answers false for $atSign:$namespace '
          'because asking for its key there failed: $e');
    }
    return false;
  }

  /// Whether [atSign] has published a namespace key at exactly [namespace],
  /// asked of the atServer now. False means the atServer says there is none.
  /// Throws when the answer could not be established.
  ///
  /// Each call is a round trip to the atServer; before a share, [canSealTo] is
  /// the cheaper check, answering from a key found within the key ring's
  /// cache. It throws too for another atSign's advertisement that does not
  /// verify, and for one naming no key this build can encapsulate to. For this
  /// client's own atSign, an advertisement that does not verify answers false.
  Future<bool> advertisesKeyAt(String atSign, String namespace) async {
    final held =
        CryptoConfig.forClient(_atClient).ckManager?.resolver.keyRing;
    final ring = held is PublishedNskeyKeyRing
        ? held
        : PublishedNskeyKeyRing(_atClient);
    return await ring.publishedAdvertisement(atSign, namespace) != null;
  }

  /// Whether a write to [atSign] in [namespace] can go out under [providerId],
  /// asked as [isReadyFor] asks it of the default scheme. True for a scheme
  /// with no precondition, and for a provider this client has not configured,
  /// which the write itself reports.
  Future<bool> isReadyUnder(
      String providerId, String atSign, String namespace) async {
    final provider = CryptoConfig.forClient(_atClient).lookup(providerId);
    if (provider is! ReportsReadiness) return true;
    return await (provider as ReportsReadiness)
        .isReadyFor(_context(), atSign, namespace);
  }

  /// The provider id a write will use, before anything has stamped the key.
  ///
  /// When [atKey] is supplied and the selected provider declines it
  /// ([HandlesSelectively]), a *defaulted* id falls back to the legacy provider, while an
  /// *explicitly requested* id throws instead — quietly writing under another
  /// scheme is how an app comes to believe data is post-quantum when it is not.
  ///
  /// A write with [sealToNamespace] and no [requested] id uses
  /// [symmetricAesGcmCryptoProviderId], and is refused with an [ArgumentError]
  /// naming the posture or the config when the client's config does not
  /// register it.
  static String providerIdFor(AtClient atClient, String? requested,
      {AtKey? atKey, String? sealToNamespace}) {
    final config = CryptoConfig.forClient(atClient);
    final id = requested ??
        (sealToNamespace == null
            ? config.defaultProviderId
            : _sealingProviderId(atClient, config, sealToNamespace));
    if (atKey == null) return id;
    if (id == legacyProviderId) {
      refuseLegacyIfDisallowed(atClient, atKey, id,
          because: requested != null
              ? 'it was requested explicitly'
              : 'this client is configured to write with the legacy provider');
      return id;
    }

    final provider = config.lookup(id);
    if (provider is HandlesSelectively &&
        !(provider as HandlesSelectively).canHandle(atKey)) {
      if (requested != null) {
        throw SealingSchemeMismatchException(
            'Crypto provider "$id" cannot handle ${atKey.key} — it was '
            'requested explicitly, so no fallback was applied.');
      }
      refuseLegacyIfDisallowed(atClient, atKey, legacyProviderId,
          because: 'the configured provider "$id" cannot handle this key, and '
              'the fallback is the legacy provider');
      _logger.finer(
          'default provider "$id" declined ${atKey.key}; using $legacyProviderId');
      return legacyProviderId;
    }
    return id;
  }

  static String _sealingProviderId(
      AtClient atClient, CryptoConfig config, String sealToNamespace) {
    if (config.lookup(symmetricAesGcmCryptoProviderId) != null) {
      return symmetricAesGcmCryptoProviderId;
    }
    final posture = atClient.getPreferences()?.posture;
    throw ArgumentError.value(
        sealToNamespace,
        'sealToNamespace',
        CryptoConfig.namedFor(atClient) != null || posture == null
            ? 'needs the $symmetricAesGcmCryptoProviderId provider, which '
                "this client's CryptoConfig does not register"
            : 'needs the $symmetricAesGcmCryptoProviderId provider, which a '
                'client at ${postureName(posture)} does not configure; '
                'PqPosture.pqReady and above do');
  }

  /// Throw if [providerId] is the legacy provider and [atClient] set
  /// [AtClientPreference.disallowLegacyEncryption].
  ///
  /// Called both at selection time ([providerIdFor]), where the error is
  /// actionable and nothing is in flight, and again at encryption time, which
  /// is the point every encrypting write passes through however the id was
  /// chosen.
  static void refuseLegacyIfDisallowed(
      AtClient atClient, AtKey atKey, String providerId,
      {required String because}) {
    if (providerId != legacyProviderId) return;
    // NOTE: keyed on `isLocal`, not on "resolves to SelfKeyEncryption". A
    // `local:` record is never transmitted, so there is no ciphertext to
    // harvest and open later; a *synced* self key is held by the atServer and
    // is harvestable.
    if (atKey.isLocal) return;
    if (atClient.getPreferences()?.disallowLegacyEncryption != true) return;
    throw LegacyEncryptionRefusedException(atKey.key, because);
  }

  Future<String> encryptForPut(AtKey atKey, dynamic value) async {
    try {
      final provider = _provider(atKey, 'put');
      refuseLegacyIfDisallowed(_atClient, atKey, provider.id,
          because: 'the write reached encryption still routed to legacy');
      final ciphertext =
          await provider.encrypt(_context(), atKey, _requireString(value));
      return _stampEncrypted(atKey, provider, ciphertext);
    } on AtException catch (e) {
      e.stack(
        AtChainedException(
          Intent.shareData,
          ExceptionScenario.encryptionFailed,
          'Failed to encrypt the data',
        ),
      );
      rethrow;
    }
  }

  Future<String> encryptForNotification(AtKey atKey, dynamic value) async {
    try {
      final provider = _provider(atKey, 'notify');
      refuseLegacyIfDisallowed(_atClient, atKey, provider.id,
          because: 'the notification reached encryption still routed to '
              'legacy');
      final ciphertext =
          await provider.encrypt(_context(), atKey, _requireString(value));
      return _stampEncrypted(atKey, provider, ciphertext);
    } on AtException catch (e) {
      e.stack(
        AtChainedException(
          Intent.notifyData,
          ExceptionScenario.encryptionFailed,
          e.message,
        ),
      );
      rethrow;
    }
  }

  Future<dynamic> decryptForGet(AtKey atKey, dynamic value) =>
      _decrypt(atKey, value, 'get');

  Future<dynamic> decryptForSyncConflict(AtKey atKey, dynamic value) =>
      _decrypt(atKey, value, 'sync conflict');

  Future<dynamic> decryptForNotification(AtKey atKey, dynamic value) async {
    try {
      return await _decrypt(atKey, value, 'notify');
    } on AtException catch (e) {
      e.stack(
        AtChainedException(
          Intent.notifyData,
          ExceptionScenario.encryptionFailed,
          e.message,
        ),
      );
      rethrow;
    }
  }

  Future<dynamic> _decrypt(AtKey atKey, dynamic value, String operation) {
    // A null ciphertext (e.g. a notification with no value) is passed to the
    // provider as '' so it surfaces the provider's own "encrypted value is
    // null" error rather than a raw cast TypeError.
    return _provider(atKey, operation)
        .decrypt(_context(), _asRead(atKey), (value as String?) ?? '');
  }

  /// [atKey], or, when another atSign owns it and it names no recipient, a
  /// copy naming this client: the record the atServer serves for that read.
  /// A provider's `decrypt` receives that copy, so an error that names the key
  /// names the copy's; the caller's key is not changed.
  AtKey _asRead(AtKey atKey) => asReadBy(atKey, _atClient.getCurrentAtSign());

  // The built-in fallback, always available for [legacyProviderId] without the
  // app having to list it in CryptoConfig.providers.
  static final LegacyCryptoProvider _legacy = LegacyCryptoProvider();

  CryptoProvider _provider(AtKey atKey, String operation) {
    final providerId =
        atKey.metadata.appMetadata?.providerId ?? legacyProviderId;
    final config = CryptoConfig.forClient(_atClient);
    final provider = config.lookup(providerId);
    if (provider != null) return provider;
    if (providerId == legacyProviderId) return _legacy;
    throw CryptoProviderNotRegistered(
      _notRegisteredMessage(config, providerId, operation),
    );
  }

  String _notRegisteredMessage(
    CryptoConfig config,
    String id,
    String lookupReason,
  ) {
    final ids = [legacyProviderId, ...config.providers.map((p) => p.id)];
    final posture = _atClient.getPreferences()?.posture;
    if (posture != null &&
        !posture.configuresPqProviders &&
        (id == nskeyCryptoProviderId ||
            id == symmetricAesGcmCryptoProviderId)) {
      final notification = lookupReason == 'notify';
      return 'Crypto provider "$id" is not registered: this client runs at '
          '${postureName(posture)}, which reads no post-quantum data'
          '${notification ? ', so this notification is lost' : ''}. Configure '
          'PqPosture.pqReady or above to read '
          '${notification ? 'later ones' : 'it'}. Lookup reason: '
          '$lookupReason. Registered providers: ${ids.join(', ')}.';
    }
    return 'Crypto provider "$id" is not registered. '
        'Lookup reason: $lookupReason. '
        'Registered providers: ${ids.join(', ')}. '
        'Add it to AtClientPreference.crypto.providers.';
  }

  // Read live per operation, matching the live preference.crypto resolution
  // in _provider() above — there is no cached CryptoContext.
  CryptoContext _context() =>
      CryptoContext(atClient: _atClient, atKeysIo: _atClient.atKeysIo);

  /// The public key hash every value sealed by a provider other than the
  /// legacy one carries, under the algorithm sha512.
  ///
  /// at_client 3.3.1 to 3.11 check a value's public key hash before
  /// decrypting, find it does not match their own key, and skip the value. It is not hex, so no digest can equal it; it names no key, and
  /// nothing that routes by provider id reads it.
  static const String _postQuantumPubKeyHash = 'post-quantum-not-legacy';

  // The SDK owns routing metadata: a provider contributes only
  // appMetadata.additional; the runtime stamps the provider id and marks the
  // value encrypted, so neither can be silently forgotten and break the read
  // path (a missing isEncrypted would return ciphertext undecrypted).
  String _stampEncrypted(
    AtKey atKey,
    CryptoProvider provider,
    String ciphertext,
  ) {
    atKey.metadata.appMetadata = AppMetadata(
      providerId: provider.id,
      additional: atKey.metadata.appMetadata?.additional,
    );
    atKey.metadata.isEncrypted = true;
    if (provider.id != legacyProviderId) {
      atKey.metadata.pubKeyHash =
          PublicKeyHash(_postQuantumPubKeyHash, HashingAlgoType.sha512.name);
    }
    return ciphertext;
  }

  // The provider contract is String-typed; reject a non-String plaintext at
  // the boundary with the same error the value pipeline gave before, rather
  // than silently stringifying it.
  String _requireString(dynamic value) {
    if (value is! String) {
      throw AtEncryptionException(
        'Invalid value type found: ${value.runtimeType}. '
        'Valid value type is String',
      );
    }
    return value;
  }
}
