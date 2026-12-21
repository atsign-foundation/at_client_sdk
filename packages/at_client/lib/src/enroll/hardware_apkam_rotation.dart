// SPIKE: hardware-held APKAM keys. Not reviewed, no decisions row yet.
import 'package:at_auth/at_auth.dart'
    show
        ApkamHardware,
        CryptographicMaterialStatus,
        WrittenAtKeysIo,
        apkamPossessionSignatureWith;
import 'package:at_chops/at_chops.dart' show SigningAlgoType;
import 'package:at_commons/at_builders.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_lookup/at_lookup.dart';

/// Replaces the APKAM key the enrollment in [keys] authenticates with by one
/// of [algorithm] minted in, and never released by, [keys]' key store, and
/// returns the enrollment's id.
///
/// How a device that is already enrolled moves its authentication key into
/// hardware: no new enrollment, no approval, and no atServer change, because
/// it is the `enroll:update` rotation the atServer already has, with the
/// possession proof signed by the hardware.
///
/// [atLookUp] is connected as that enrollment and authenticates with [keys].
///
/// The new key is filed in the keyfile as pending before the atServer is
/// asked to install it, and made active once it has. If this stops between
/// the two, the keyfile still authenticates with the old key and may hold a
/// pending key the atServer did or did not install; nothing here recovers
/// that yet.
///
/// The key it replaces stays in the keyfile, retired where it is typed
/// material and untouched where it is the flat pair. The atServer no longer
/// accepts it.
///
/// Throws [AtEnrollmentException] when [keys] has no key store, when the
/// enrollment's key is already held in hardware, or when the atServer
/// refuses the update.
Future<String> moveApkamKeyToHardware({
  required String atSign,
  required WrittenAtKeysIo keys,
  required AtLookUp atLookUp,
  required SigningAlgoType algorithm,
}) async {
  final ApkamHardware? hardware = keys.apkamHardware;
  if (hardware == null) {
    throw AtEnrollmentException(
        'the keys source for $atSign has no key store to mint a key in');
  }
  final stored = await keys.read(atSign);
  final enrollmentId = stored.enrollmentToAuthenticateAs();
  final held = stored.hardwareAuthenticationKeyFor(enrollmentId);
  if (held != null) {
    throw AtEnrollmentException('enrollment $enrollmentId already '
        'authenticates with a key held in "${held.custody}"');
  }

  final key = await hardware.mint(algorithm);
  final signer = await hardware.signerFor(key);

  late final String keyId;
  await keys.update(atSign.toAtsign(), (k) {
    keyId = k.fileHardwareApkamMaterial(
        enrollmentId: enrollmentId,
        key: key,
        status: CryptographicMaterialStatus.pending);
    return true;
  });

  final command = (EnrollVerbBuilder()
        ..enrollmentId = enrollmentId
        ..operation = EnrollOperationEnum.update
        ..apkamPublicKey = signer.publicKey
        ..signingAlgo = signer.algorithm.name
        ..apkamPublicKeySignature = await apkamPossessionSignatureWith(signer,
            enrollmentId: enrollmentId))
      .buildCommand();
  // NOTE: only an answer that refuses marks the new key dead. A failure to
  // get an answer leaves it pending: the atServer may have installed it, and
  // it would then be the only key that authenticates.
  final String? response = await atLookUp.executeCommand(command, auth: true);
  if (response == null || response.isEmpty || response.startsWith('error:')) {
    await keys.update(atSign.toAtsign(), (k) {
      k.retireKey(enrollmentId, keyId, to: CryptographicMaterialStatus.dead);
      return true;
    });
    throw AtEnrollmentException(
        'enroll:update response from server: $response');
  }

  await keys.update(atSign.toAtsign(), (k) {
    k.activateAuthenticationKey(enrollmentId, keyId);
    return true;
  });
  return enrollmentId;
}
