import 'dart:convert';

import 'package:at_chops/src/algorithm/encryption/aes_sic_pkcs7.dart';
import 'package:at_chops/src/key/keys.dart';

/// Represents an AES key for symmetric encryption.
class AESKey extends SymmetricKey {
  final String _aesKey;
  @override
  String get key => _aesKey;
  AESKey(this._aesKey) : super(_aesKey);

  /// Generates an AES key for symmetric encryption with a given length.
  /// Key is created with a list of [length] with non negative values randomly generated from >=0 and < 256 and converted to base64 string
  static AESKey generate(int length) {
    return AESKey(base64Encode(secureRandomBytes(length)));
  }

  /// Returns the key length in bytes.
  /// e.g for 128 bit key length will be 16
  /// for 192 bit key length will be 24
  /// for 256 bit key length will be 32
  int getLength() {
    return base64.decode(_aesKey).length;
  }

  @override
  String toString() {
    return _aesKey;
  }
}
