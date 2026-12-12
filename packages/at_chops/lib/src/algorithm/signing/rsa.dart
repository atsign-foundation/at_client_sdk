import 'dart:typed_data';

import 'package:at_chops/src/algorithm/algo_type.dart';
import 'package:at_chops/src/algorithm/at_algorithm.dart';
import 'package:at_chops/src/algorithm/rsa_core.dart';
import 'package:at_chops/src/key/keys.dart';
import 'package:at_commons/at_commons.dart';
import 'package:pointycastle/asymmetric/api.dart' as pc;

/// RSASSA-PKCS1-v1_5 signing and verification with all key material passed
/// per call. Safe to share as a singleton.
///
/// Key material is DER, matching what [RsaKeyPair] stores base64-encoded — so
/// an existing key pair crosses over with a `base64Decode`:
///
/// ```dart
/// final sig = await RsaSignatureAlgo.rsa2048()
///     .signBytes(message, secretKey: base64Decode(kp.atPrivateKey.privateKey));
/// ```
///
/// [publicKey] bytes are an X.509 `SubjectPublicKeyInfo`; [secretKey] bytes are
/// a PKCS#8 `PrivateKeyInfo`.
///
/// The modulus size is fixed per instance rather than read off the key, because
/// [signingAlgoType] has to answer before any key is in scope. That is also what
/// makes [generateKeyPair] unambiguous, and it lets [signBytes] reject a key
/// whose size contradicts the identifier this instance reports — the alternative
/// is a signature that goes on the wire under the wrong label.
///
/// The one exception is [RsaSignatureAlgo.legacyAnySize], for keys that
/// predate that rule: it takes a modulus of 1024 to 4096 bits and reports
/// [SigningAlgoType.rsa2048] whatever the key's size, the label the `pkam:`
/// verb already takes for a 1024-bit PKAM key. Use [RsaSignatureAlgo.rsa2048]
/// or [RsaSignatureAlgo.rsa4096] for every new key.
///
/// Note `SigningAlgoType.rsa4096` is not in the atServer's `pkam:` grammar,
/// which accepts only `ecc_secp256r1`, `rsa2048`, and `mldsa65`. An
/// [RsaSignatureAlgo.rsa4096] instance is usable for data and envelope
/// signing, but not for PKAM authentication.
///
/// [generateKeyPair] runs RSA key generation on the calling isolate, so it
/// blocks the event loop while it runs. It is a probabilistic prime search with
/// a long tail — usually well under a second at 4096 bits, but occasionally
/// much longer. Prefer generating once and persisting over generating per
/// operation, and run it off the UI isolate.
final class RsaSignatureAlgo implements AtSignatureAlgorithm {
  final SigningAlgoType signingAlgoType;
  String get name => signingAlgoType.name;

  /// Digest used by the PKCS#1 v1.5 construction, and the value for the wire's
  /// `hashingAlgo` field. Always [HashingAlgoType.sha256] or
  /// [HashingAlgoType.sha512].
  final HashingAlgoType hashingAlgoType;

  /// The only modulus size this instance takes, or null for
  /// [RsaSignatureAlgo.legacyAnySize].
  final int? _modulusBits;

  static const int _legacyMinimumModulusBits = 1024;
  static const int _legacyMaximumModulusBits = 4096;

  RsaSignatureAlgo._(
      this.signingAlgoType, this._modulusBits, this.hashingAlgoType) {
    if (hashingAlgoType != HashingAlgoType.sha256 &&
        hashingAlgoType != HashingAlgoType.sha512) {
      throw AtSigningException(
          'Hashing algo $hashingAlgoType is invalid/not supported for RSA '
          'signing — use sha256 or sha512');
    }
  }

  /// 2048-bit RSA. The only RSA size the `pkam:` verb accepts.
  RsaSignatureAlgo.rsa2048({HashingAlgoType hashing = HashingAlgoType.sha256})
      : this._(SigningAlgoType.rsa2048, 2048, hashing);

  /// 4096-bit RSA. Not accepted by the `pkam:` verb — data and envelope
  /// signing only.
  RsaSignatureAlgo.rsa4096({HashingAlgoType hashing = HashingAlgoType.sha256})
      : this._(SigningAlgoType.rsa4096, 4096, hashing);

