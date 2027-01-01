import 'dart:ffi';
import 'dart:typed_data';

import 'package:at_chops/src/algorithm/at_algorithm.dart';
import 'package:at_chops/src/algorithm/at_iv.dart';
import 'package:at_chops/src/algorithm/encryption/aead_algorithm.dart';
import 'package:at_chops/src/algorithm/encryption/aead_algorithm_order.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher_select.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_sealer.dart';
import 'package:at_chops/src/algorithm/encryption/aes.dart';
import 'package:at_chops/src/algorithm/encryption/aes_ctr_ffi_algo.dart';
import 'package:at_chops/src/algorithm/encryption/aes_ctr_ffi_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aes_gcm.dart';
import 'package:at_chops/src/algorithm/encryption/aes_gcm_ffi_algo.dart';
import 'package:at_chops/src/algorithm/encryption/x_wing_ffi.dart';
import 'package:at_chops/src/algorithm/encryption/x_wing_pure_dart.dart';
import 'package:at_chops/src/algorithm/ffi/openssl_loader.dart';
import 'package:at_chops/src/algorithm/ffi/openssl_version.dart';
import 'package:at_chops/src/algorithm/signing/ml_dsa_65_ffi.dart';
import 'package:at_chops/src/algorithm/signing/ml_dsa_65_pure_dart.dart';
import 'package:at_chops/src/key/impl/aes_key.dart';

/// Auto-resolves FFI vs pure-Dart PQ backends; libcrypto probed once on first access.
abstract final class AtPqc {
  static final DynamicLibrary? _lib = tryLoadLibCrypto();
  static final bool _aesGcmSupported =
      _lib != null && libCryptoSupportsAesGcm(_lib!);

  /// X-Wing hybrid KEM — FFI when available, else [XWingPureDartAlgo].
  static final AtKemAlgorithm xWing =
      (_lib != null && libCryptoSupportsMlKem768(_lib!))
          ? XWingFfiAlgo.fromLib(_lib!)
          : XWingPureDartAlgo.instance;

  /// ML-DSA-65 signing — FFI when available, else pure-Dart.
  ///
  /// Typed as [AtSeededSignatureAlgorithm]: `message` is positional; key
  /// material is passed via required named parameters, and
  /// [AtSeededSignatureAlgorithm.keyPairFromSeed] gives both backends' shared
  /// seeded keygen.
  /// Do not downcast to the concrete type — it is an implementation detail.
  static final AtSeededSignatureAlgorithm mlDsa65 =
      (_lib != null && libCryptoSupportsMlDsa65(_lib!))
          ? MlDsa65FfiAlgo.fromLib(_lib!)
          : MlDsa65PureDartAlgo();

  /// AES-256-GCM authenticated encryption — FFI when available, else pure-Dart.
  ///
  /// Because the algorithm requires a key at construction time this is a
  /// factory method rather than a static field.
  ///
  /// **AAD note:** [SymmetricEncryptionAlgorithm] does not carry an `aad`
  /// parameter on its interface. If you need AAD (e.g. for PQ-HPKE), use
  /// [AesGcm256EncryptionAlgo] or [AesGcm256FfiAlgo] directly — both expose
  /// `encrypt`/`decrypt` with `{List<int> aad}`. Routing PQ-HPKE through
  /// [AtPqc] is deferred until the interface is widened to carry AAD.
  static SymmetricEncryptionAlgorithm<Uint8List, Uint8List> aesGcm256(
          AESKey key) =>
      _aesGcmSupported
          ? AesGcm256FfiAlgo.fromLib(_lib!, key)
          : AesGcm256EncryptionAlgo(key);

  static final bool _aesCtrSupported =
      _lib != null && libCryptoSupportsAesCtr(_lib!);

  /// AES-CTR — FFI when available, else pure-Dart. **Confidentiality only:
  /// CTR is unauthenticated.**
  ///
  /// Both backends PKCS7-pad the plaintext prior to encryption, so they are
  /// wire-interchangeable — an invariant a future edit must not break, since
  /// the two ends of a connection may resolve to different backends.
  ///
  /// That interchangeability holds only for a 16-byte IV. Any other IV makes
  /// the choice of backend observable, and in both directions: the pure-Dart
  /// path substitutes 16 zero bytes for a missing IV and right-pads a shorter
  /// one into the counter block, while the FFI path rejects both — with
  /// [AtEncryptionException] on encrypt, [AtDecryptionException] on decrypt;
  /// the two are siblings, so catching one does not catch the other. Callers
  /// that reach this method with an IV they did not choose — one parsed from
  /// a record, or from an older writer — get a failure that depends on
  /// whether the host has libcrypto. Pass exactly 16 bytes.
  static SymmetricEncryptionAlgorithm<Uint8List, Uint8List> aesCtr(
          AESKey key) =>
      _aesCtrSupported
          ? AesCtrFfiAlgo.fromLib(_lib!, key)
          : AESEncryptionAlgo(key);

