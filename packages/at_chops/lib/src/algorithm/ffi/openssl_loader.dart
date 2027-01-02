import 'dart:ffi';
import 'dart:io';

import 'package:at_chops/src/algorithm/ffi/libcrypto_candidates.dart';
import 'package:at_chops/src/algorithm/ffi/openssl_ffi_bindings.dart';
import 'package:at_chops/src/algorithm/ffi/openssl_version.dart';
import 'package:ffi/ffi.dart';

const String _envVar = 'AT_CHOPS_LIBCRYPTO_PATH';

/// The id of the code asset openssl3 bundles its libcrypto under.
const String _openssl3CodeAssetId =
    'package:openssl3/src/third_party/openssl.g.dart';

/// Try to open libcrypto from the path in [_envVar], then from the library an
/// app bundles through the `openssl3` package, then from the system names for
/// this OS.
///
/// Returns a [DynamicLibrary] on the first successful load, or `null` if none
/// opens. Never throws.
///
/// at_chops does not depend on `openssl3`: an app opts in to the bundled
/// library by depending on `openssl3` 3.5.10+1 or a later 3.x, directly or
/// through another package, and building with `dart build`. An app that does
/// not goes straight to the system names, with no warning. The bundled library
/// comes before the system names, so an app that opts in takes OpenSSL updates
/// from `openssl3` releases even where the system has a newer OpenSSL;
/// `AT_CHOPS_LIBCRYPTO_PATH` overrides it.
///
/// The system names are the two Homebrew paths on macOS, and `libcrypto.so.3`
/// then `libcrypto.so` on Linux and Android. Every other OS has none: there an
/// app gets OpenSSL by depending on `openssl3`, or at `AT_CHOPS_LIBCRYPTO_PATH`,
/// which should be an absolute path.
///
/// [AtPqc] calls this once, when it first chooses its backends. Other callers
/// can pass the returned library to an FFI-backed algorithm's `.fromLib`
/// constructor (e.g. [MlKem768FfiAlgo.fromLib], [X25519FfiAlgo.fromLib],
/// [AesGcm256FfiAlgo.fromLib]).
///
/// If [loadedPath] is provided, what opened is written to it: the env-var
/// path, `package:openssl3/src/third_party/openssl.g.dart` for the bundled
/// library, or the system name. Callers can tell which was used. A bundled
/// library that cannot be opened, because it is missing from the app or the
/// system refuses it, is passed over without a warning, so an app that needs
/// it checks `loadedPath` at start-up.
DynamicLibrary? tryLoadLibCrypto({StringBuffer? loadedPath}) {
  final envPath = Platform.environment[_envVar];
  if (envPath != null) {
    final lib = _tryOpen(envPath);
    if (lib != null) {
      loadedPath?.write(envPath);
      return lib;
    }
    // NOTE: a versioned symlink such as libcrypto.so.3 can fail to open here;
    // the variable must name the real file.
    stderr.writeln(
      'at_chops warning: $_envVar="$envPath" is set but could not be opened. '
      'Trying the bundled library, then the system names for this OS, if it '
      'has any. '
      'Tip: if the path is a versioned symlink, point to the real file instead: '
      'export $_envVar=\$(realpath "$envPath")',
    );
  }
  final bundled = _tryOpenCodeAsset(_openssl3CodeAssetId);
  if (bundled != null) {
    loadedPath?.write(_openssl3CodeAssetId);
    return bundled;
  }
  return openSystemLibCrypto(
    Platform.operatingSystem,
    _tryOpen,
    loadedPath: loadedPath,
  );
}

/// Returns `true` when [lib] is OpenSSL 3.5.1 or later and supports the
/// ML-KEM-768 algorithm.
///
/// ML-KEM-768 was added to the OpenSSL default provider in OpenSSL 3.5, and
/// at_chops uses it through FFI from 3.5.1 on: on 3.5.0 this returns `false`,
/// so [AtPqc.xWing] uses the pure-Dart backend. Older 3.x builds (e.g. the
/// 3.0.x shipped with Ubuntu 22.04/24.04) load fine but reject
/// `EVP_PKEY_CTX_new_from_name("ML-KEM-768", ...)`.
/// Call this before constructing [MlKem768FfiAlgo] to gate FFI tests or
/// runtime fallback decisions.
bool libCryptoSupportsMlKem768(DynamicLibrary lib) {
  return libCryptoVersionSupportsMlKem768(lib) &&
      _libCryptoSupportsAlgorithm(lib, 'ML-KEM-768');
}

/// Returns `true` when [lib] supports the ML-DSA-65 algorithm.
///
/// ML-DSA-65 was added to the OpenSSL default provider in OpenSSL 3.5.
/// Call this before constructing [MlDsa65FfiAlgo] to gate FFI tests or
/// runtime fallback decisions.
bool libCryptoSupportsMlDsa65(DynamicLibrary lib) {
  return _libCryptoSupportsAlgorithm(lib, 'ML-DSA-65');
}

