import 'dart:convert';

import 'package:at_chops/at_chops.dart';
import 'package:at_commons/at_commons.dart';
import 'package:crypto/crypto.dart';
import 'package:at_utils/at_logger.dart';

class EncryptionUtil {
  static final _logger = AtSignLogger('EncryptionUtil');

  static InitialisationVector getIV(String? ivBase64) {
    if (ivBase64 == null) {
      // From the bad old days when we weren't setting IVs
      return InitialisationVector.legacy();
    } else {
      return InitialisationVector.fromBase64(ivBase64);
    }
  }

  static String generateAESKey() {
    return AESKey.generate(32).key;
  }

  static String generateIV({int length = 16}) {
    return base64Encode(InitialisationVector.random(length).ivBytes);
  }

  static String encryptValue(String value, String encryptionKey,
      {String? ivBase64}) {
    return StringAESEncryptor(AESKey(encryptionKey))
        .encrypt(value, iv: getIV(ivBase64));
  }

  static String decryptValue(String encryptedValue, String decryptionKey,
      {String? ivBase64}) {
    try {
      return StringAESEncryptor(AESKey(decryptionKey))
          .decrypt(encryptedValue, iv: getIV(ivBase64));
    } on Exception catch (e, trace) {
      _logger
          .severe('Exception while decrypting value: ${e.toString()} $trace');
      throw AtKeyException(e.toString());
    } on Error catch (e) {
      // Catching error since underlying decryption library may throw Error e.g corrupt pad block
      _logger.severe('Error while decrypting value: ${e.toString()}');
      throw AtKeyException(e.toString(),
          intent: Intent.decryptData,
          exceptionScenario: ExceptionScenario.decryptionFailed);
    }
  }

  static String encryptKey(String aesKey, String publicKey) {
    final rsaPublicKey = RsaEncryptionAlgo()
      ..atPublicKey = AtPublicKey.fromString(publicKey);
    return base64Encode(rsaPublicKey.encrypt(utf8.encode(aesKey)));
  }

  static String md5CheckSum(String data) {
    return md5.convert(utf8.encode(data)).toString();
  }
}
