// `EnvelopeSigning` carries at_client 3.14.0's `@experimental` marker.
// UC-G1.14's claim is about what a DEPLOYED reader makes of a rollout-1
// `_apsk`, and only that reader's own code path can settle it.
// ignore_for_file: experimental_member_use
//
// `AtChopsImpl.verify` is deprecated in the newer at_chops this range admits
// and is the only public call that verifies against a public key string in all
// of them.
// ignore_for_file: deprecated_member_use

import 'dart:typed_data' show Uint8List;

import 'package:at_chops/at_chops.dart'
    show
        AtChopsImpl,
        AtChopsKeys,
        AtSigningMode,
        AtSigningVerificationInput,
        HashingAlgoType,
        SigningAlgoType;
import 'package:at_client/at_client.dart' show AtClient;
// ignore: implementation_imports
import 'package:at_client/src/mixins/apkam_signing.dart' show ApkamSigning;
// ignore: implementation_imports
import 'package:at_client/src/mixins/envelope_signing.dart'
    show EnvelopeSigning;
import 'package:at_utils/at_utils.dart' show AtSignLogger;

/// What a **released** at_client makes of an enrollment's `_apsk` — the
/// measurement UC-G1.14 turns on.
///
/// Never throws: the returned map reports every outcome, `fetched` for the
/// read through at_client's own `EnvelopeSigning.getApkamPublicKey` and `rsa`
/// for whether [rsaPublicKeyIsReadable] then accepted the value.
Future<Map<String, Object?>> readPeerApskAsReleasedReader(
    AtClient client, String peerAtSign, String peerEnrollmentId) async {
  final reader = _ReleasedApskReader(client);
  String value;
  try {
    value = await reader.getApkamPublicKey(peerAtSign, peerEnrollmentId);
  } on Object catch (e) {
    return {'fetched': false, 'rsa': false, 'error': '$e'};
  }

  try {
    rsaPublicKeyIsReadable(value);
    return {'fetched': true, 'rsa': true, 'value': value};
  } on Object catch (e) {
    return {'fetched': true, 'rsa': false, 'value': value, 'error': '$e'};
  }
}

/// Returns normally when the RSA public-key parse at_chops makes when it
/// verifies a pkam signature accepts [value], and throws what that parse threw
/// when it does not.
///
/// The key is checked against a signature that cannot verify, so a readable
/// key ends in a `false` result and an unreadable one in the parse's own
/// error.
void rsaPublicKeyIsReadable(String value) {
  final input = AtSigningVerificationInput(Uint8List(1), Uint8List(256), value)
    ..signingAlgoType = SigningAlgoType.rsa2048
    ..hashingAlgoType = HashingAlgoType.sha256
    ..signingMode = AtSigningMode.pkam;
  AtChopsImpl(AtChopsKeys.create(null, null)).verify(input);
}

/// The smallest thing that can hold [EnvelopeSigning].
///
/// Its three members exist in at_client 3.14.0 and in this tree; a mixin
/// member present in only one of them would make this file uncompilable on
/// one arm.
class _ReleasedApskReader with ApkamSigning, EnvelopeSigning {
  _ReleasedApskReader(this.atClient);

  @override
  final AtClient atClient;

  @override
  final AtSignLogger logger = AtSignLogger('pqReleasedApskReader');

  /// Null so that each read fetches the record as it stands rather than
  /// returning an earlier read's answer.
  ///
  /// NOTE: typed `Null` because the two at_clients declare this member with
  /// different record shapes, and `Null` overrides both.
  // ignore: prefer_void_to_null
  @override
  Null get publicKeyCacheSettings => null;
}
