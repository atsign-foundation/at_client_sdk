import 'package:at_chops/at_chops.dart' show HashingAlgoType;
import 'package:at_client/src/crypto/crypto_seam.dart';
import 'package:at_client/src/crypto/legacy_crypto_provider_id.dart';
import 'package:at_client/src/crypto/nskey/nskey_records.dart';
import 'package:at_client/src/preference/posture_floor.dart' show postureName;
import 'package:at_client/src/preference/pq_posture.dart';
import 'package:at_commons/at_commons.dart';

/// The provider [atKey]'s `appMetadata.providerId` names in [config], or the
/// legacy provider where it names none.
///
/// [operation] and [posture], the client's, go into the message when no such
/// provider is registered. [legacy] answers for the legacy provider where
/// [config] registers none for it; a caller that never routes to legacy
/// passes null.
CryptoProvider routedProvider(
    CryptoConfig config, AtKey atKey, String operation,
    {required PqPosture? posture, required CryptoProvider? legacy}) {
  final providerId =
      atKey.metadata.appMetadata?.providerId ?? legacyCryptoProviderId;
  final provider = config.lookup(providerId);
  if (provider != null) return provider;
  if (providerId == legacyCryptoProviderId && legacy != null) return legacy;
  throw CryptoProviderNotRegistered(
    _notRegisteredMessage(config, posture, providerId, operation),
  );
}

String _notRegisteredMessage(
  CryptoConfig config,
  PqPosture? posture,
  String id,
  String lookupReason,
) {
  final ids = [legacyCryptoProviderId, ...config.providers.map((p) => p.id)];
  if (posture != null &&
      !posture.configuresPqProviders &&
      (id == nskeyCryptoProviderId || id == symmetricAesGcmCryptoProviderId)) {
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

/// Throws if [providerId] is the legacy provider and [disallowed], the
/// client's `AtClientPreference.disallowLegacyEncryption`, is true.
void refuseLegacyEncryptionIfDisallowed(AtKey atKey, String providerId,
    {required bool? disallowed, required String because}) {
  if (providerId != legacyCryptoProviderId) return;
  // NOTE: keyed on `isLocal`, not on "resolves to SelfKeyEncryption". A
  // `local:` record is never transmitted, so there is no ciphertext to
  // harvest and open later; a *synced* self key is held by the atServer and
  // is harvestable.
  if (atKey.isLocal) return;
  if (disallowed != true) return;
  throw LegacyEncryptionRefusedException(atKey.key, because);
}

/// Encrypts [value] for a put of [atKey] with the provider the key names, and
/// stamps the key as [stampEncrypted] does. [legacy] is as in
/// [routedProvider].
Future<String> encryptRecordForPut(
    CryptoContext context, AtKey atKey, dynamic value,
    {required CryptoProvider? legacy}) async {
  try {
    final client = context.atClient;
    final preference = client.getPreferences();
    final provider = routedProvider(
        CryptoConfig.forClient(client), atKey, 'put',
        posture: preference?.posture, legacy: legacy);
    refuseLegacyEncryptionIfDisallowed(atKey, provider.id,
        disallowed: preference?.disallowLegacyEncryption,
        because: 'the write reached encryption still routed to legacy');
    final ciphertext =
        await provider.encrypt(context, atKey, requireStringValue(value));
    return stampEncrypted(atKey, provider, ciphertext);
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

/// The public key hash every value sealed by a provider other than the
/// legacy one carries, under the algorithm sha512.
///
/// at_client 3.3.1 to 3.11 check a value's public key hash before
/// decrypting, find it does not match their own key, and skip the value. It
/// is not hex, so no digest can equal it; it names no key, and nothing that
/// routes by provider id reads it.
const String _postQuantumPubKeyHash = 'post-quantum-not-legacy';

/// Stamps on [atKey] the provider id and that its value is encrypted, keeping
/// what the provider put in `appMetadata.additional`, and returns
/// [ciphertext].
String stampEncrypted(
  AtKey atKey,
  CryptoProvider provider,
  String ciphertext,
) {
  // NOTE: without `isEncrypted`, a read hands back the ciphertext as the value.
  atKey.metadata.appMetadata = AppMetadata(
    providerId: provider.id,
    additional: atKey.metadata.appMetadata?.additional,
  );
  atKey.metadata.isEncrypted = true;
  if (provider.id != legacyCryptoProviderId) {
    atKey.metadata.pubKeyHash =
        PublicKeyHash(_postQuantumPubKeyHash, HashingAlgoType.sha512.name);
  }
  return ciphertext;
}

/// [value] as the String a provider encrypts; a value of another type is
/// refused, never turned into a String.
String requireStringValue(dynamic value) {
  if (value is! String) {
    throw AtEncryptionException(
      'Invalid value type found: ${value.runtimeType}. '
      'Valid value type is String',
    );
  }
  return value;
}