  /// RSA with a key whose modulus is from 1024 to 4096 bits, reported as
  /// [SigningAlgoType.rsa2048].
  ///
  /// For keys of another size that must keep signing and verifying, such as a
  /// 1024-bit PKAM key (a client authentication signing key).
  /// [generateKeyPair] makes a 2048-bit pair. A key under 1024 bits or over
  /// 4096 bits is refused as the sized constructors refuse a key of the wrong
  /// size: [signBytes] throws [AtSigningException] and [verifyBytes] returns
  /// false.
  RsaSignatureAlgo.legacyAnySize(
      {HashingAlgoType hashing = HashingAlgoType.sha256})
      : this._(SigningAlgoType.rsa2048, null, hashing);

  /// The modulus size, in bits, of [secretKey], the DER bytes of a PKCS#8
  /// `PrivateKeyInfo` holding an RSA key.
  ///
  /// Throws [AtSigningException] if [secretKey] is not a readable RSA private
  /// key.
  static int modulusBitsOf(Uint8List secretKey) =>
      _readPrivateKey(secretKey).modulus!.bitLength;

  /// Generate a fresh key pair of this instance's modulus size, 2048 bits for
  /// [RsaSignatureAlgo.legacyAnySize], with public exponent 65537.
  ///
  /// Returns DER bytes: `publicKey` as X.509 `SubjectPublicKeyInfo`,
  /// `secretKey` as PKCS#8 `PrivateKeyInfo`. Primes are found by trial
  /// division and six fixed-base Miller-Rabin rounds over candidates from a
  /// Fortuna generator seeded from `Random.secure()`.
  @override
  Future<({Uint8List publicKey, Uint8List secretKey})> generateKeyPair() async {
    final pair = generateRsaKeyPair(_modulusBits ?? 2048);
    return (
      publicKey: rsaPublicKeyToDer(pair.publicKey),
      secretKey: rsaPrivateKeyToDer(pair.privateKey),
    );
  }

  /// Sign [message] with [secretKey] (PKCS#8 DER).
  ///
  /// Throws [AtSigningException] if [secretKey] is not parseable, or if its
  /// modulus size is not one this instance takes (the exact size, or 1024 to
  /// 4096 bits for [RsaSignatureAlgo.legacyAnySize]) — signing with a
  /// mismatched key would label the signature with the wrong
  /// [signingAlgoType].
  @override
  Future<Uint8List> signBytes(Uint8List message,
          {required Uint8List secretKey}) async =>
      signBytesSync(message, secretKey: secretKey);

  /// Synchronous [signBytes]. The PKCS#1 v1.5 computation is synchronous, and
  /// this exposes it to callers that cannot await — envelope signing builds a
  /// signed document in a synchronous path.
  Uint8List signBytesSync(Uint8List message, {required Uint8List secretKey}) {
    final pc.RSAPrivateKey key = _parsePrivateKey(secretKey);
    return switch (hashingAlgoType) {
      HashingAlgoType.sha256 => rsaSign(key, message, RsaDigest.sha256),
      HashingAlgoType.sha512 => rsaSign(key, message, RsaDigest.sha512),
      // Unreachable — the constructor admits only the two above. Throwing
      // rather than falling back to sha256 keeps an unexpected digest from
      // being signed under the wrong hashingAlgoType.
      _ => throw AtSigningException(
          'Hashing algo $hashingAlgoType is invalid/not supported'),
    };
  }

  /// Verify [signature] over [message] against [publicKey] (X.509 DER).
  ///
  /// Returns `false` rather than throwing when [publicKey] is unparseable,
  /// when its modulus size is not one this instance takes, when its public
  /// exponent is not below its modulus, or when [signature] is malformed. Both
  /// arguments usually arrive off the wire, where the sender chooses them —
  /// "this did not verify" is the honest answer for every shape of bad input,
  /// and callers should not have to wrap verify in a try/catch to reach it.
  ///
  /// Note the asymmetry with [signBytes], which still throws: a secret key is
  /// local material the caller is responsible for, and there is no `false` to
  /// return in its place.
  @override
  Future<bool> verifyBytes(Uint8List message,
      {required Uint8List signature, required Uint8List publicKey}) async {
    final pc.RSAPublicKey? key = _parsePublicKeyOrNull(publicKey);
    if (key == null) {
      return false;
    }
    try {
      return switch (hashingAlgoType) {
        HashingAlgoType.sha256 =>
          rsaVerify(key, message, signature, RsaDigest.sha256),
        HashingAlgoType.sha512 =>
          rsaVerify(key, message, signature, RsaDigest.sha512),
        // Unreachable — the constructor admits only the two above. Unlike
        // signBytes, false is the safe answer here: nothing gets trusted.
        _ => false,
      };
    } catch (_) {
      // A signature the backend cannot even parse is a failed verification,
      // not an error condition.
      return false;
    }
  }

