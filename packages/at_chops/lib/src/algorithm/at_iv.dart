import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/src/algorithm/encryption/aes_sic_pkcs7.dart';

class InitialisationVector {
  late Uint8List ivBytes;
  InitialisationVector(this.ivBytes);

  static InitialisationVector random(int length) {
    return InitialisationVector(secureRandomBytes(length));
  }

  static InitialisationVector legacy() {
    return InitialisationVector(Uint8List(16));
  }

  static InitialisationVector fromBase64(String ivBase64) {
    return InitialisationVector(base64Decode(ivBase64));
  }
}
