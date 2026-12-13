import 'dart:typed_data';

import 'package:at_chops/src/algorithm/at_algorithm.dart';
import 'package:at_chops/src/algorithm/rsa_core.dart';
import 'package:at_chops/src/key/impl/rsa_key_pair.dart';
import 'package:at_chops/src/key/keys.dart';
import 'package:at_commons/at_commons.dart';

class RsaEncryptionAlgo implements ASymmetricEncryptionAlgorithm {
  RsaKeyPair? _encryptionKeypair;
  RsaEncryptionAlgo.fromKeyPair(this._encryptionKeypair);
  RsaEncryptionAlgo();
  @override
  Uint8List encrypt(Uint8List plainData) {
    if ((_encryptionKeypair == null ||
            _encryptionKeypair!.atPublicKey.publicKey.isEmpty) &&
        (atPublicKey == null || atPublicKey!.publicKey.isEmpty)) {
      throw AtEncryptionException('EncryptionKeypair/public key not set');
    }
    var publicKeyString = atPublicKey?.publicKey;
    publicKeyString ??= _encryptionKeypair!.atPublicKey.publicKey;
    return rsaEncrypt(rsaPublicKeyFromBase64(publicKeyString), plainData);
  }

  @override
  Uint8List decrypt(Uint8List encryptedData) {
    if ((_encryptionKeypair == null ||
            _encryptionKeypair!.atPrivateKey.privateKey.isEmpty) &&
        (atPrivateKey == null || atPrivateKey!.privateKey.isEmpty)) {
      throw AtDecryptionException('EncryptionKeypair/public key not set');
    }
    var privateKeyString = atPrivateKey?.privateKey;
    privateKeyString ??= _encryptionKeypair!.atPrivateKey.privateKey;
    return rsaDecrypt(rsaPrivateKeyFromBase64(privateKeyString), encryptedData);
  }

  @override
  AtPrivateKey? atPrivateKey;

  @override
  AtPublicKey? atPublicKey;
}
