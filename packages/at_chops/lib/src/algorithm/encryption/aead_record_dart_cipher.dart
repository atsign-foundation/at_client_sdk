import 'dart:typed_data';

import 'package:at_chops/src/algorithm/encryption/aead_output.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_checks.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher.dart';
import 'package:at_commons/at_commons.dart';
import 'package:cryptography/cryptography.dart' as crypto;
import 'package:cryptography/dart.dart' as crypto_dart;

/// An [AeadRecordCipher] in pure Dart, for hosts with no usable libcrypto.
///
/// Produces the same records as `AeadRecordFfiCipher`. Each call expands the
/// key again, as package:cryptography's synchronous API takes key bytes
/// rather than a key schedule.
final class AeadRecordDartCipher extends AeadRecordCipher {
  static final crypto_dart.DartAesGcm _aesGcm =
      crypto_dart.DartAesGcm.with256bits();
  static const crypto_dart.DartChacha20 _chacha =
      crypto_dart.DartChacha20.poly1305Aead();

  @override
  final AeadAlgorithm algorithm;

  final crypto.SecretKeyData _key;
  bool _disposed = false;

  /// Creates a cipher for [algorithm] over a copy of the 32-byte [key].
  AeadRecordDartCipher(this.algorithm, Uint8List key) : _key = _copyKey(key);

  static crypto.SecretKeyData _copyKey(Uint8List key) {
    checkAeadRecordKey(key);
    return crypto.SecretKeyData(Uint8List.fromList(key),
        overwriteWhenDestroyed: true);
  }

  @override
  Uint8List seal(Uint8List plaintext,
      {required Uint8List nonce, Uint8List? aad}) {
    _checkLive('seal');
    checkAeadRecordNonce(nonce);
    final List<int> aadBytes = aad ?? const <int>[];
    final crypto.SecretBox box = switch (algorithm) {
      AeadAlgorithm.aes256Gcm => _aesGcm.encryptSync(plaintext,
          secretKeyData: _key, nonce: nonce, aad: aadBytes),
      AeadAlgorithm.chacha20Poly1305 => _chacha.encryptSync(plaintext,
          secretKey: _key, nonce: nonce, aad: aadBytes),
    };
    return joinCipherTextAndTag(box);
  }

  @override
  Uint8List open(Uint8List sealed, {required Uint8List nonce, Uint8List? aad}) {
    _checkLive('open');
    checkAeadRecordNonce(nonce);
    checkAeadRecordSealed(sealed, algorithm);
    final int cipherTextLength = sealed.length - AeadRecordCipher.tagLength;
    final crypto.SecretBox box = crypto.SecretBox(
        Uint8List.sublistView(sealed, 0, cipherTextLength),
        nonce: nonce,
        mac: crypto.Mac(Uint8List.sublistView(sealed, cipherTextLength)));
    final List<int> aadBytes = aad ?? const <int>[];
    final List<int> plain;
    try {
      plain = switch (algorithm) {
        AeadAlgorithm.aes256Gcm =>
          _aesGcm.decryptSync(box, secretKeyData: _key, aad: aadBytes),
        AeadAlgorithm.chacha20Poly1305 =>
          _chacha.decryptSync(box, secretKey: _key, aad: aadBytes),
      };
    } on crypto.SecretBoxAuthenticationError {
      throw AtDecryptionException(aeadRecordAuthFailed(algorithm));
    }
    return Uint8List.fromList(plain);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _key.destroy();
  }

  void _checkLive(String operation) {
    if (_disposed) {
      throw StateError('AeadRecordDartCipher.$operation called after dispose');
    }
  }
}