/// Returns `true` when [lib] can fetch a usable AES-256-GCM cipher.
///
/// Uses `EVP_CIPHER_fetch` — the OpenSSL 3 provider-aware fetch-by-name, the
/// symmetric-cipher analogue of the `EVP_PKEY_CTX_new_from_name` probe used for
/// ML-DSA/ML-KEM. On a FIPS-/policy-restricted libcrypto where the legacy
/// `EVP_aes_256_gcm` symbol still resolves but the cipher is disabled by the
/// active provider, the fetch returns null, so [AtPqc.aesGcm256] falls back to
/// pure-Dart instead of selecting [AesGcm256FfiAlgo] and then throwing a bare
/// [StateError] at encrypt/decrypt.
bool libCryptoSupportsAesGcm(DynamicLibrary lib) {
  return _libCryptoSupportsCipher(lib, 'AES-256-GCM');
}

/// Returns `true` when [lib] can fetch a usable AES-256-CTR cipher.
///
/// Uses `EVP_CIPHER_fetch` — the OpenSSL 3 provider-aware fetch-by-name, the
/// symmetric-cipher analogue of the `EVP_PKEY_CTX_new_from_name` probe used for
/// ML-DSA/ML-KEM. On a FIPS-/policy-restricted libcrypto where the legacy
/// `EVP_aes_256_ctr` symbol still resolves but the cipher is disabled by the
/// active provider, the fetch returns null, so [AtPqc.aesCtr] falls back to
/// pure-Dart instead of selecting [AesCtrFfiAlgo] and then throwing a bare
/// [StateError] at encrypt/decrypt.
bool libCryptoSupportsAesCtr(DynamicLibrary lib) {
  return _libCryptoSupportsCipher(lib, 'AES-256-CTR');
}

/// Returns `true` when [lib] can fetch a usable ChaCha20-Poly1305 cipher.
///
/// Uses the same `EVP_CIPHER_fetch` probe as [libCryptoSupportsAesGcm], so a
/// build without ChaCha20 or a provider that disables it makes
/// [AtPqc.aeadRecordSealer] and [AtPqc.aeadRecordOpener] choose the pure-Dart
/// backend.
bool libCryptoSupportsChaCha20Poly1305(DynamicLibrary lib) {
  return _libCryptoSupportsCipher(lib, 'ChaCha20-Poly1305');
}

bool _libCryptoSupportsAlgorithm(DynamicLibrary lib, String algorithmName) {
  try {
    final ctxNewFromName = lib.lookupFunction<
        Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>),
        Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>)>(
      'EVP_PKEY_CTX_new_from_name',
    );
    final ctxFree = lib.lookupFunction<Void Function(Pointer<Void>),
        void Function(Pointer<Void>)>('EVP_PKEY_CTX_free');

    final Pointer<Utf8> algName = algorithmName.toNativeUtf8();
    try {
      final Pointer<Void> ctx = ctxNewFromName(nullptr, algName, nullptr);
      if (ctx == nullptr) return false;
      ctxFree(ctx);
      return true;
    } finally {
      calloc.free(algName);
    }
  } catch (_) {
    return false;
  }
}

/// Fetch-by-name probe for a symmetric cipher, mirroring
/// [_libCryptoSupportsAlgorithm] but for `EVP_CIPHER`, which uses a distinct
/// fetch/free API (`EVP_CIPHER_fetch`/`EVP_CIPHER_free`) from `EVP_PKEY`.
bool _libCryptoSupportsCipher(DynamicLibrary lib, String cipherName) {
  try {
    final cipherFetch = lib.lookupFunction<
        Pointer<EVP_CIPHER> Function(
            Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>),
        Pointer<EVP_CIPHER> Function(
            Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>)>('EVP_CIPHER_fetch');
    final cipherFree = lib.lookupFunction<Void Function(Pointer<EVP_CIPHER>),
        void Function(Pointer<EVP_CIPHER>)>('EVP_CIPHER_free');

    final Pointer<Utf8> name = cipherName.toNativeUtf8();
    try {
      final Pointer<EVP_CIPHER> cipher = cipherFetch(nullptr, name, nullptr);
      if (cipher == nullptr) return false;
      cipherFree(cipher);
      return true;
    } finally {
      calloc.free(name);
    }
  } catch (_) {
    return false;
  }
}

DynamicLibrary? _tryOpen(String path) {
  try {
    return DynamicLibrary.open(path);
  } catch (_) {
    return null;
  }
}

DynamicLibrary? _tryOpenCodeAsset(String assetId) {
  try {
    return DynamicLibrary.codeAsset(assetId);
  } catch (_) {
    return null;
  }
}
