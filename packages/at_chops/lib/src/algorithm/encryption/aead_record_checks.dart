import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/src/algorithm/encryption/aead_record_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_spec.dart';
import 'package:at_chops/src/algorithm/hashing/hkdf.dart';
import 'package:at_commons/at_commons.dart';

/// Throws [ArgumentError] unless [key] is [AeadRecordCipher.keyLength] bytes.
void checkAeadRecordKey(Uint8List key) {
  if (key.length != AeadRecordCipher.keyLength) {
    throw ArgumentError.value(key.length, 'key',
        'AEAD record key must be ${AeadRecordCipher.keyLength} bytes');
  }
}

/// Throws [ArgumentError] unless [nonce] is [AeadRecordCipher.nonceLength]
/// bytes.
void checkAeadRecordNonce(Uint8List nonce) {
  if (nonce.length != AeadRecordCipher.nonceLength) {
    throw ArgumentError.value(nonce.length, 'nonce',
        'AEAD record nonce must be ${AeadRecordCipher.nonceLength} bytes');
  }
}

/// Throws [AtDecryptionException] when [sealed] cannot hold a tag.
void checkAeadRecordSealed(Uint8List sealed, AeadAlgorithm algorithm) {
  if (sealed.length < AeadRecordCipher.tagLength) {
    throw AtDecryptionException('${algorithm.name} record of '
        '${sealed.length} bytes is shorter than the '
        '${AeadRecordCipher.tagLength}-byte tag');
  }
}

/// The message every backend throws when a record's tag does not verify.
String aeadRecordAuthFailed(AeadAlgorithm algorithm) =>
    '${algorithm.name} record authentication failed: the record was altered, '
    'or the key, nonce or associated data differ';

/// The nonce for each record of one direction: a fixed 12-byte IV XOR the
/// record number as 64-bit big-endian in the last eight bytes.
final class AeadRecordNonce {
  static const int _two32 = 0x100000000;

  final Uint8List _iv;
  final Uint8List _nonce = Uint8List(AeadRecordCipher.nonceLength);

  /// Throws [ArgumentError] unless [iv] is [AeadRecordCipher.nonceLength]
  /// bytes.
  AeadRecordNonce(Uint8List iv) : _iv = Uint8List.fromList(iv) {
    if (iv.length != AeadRecordCipher.nonceLength) {
      throw ArgumentError.value(iv.length, 'iv',
          'record IV must be ${AeadRecordCipher.nonceLength} bytes');
    }
  }

  /// Returns the nonce for record [n] in a buffer the next call reuses.
  Uint8List at(int n) {
    final int high = n ~/ _two32;
    final int low = n % _two32;
    for (int i = 0; i < 4; i++) {
      _nonce[i] = _iv[i];
      _nonce[4 + i] = _iv[4 + i] ^ ((high >> (24 - 8 * i)) & 0xff);
      _nonce[8 + i] = _iv[8 + i] ^ ((low >> (24 - 8 * i)) & 0xff);
    }
    return _nonce;
  }
}

final Uint8List _keyLabel =
    Uint8List.fromList(ascii.encode(AeadRecordSpec.keyLabel));
final Uint8List _updateLabel =
    Uint8List.fromList(ascii.encode(AeadRecordSpec.updateLabel));

/// The cipher key of the epoch whose secret is [secret]:
/// HKDF-SHA256-Expand(secret, [AeadRecordSpec.keyLabel], 32).
Uint8List aeadRecordKeyOf(Uint8List secret) => HkdfSha256.expand(secret,
    info: _keyLabel, length: AeadRecordSpec.secretLength);

/// The secret of the epoch after the one whose secret is [secret]:
/// HKDF-SHA256-Expand(secret, [AeadRecordSpec.updateLabel], 32).
Uint8List aeadRecordNextSecret(Uint8List secret) => HkdfSha256.expand(secret,
    info: _updateLabel, length: AeadRecordSpec.secretLength);
