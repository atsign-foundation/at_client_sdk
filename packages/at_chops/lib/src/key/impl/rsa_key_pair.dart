import 'package:at_chops/src/algorithm/rsa_core.dart';
import 'package:at_chops/src/key/keys.dart';

class RsaKeyPair extends AsymmetricKeyPair {
  RsaKeyPair.create(super.publicKey, super.privateKey) : super.create();

  /// Generates an RSA key pair of [keySize] bits, 2048 by default, with public
  /// exponent 65537, as base64 SPKI and PKCS#8.
  ///
  /// Primes are found by trial division and six fixed-base Miller-Rabin rounds
  /// over candidates from a Fortuna generator seeded from `Random.secure()`.
  static RsaKeyPair generate({int keySize = 2048}) {
    final pair = generateRsaKeyPair(keySize);
    return RsaKeyPair.create(
      rsaPublicKeyToBase64(pair.publicKey),
      rsaPrivateKeyToBase64(pair.privateKey),
    );
  }
}
