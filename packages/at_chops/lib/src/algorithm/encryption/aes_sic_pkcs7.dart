import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/api.dart' as pc;
import 'package:pointycastle/block/aes.dart' as pc;
import 'package:pointycastle/block/modes/sic.dart' as pc;
import 'package:pointycastle/padded_block_cipher/padded_block_cipher_impl.dart'
    as pc;
import 'package:pointycastle/paddings/pkcs7.dart' as pc;
import 'package:pointycastle/stream/sic.dart' as pc;

final Random _secureSource = Random.secure();

/// [length] bytes from `Random.secure()`.
Uint8List secureRandomBytes(int length) => Uint8List.fromList(
    List<int>.generate(length, (_) => _secureSource.nextInt(256)));

/// Encrypts the UTF-8 bytes of [plaintext] with AES in counter mode (SIC)
/// under the base64 [base64Key] and [iv], PKCS7-padded, and returns the
/// ciphertext as base64.
///
/// An empty [plaintext] throws a [RangeError].
String aesSicEncryptString(String plaintext, String base64Key, Uint8List iv) {
  final cipher = _cipher(true, base64Decode(base64Key), iv);
  return base64Encode(cipher.process(utf8.encode(plaintext)));
}

/// Decrypts the base64 [ciphertext] that [aesSicEncryptString] made under the
/// same [base64Key] and [iv]; malformed UTF-8 is replaced, not refused.
String aesSicDecryptString(String ciphertext, String base64Key, Uint8List iv) {
  final key = base64Decode(base64Key);
  final bytes = base64Decode(ciphertext);
  return utf8.decode(_cipher(false, key, iv).process(bytes),
      allowMalformed: true);
}

pc.PaddedBlockCipher _cipher(bool encrypt, Uint8List key, Uint8List iv) {
  final aes = pc.AESEngine();
  return pc.PaddedBlockCipherImpl(pc.PKCS7Padding(),
      pc.SICBlockCipher(aes.blockSize, pc.SICStreamCipher(aes)))
    ..init(
        encrypt,
        pc.PaddedBlockCipherParameters<pc.CipherParameters,
                pc.CipherParameters>(
            pc.ParametersWithIV<pc.KeyParameter>(pc.KeyParameter(key), iv),
            null));
}