  static pc.RSAPrivateKey _readPrivateKey(Uint8List der) {
    try {
      return rsaPrivateKeyFromDer(der);
    } catch (e) {
      throw AtSigningException(
          'secretKey is not a readable RSA private key. Expected the raw DER '
          'bytes of a PKCS#8 PrivateKeyInfo — if what you hold is a base64 '
          'string (RsaKeyPair.atPrivateKey.privateKey, or the contents of a '
          '.atKeys file), base64Decode it first. Parse error: ${e.runtimeType}');
    }
  }

  bool _takes(int modulusBits) {
    final int? exact = _modulusBits;
    return exact == null
        ? modulusBits >= _legacyMinimumModulusBits &&
            modulusBits <= _legacyMaximumModulusBits
        : modulusBits == exact;
  }

  pc.RSAPrivateKey _parsePrivateKey(Uint8List der) {
    final pc.RSAPrivateKey key = _readPrivateKey(der);
    final int bits = key.modulus!.bitLength;
    if (!_takes(bits)) {
      throw AtSigningException(_modulusBits == null
          ? 'Cannot sign with a $bits-bit key using '
              'RsaSignatureAlgo.legacyAnySize, which takes only keys of '
              '$_legacyMinimumModulusBits to $_legacyMaximumModulusBits bits.'
          : 'Cannot sign with a $bits-bit key using '
              'RsaSignatureAlgo.${signingAlgoType.name} — the signature would '
              'go on the wire labelled ${signingAlgoType.name}. Construct the '
              'RsaSignatureAlgo whose name matches the key you hold.');
    }
    return key;
  }

  /// Null unless [der] is an X.509 `SubjectPublicKeyInfo` holding an RSA key
  /// of a modulus size this instance takes, whose public exponent is below its
  /// modulus, the upper bound RFC 8017 sets.
  ///
  /// A key of another size was not produced by the algorithm this instance
  /// claims to be, so it cannot have produced a signature this instance should
  /// call valid.
  pc.RSAPublicKey? _parsePublicKeyOrNull(Uint8List der) {
    final pc.RSAPublicKey key;
    try {
      key = rsaPublicKeyFromDer(der);
    } catch (_) {
      return null;
    }
    final BigInt modulus = key.modulus!;
    return _takes(modulus.bitLength) && key.exponent! < modulus ? key : null;
  }
}

/// Data signing and verification using atsign encryption keypair
/// Allowed algorithms are listed in [SigningAlgoType] and [HashingAlgoType]
@Deprecated('Use RsaSignatureAlgo instead. This implements the deprecated '
    'AtSigningAlgorithm interface and will be removed in the next major '
    'release.')
class RsaSigningAlgo implements AtSigningAlgorithm {
  final AsymmetricKeyPair? _encryptionKeyPair;
  final HashingAlgoType _hashingAlgoType;

  RsaSigningAlgo(this._encryptionKeyPair, this._hashingAlgoType);

  @override
  Uint8List sign(Uint8List data) {
    if (_encryptionKeyPair == null) {
      throw AtSigningException(
          'encryption key pair not set for rsa signing algo');
    }
    final rsaPrivateKey =
        rsaPrivateKeyFromBase64(_encryptionKeyPair.atPrivateKey.privateKey);
    switch (_hashingAlgoType) {
      case HashingAlgoType.sha256:
        return rsaSign(rsaPrivateKey, data, RsaDigest.sha256);
      case HashingAlgoType.sha512:
        return rsaSign(rsaPrivateKey, data, RsaDigest.sha512);
      default:
        throw AtSigningException(
            'Hashing algo $_hashingAlgoType is invalid/not supported');
    }
  }

  @override
  bool verify(Uint8List signedData, Uint8List signature, {String? publicKey}) {
    final String publicKeyString;
    if (publicKey != null) {
      publicKeyString = publicKey;
    } else if (_encryptionKeyPair != null) {
      publicKeyString = _encryptionKeyPair.atPublicKey.publicKey;
    } else {
      throw AtSigningVerificationException(
          'Encryption key pair or public key not set for default signing algo');
    }
    final rsaPublicKey = rsaPublicKeyFromBase64(publicKeyString);
    switch (_hashingAlgoType) {
      case HashingAlgoType.sha256:
        return rsaVerify(rsaPublicKey, signedData, signature, RsaDigest.sha256);
      case HashingAlgoType.sha512:
        return rsaVerify(rsaPublicKey, signedData, signature, RsaDigest.sha512);
      default:
        throw AtSigningVerificationException(
            'Invalid hashing algo $_hashingAlgoType provided');
    }
  }
}
