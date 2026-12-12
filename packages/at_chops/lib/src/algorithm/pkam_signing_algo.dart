import 'dart:typed_data';

import 'package:at_chops/src/algorithm/algo_type.dart';
import 'package:at_chops/src/algorithm/at_algorithm.dart';
import 'package:at_chops/src/algorithm/rsa_core.dart';
import 'package:at_chops/src/key/impl/at_pkam_key_pair.dart';
import 'package:at_commons/at_commons.dart';

/// Data signing and verification for Public Key Authentication Mechanism - Pkam
@Deprecated(
    'Use RsaSignatureAlgo with the appropriate key material instead. This '
    'compatibility API will be removed in the next major release.')
class PkamSigningAlgo implements AtSigningAlgorithm {
  final AtPkamKeyPair? _pkamKeyPair;
  final HashingAlgoType _hashingAlgoType;
  PkamSigningAlgo(this._pkamKeyPair, this._hashingAlgoType);

  @override
  Uint8List sign(Uint8List data) {
    if (_pkamKeyPair == null) {
      throw AtSigningException('pkam key pair is null. cannot sign data');
    }
    final rsaPrivateKey =
        rsaPrivateKeyFromBase64(_pkamKeyPair.atPrivateKey.privateKey);
    switch (_hashingAlgoType) {
      case HashingAlgoType.sha256:
        return rsaSign(rsaPrivateKey, data, RsaDigest.sha256);
      case HashingAlgoType.sha512:
        return rsaSign(rsaPrivateKey, data, RsaDigest.sha512);
      default:
        throw AtSigningException(
            'Hashing algo $_hashingAlgoType is invalid/not supported');
    }
  }

  @override
  bool verify(Uint8List signedData, Uint8List signature, {String? publicKey}) {
    final String publicKeyString;
    if (publicKey != null) {
      publicKeyString = publicKey;
    } else if (_pkamKeyPair != null) {
      publicKeyString = _pkamKeyPair.atPublicKey.publicKey;
    } else {
      throw AtSigningVerificationException(
          'Pkam key pair or public key not set for pkam verification');
    }

    final rsaPublicKey = rsaPublicKeyFromBase64(publicKeyString);
    switch (_hashingAlgoType) {
      case HashingAlgoType.sha256:
        return rsaVerify(rsaPublicKey, signedData, signature, RsaDigest.sha256);
      case HashingAlgoType.sha512:
        return rsaVerify(rsaPublicKey, signedData, signature, RsaDigest.sha512);
      default:
        throw AtSigningVerificationException(
            'Invalid hashing algo $_hashingAlgoType provided');
    }
  }
}
