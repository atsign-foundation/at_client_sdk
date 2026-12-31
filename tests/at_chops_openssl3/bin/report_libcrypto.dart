import 'dart:convert';
import 'dart:ffi';

import 'package:at_chops/at_chops_ffi.dart';
import 'package:openssl3/openssl3.dart' as openssl3;

/// Prints one JSON line saying which libcrypto `tryLoadLibCrypto` opened, which
/// of at_chops' FFI algorithms it supports, and what openssl3 reports for its
/// own bundled library.
void main() {
  final loadedPath = StringBuffer();
  final lib = tryLoadLibCrypto(loadedPath: loadedPath);
  print(
    jsonEncode(<String, Object?>{
      'loadedPath': lib == null ? null : loadedPath.toString(),
      'version': lib == null ? null : _versionOf(lib),
      'supports': lib == null
          ? null
          : <String, bool>{
              'ML-KEM-768': libCryptoSupportsMlKem768(lib),
              'ML-DSA-65': libCryptoSupportsMlDsa65(lib),
              'AES-256-GCM': libCryptoSupportsAesGcm(lib),
              'AES-256-CTR': libCryptoSupportsAesCtr(lib),
            },
      'codeAssetId': openssl3.codeAssetId,
      'bundledVersion': openssl3.OpenSSLCapabilities.instance.versionString,
    }),
  );
}

String _versionOf(DynamicLibrary lib) {
  final openSslVersion = lib
      .lookupFunction<
        Pointer<Uint8> Function(Int),
        Pointer<Uint8> Function(int)
      >('OpenSSL_version');
  final text = openSslVersion(0);
  final bytes = <int>[];
  for (var i = 0; text[i] != 0; i++) {
    bytes.add(text[i]);
  }
  return utf8.decode(bytes);
}