  /// An incremental AES-CTR cipher over [key] and [iv], or `null` when this
  /// host has no usable libcrypto.
  ///
  /// Unlike [aesCtr] there is no pure-Dart counterpart to fall back to — the
  /// pure-Dart path has no long-lived-context shape — so the caller keeps its
  /// own fallback and this returns `null` rather than choosing one. Callers
  /// own the returned cipher and **must** `dispose()` it; see
  /// [AesCtrFfiCipher] for the contract.
  ///
  /// Raw keystream, no padding: this is *not* wire-compatible with [aesCtr].
  static AesCtrFfiCipher? aesCtrStreamCipher(
          AESKey key, InitialisationVector iv) =>
      _aesCtrSupported ? AesCtrFfiCipher.fromLib(_lib!, key, iv) : null;

  static final Map<AeadAlgorithm, bool> _aeadServedByOpenSsl =
      Map<AeadAlgorithm, bool>.unmodifiable(<AeadAlgorithm, bool>{
    for (final AeadAlgorithm a in AeadAlgorithm.values)
      a: _lib != null && libCryptoServesAeadAlgorithm(_lib!, a),
  });

  /// Every [AeadAlgorithm] once, ordered by how fast this process expects
  /// [aeadRecordSealer] and [aeadRecordOpener] to run it, fastest first.
  ///
  /// The expectation comes from which backend, OpenSSL or pure Dart, serves
  /// each algorithm here and from the CPU capabilities libcrypto reports for
  /// itself (an `OPENSSL_armcap` or `OPENSSL_ia32cap` override included). It
  /// is fixed for the life of the process and is not a measurement: another
  /// host may order them differently.
  ///
  /// With OpenSSL the order is about speed only. Where pure Dart runs both,
  /// ChaCha20-Poly1305 comes first and is the better choice for
  /// security too, since pure-Dart AES-256-GCM takes time that depends on the
  /// key.
  static final List<AeadAlgorithm> aeadAlgorithmsFastestFirst =
      aeadAlgorithmsFastestFirstFor(
          aesGcmOverOpenSsl: _aeadServedByOpenSsl[AeadAlgorithm.aes256Gcm]!,
          chacha20Poly1305OverOpenSsl:
              _aeadServedByOpenSsl[AeadAlgorithm.chacha20Poly1305]!,
          aesGcmHardware: _lib != null &&
              cpuInfoReportsAesGcmHardware(libCryptoCpuInfo(_lib!) ?? ''));

  /// An [AeadRecordSealer] for [algorithm] from a copy of [secret] and [iv]:
  /// OpenSSL when libcrypto supports [algorithm], else pure Dart. Never null;
  /// both backends produce the same records. The caller must `dispose()` the
  /// sealer.
  ///
  /// [secret] must be 32 uniformly random bytes, fresh for every connection and
  /// every direction: never one secret for both directions, never reused after
  /// a reconnect, never a password or a raw shared secret. [iv] is 12 bytes,
  /// need not be secret, and must be the same at both ends.
  ///
  /// Throws [ArgumentError] for a [secret] or [iv] of any other length, and,
  /// when OpenSSL cannot set up the cipher, `AtEncryptionException` or
  /// [StateError].
  static AeadRecordSealer aeadRecordSealer(AeadAlgorithm algorithm,
          {required Uint8List secret, required Uint8List iv}) =>
      aeadRecordSealerWith(
          (Uint8List key) => aeadRecordCipherFor(_lib, algorithm, key,
              servedByOpenSsl: _aeadServedByOpenSsl[algorithm]!),
          secret: secret,
          iv: iv);

  /// An [AeadRecordOpener] for [algorithm] from a copy of [secret] and [iv],
  /// its backend chosen as [aeadRecordSealer] chooses. The caller must
  /// `dispose()` the opener.
  ///
  /// [secret] must be 32 uniformly random bytes, fresh for every connection and
  /// every direction: never one secret for both directions, never reused after
  /// a reconnect, never a password or a raw shared secret. [iv] is 12 bytes,
  /// need not be secret, and must be the same at both ends. See
  /// [AeadRecordOpener] for what an opener cannot notice.
  ///
  /// Throws [ArgumentError] for a [secret] or [iv] of any other length, and,
  /// when OpenSSL cannot set up the cipher, `AtEncryptionException` or
  /// [StateError].
  static AeadRecordOpener aeadRecordOpener(AeadAlgorithm algorithm,
          {required Uint8List secret, required Uint8List iv}) =>
      aeadRecordOpenerWith(
          (Uint8List key) => aeadRecordCipherFor(_lib, algorithm, key,
              servedByOpenSsl: _aeadServedByOpenSsl[algorithm]!),
          secret: secret,
          iv: iv);
}
