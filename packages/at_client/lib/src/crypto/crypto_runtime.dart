import 'package:at_client/src/client/at_client_spec.dart';
import 'package:at_client/src/crypto/crypto_seam.dart';
import 'package:at_client/src/crypto/legacy_crypto_provider_id.dart';
import 'package:at_client/src/crypto/nskey/nskey_records.dart';
import 'package:at_client/src/crypto/nskey/published_nskey_key_ring.dart';
import 'package:at_client/src/crypto/legacy/legacy_crypto_provider.dart';
import 'package:at_client/src/crypto/record_encryption.dart';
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
  /// asked of the atServer now.
  ///
  /// True means one is there and verifies as [atSign]'s. False means the
  /// atServer says there is no key at exactly that namespace; for this client's
  /// own Atsign, false also where its advertisement there does not verify.
  ///
  /// Throws an [AtException] when it cannot tell (the atServer could not be
  /// asked; another Atsign's advertisement does not verify, including
  /// [AtKeyNotFoundException] when the signer's public key is absent; or the
  /// advertisement names no key this build can encapsulate to), or
  /// [StoppedException] once the client is stopped. Each call is a round trip
  /// to the atServer.
  Future<bool> advertisesKeyAt(String atSign, String namespace) async {
    final owner = atSign.toAtsign();
    final level = namespace.toLowerCase();
    final resolver = CryptoConfig.forClient(_atClient).ckManager?.resolver;
    final held = resolver?.keyRing;
    final ring =
        held is PublishedNskeyKeyRing ? held : PublishedNskeyKeyRing(_atClient);
    if (await ring.publishedAdvertisement(owner, level) == null) return false;
    resolver?.forgetShareMiss(owner, level);
    return true;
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
          {required String because}) =>
      refuseLegacyEncryptionIfDisallowed(atKey, providerId,
          disallowed: atClient.getPreferences()?.disallowLegacyEncryption,
          because: because);

  Future<String> encryptForPut(AtKey atKey, dynamic value) =>
      encryptRecordForPut(_context(), atKey, value, legacy: _legacy);

  Future<String> encryptForNotification(AtKey atKey, dynamic value) async {
    try {
      final provider = _provider(atKey, 'notify');
      refuseLegacyIfDisallowed(_atClient, atKey, provider.id,
          because: 'the notification reached encryption still routed to '
              'legacy');
      final ciphertext =
          await provider.encrypt(_context(), atKey, requireStringValue(value));
      return stampEncrypted(atKey, provider, ciphertext);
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

  /// Decrypts [value] as a get of [atKey] does. [keepKeyLookupsLocal] reaches
  /// the provider as [CryptoContext.keepKeyLookupsLocal].
  Future<dynamic> decryptForGet(AtKey atKey, dynamic value,
          {bool keepKeyLookupsLocal = false}) =>
      _decrypt(atKey, value, 'get', keepKeyLookupsLocal: keepKeyLookupsLocal);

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

  Future<dynamic> _decrypt(AtKey atKey, dynamic value, String operation,
      {bool keepKeyLookupsLocal = false}) {
    // A null ciphertext (e.g. a notification with no value) is passed to the
    // provider as '' so it surfaces the provider's own "encrypted value is
    // null" error rather than a raw cast TypeError.
    return _provider(atKey, operation).decrypt(
        _context(keepKeyLookupsLocal: keepKeyLookupsLocal),
        _asRead(atKey),
        (value as String?) ?? '');
  }

  /// [atKey], or, when another atSign owns it and it names no recipient, a
  /// copy naming this client: the record the atServer serves for that read.
  /// A provider's `decrypt` receives that copy, so an error that names the key
  /// names the copy's; the caller's key is not changed.
  AtKey _asRead(AtKey atKey) => asReadBy(atKey, _atClient.getCurrentAtSign());

  // The built-in fallback, always available for [legacyProviderId] without the
  // app having to list it in CryptoConfig.providers.
  static final LegacyCryptoProvider _legacy = LegacyCryptoProvider();

  CryptoProvider _provider(AtKey atKey, String operation) =>
      routedProvider(CryptoConfig.forClient(_atClient), atKey, operation,
          posture: _atClient.getPreferences()?.posture, legacy: _legacy);

  // Read live per operation, matching the live preference.crypto resolution
  // in routedProvider — there is no cached CryptoContext.
  CryptoContext _context({bool keepKeyLookupsLocal = false}) => CryptoContext(
      atClient: _atClient,
      atKeysIo: _atClient.atKeysIo,
      keepKeyLookupsLocal: keepKeyLookupsLocal);
}
