import 'dart:ffi';
import 'dart:typed_data';

import 'package:at_chops/src/algorithm/encryption/aead_record_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_dart_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_ffi_cipher.dart';
import 'package:at_chops/src/algorithm/ffi/openssl_loader.dart';

/// Whether [lib] serves [algorithm] to the OpenSSL record cipher.
bool libCryptoServesAeadAlgorithm(
        DynamicLibrary lib, AeadAlgorithm algorithm) =>
    switch (algorithm) {
      AeadAlgorithm.aes256Gcm => libCryptoSupportsAesGcm(lib),
      AeadAlgorithm.chacha20Poly1305 => libCryptoSupportsChaCha20Poly1305(lib),
    };

/// Returns the OpenSSL record cipher when [lib] serves [algorithm], else the
/// pure-Dart one.
///
/// [servedByOpenSsl] is the caller's saved answer from
/// [libCryptoServesAeadAlgorithm] for [lib] and [algorithm].
AeadRecordCipher aeadRecordCipherFor(
    DynamicLibrary? lib, AeadAlgorithm algorithm, Uint8List key,
    {required bool servedByOpenSsl}) {
  return lib != null && servedByOpenSsl
      ? AeadRecordFfiCipher.fromLib(lib, algorithm, key)
      : AeadRecordDartCipher(algorithm, key);
}
