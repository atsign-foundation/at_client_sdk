// SPIKE: hardware-held APKAM keys. Not reviewed, no decisions row yet.
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_auth/src/enroll/apkam_possession_proof.dart'
    show apkamPossessionSignable;
import 'package:at_chops/at_chops.dart';
import 'package:at_commons/at_commons.dart' show AtSigningException;

/// The token a keyfile's private authentication material carries in its
/// `operations` to say where the private half is held, followed by the
/// custody name: `custody:tpm2`.
///
/// Material with no such entry is held in the keyfile itself.
const String apkamCustodyOperationPrefix = 'custody:';

/// Signs as one enrollment's client authentication signing key (APKAM),
/// wherever the private half is held.
///
/// The seam a hardware key store signs through: the private half of a key
/// held in a TPM, a secure enclave or a secure element is never a string a
/// caller could pass to a signing routine.
abstract class ApkamSigner {
  /// The algorithm the `pkam:` and `enroll:` verbs name for this key.
  SigningAlgoType get algorithm;

  /// The public half as the wire spells it for [algorithm]: base64 X.509 for
  /// `rsa2048`, the SEC1 point in hex for `ecc_secp256r1`.
  String get publicKey;

  /// The signature over [message] as the `pkam:` verb carries it.
  Future<String> sign(Uint8List message);
}

/// An APKAM key whose private half is held outside the keyfile, as the
/// keyfile records it.
final class HardwareApkamKey {
  /// The name of the key store holding the private half, e.g. `tpm2`.
  final String custody;

  final SigningAlgoType algorithm;

  /// The public half as the keyfile stores it: the raw key bytes, which are
  /// the X.509 DER for `rsa2048` and the 65-byte SEC1 point for
  /// `ecc_secp256r1`.
  final Uint8List publicKeyBytes;

  /// What the key store needs to find the private half again. Opaque to
  /// everything but the store named by [custody], and useless without the
  /// hardware that made it.
  final Uint8List reference;

  const HardwareApkamKey({
    required this.custody,
    required this.algorithm,
    required this.publicKeyBytes,
    required this.reference,
  });

  /// The public half as the wire spells it for [algorithm].
  String get wirePublicKey => apkamWirePublicKey(algorithm, publicKeyBytes);
}

/// A key store that mints APKAM keys it never releases, and signs with them.
///
/// Implemented once per kind of hardware, in a platform package: this
/// library is platform-neutral and names no device.
abstract class ApkamHardware {
  /// The custody name this store files its keys under, e.g. `tpm2`.
  String get custody;

  /// Mints a key of [algorithm] inside the hardware.
  ///
  /// Throws [AtSigningException] for an algorithm the hardware cannot hold.
  Future<HardwareApkamKey> mint(SigningAlgoType algorithm);

  /// A signer for [key], which this store minted on this hardware.
  Future<ApkamSigner> signerFor(HardwareApkamKey key);
}

/// [publicKeyBytes] as the wire spells a public key of [algorithm].
String apkamWirePublicKey(SigningAlgoType algorithm, Uint8List publicKeyBytes) {
  switch (algorithm) {
    case SigningAlgoType.rsa2048:
      return base64Encode(publicKeyBytes);
    case SigningAlgoType.ecc_secp256r1:
      if (publicKeyBytes.length != 65 || publicKeyBytes[0] != 0x04) {
        throw AtSigningException('an ecc_secp256r1 APKAM public key must be '
            'the 65-byte uncompressed SEC1 point');
      }
      return _hex(publicKeyBytes);
    default:
      throw AtSigningException('no hardware APKAM key is spelled for '
          '${algorithm.name}: this build holds rsa2048 or ecc_secp256r1 '
          'in hardware');
  }
}

/// An ECDSA P-256 signature as the `pkam:` verb carries it for
/// `ecc_secp256r1`: [r] then [s], each as 64 hex characters, and the base64
/// of those 128 ASCII characters.
///
/// A cross-tier contract: this is what the atServer's verifier reads, so the
/// width, the order and the case are frozen.
String eccPkamSignature(BigInt r, BigInt s) {
  String fixed(BigInt v) {
    final hex = v.toRadixString(16);
    if (v.isNegative || hex.length > 64) {
      throw AtSigningException(
          'an ecc_secp256r1 signature component is out of range');
    }
    return hex.padLeft(64, '0');
  }

  return base64Encode(ascii.encode('${fixed(r)}${fixed(s)}'));
}

/// `r` and `s` out of the DER `ECDSA-Sig-Value` most hardware returns.
({BigInt r, BigInt s}) eccSignatureFromDer(Uint8List der) {
  var offset = 0;
  int readLength() {
    final first = der[offset++];
    if (first < 0x80) return first;
    var length = 0;
    for (var i = 0; i < (first & 0x7f); i++) {
      length = (length << 8) | der[offset++];
    }
    return length;
  }

  BigInt readInteger() {
    if (der[offset++] != 0x02) {
      throw AtSigningException('not a DER ECDSA signature: expected INTEGER');
    }
    final length = readLength();
    var value = BigInt.zero;
    for (var i = 0; i < length; i++) {
      value = (value << 8) | BigInt.from(der[offset++]);
    }
    return value;
  }

  try {
    if (der[offset++] != 0x30) {
      throw AtSigningException('not a DER ECDSA signature: expected SEQUENCE');
    }
    readLength();
    final r = readInteger();
    final s = readInteger();
    return (r: r, s: s);
  } on RangeError {
    throw AtSigningException('not a DER ECDSA signature: truncated');
  }
}

/// What an `enroll:update` carries to prove [signer] holds the private half
/// of the key it is installing on [enrollmentId].
///
/// The hardware form of `apkamPossessionSignature`: the same signable, signed
/// by a key whose private half cannot be passed in.
Future<String> apkamPossessionSignatureWith(
  ApkamSigner signer, {
  required String enrollmentId,
}) =>
    signer.sign(Uint8List.fromList(utf8.encode(apkamPossessionSignable(
        enrollmentId: enrollmentId,
        apkamPublicKey: signer.publicKey,
        signingAlgo: signer.algorithm.name))));

String _hex(Uint8List bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
