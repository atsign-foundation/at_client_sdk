import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:asn1lib/asn1lib.dart';
import 'package:pointycastle/api.dart' as pc;
import 'package:pointycastle/asymmetric/api.dart' as pc;
import 'package:pointycastle/asymmetric/pkcs1.dart' as pc;
import 'package:pointycastle/asymmetric/rsa.dart' as pc;
import 'package:pointycastle/digests/sha256.dart' as pc;
import 'package:pointycastle/digests/sha512.dart' as pc;
import 'package:pointycastle/key_generators/api.dart' as pc;
import 'package:pointycastle/key_generators/rsa_key_generator.dart' as pc;
import 'package:pointycastle/random/fortuna_random.dart' as pc;
import 'package:pointycastle/signers/rsa_signer.dart' as pc;

/// The digest an RSASSA-PKCS1-v1_5 signature is made over.
enum RsaDigest { sha256, sha512 }

// NOTE: stored PKCS#8 keys carry 65537 as the public exponent whatever the
// key's own, and the encoding must stay byte-identical to them.
final BigInt _writtenPublicExponent = BigInt.from(65537);

/// Reads a base64 X.509 `SubjectPublicKeyInfo` holding an RSA key.
pc.RSAPublicKey rsaPublicKeyFromBase64(String spki) =>
    rsaPublicKeyFromDer(base64Decode(spki));

/// Reads a base64 PKCS#8 `PrivateKeyInfo` holding an RSA key.
pc.RSAPrivateKey rsaPrivateKeyFromBase64(String pkcs8) =>
    rsaPrivateKeyFromDer(base64Decode(pkcs8));

/// Reads an X.509 `SubjectPublicKeyInfo` holding an RSA key.
///
/// Positional and lenient: the algorithm identifier is not checked and bytes
/// after the outer sequence are ignored. A malformed input throws whatever the
/// ASN.1 parser or a failed cast throws.
pc.RSAPublicKey rsaPublicKeyFromDer(Uint8List der) {
  final outer = ASN1Parser(der).nextObject() as ASN1Sequence;
  final keyBits = outer.elements[1].contentBytes();
  final rsaKey = ASN1Parser(keyBits).nextObject() as ASN1Sequence;
  final modulus = rsaKey.elements[0] as ASN1Integer;
  final exponent = rsaKey.elements[1] as ASN1Integer;
  return pc.RSAPublicKey(modulus.valueAsBigInteger, exponent.valueAsBigInteger);
}

/// Reads a PKCS#8 `PrivateKeyInfo` holding an RSA key.
///
/// Positional and lenient, as [rsaPublicKeyFromDer] is; only the modulus,
/// private exponent and primes are read.
pc.RSAPrivateKey rsaPrivateKeyFromDer(Uint8List der) {
  final outer = ASN1Parser(der).nextObject() as ASN1Sequence;
  final keyOctets = outer.elements[2].contentBytes();
  final rsaKey = ASN1Parser(keyOctets).nextObject() as ASN1Sequence;
  final modulus = rsaKey.elements[1] as ASN1Integer;
  final privateExponent = rsaKey.elements[3] as ASN1Integer;
  final p = rsaKey.elements[4] as ASN1Integer;
  final q = rsaKey.elements[5] as ASN1Integer;
  return pc.RSAPrivateKey(
      modulus.valueAsBigInteger,
      privateExponent.valueAsBigInteger,
      p.valueAsBigInteger,
      q.valueAsBigInteger);
}

/// Writes [key] as a base64 X.509 `SubjectPublicKeyInfo`.
String rsaPublicKeyToBase64(pc.RSAPublicKey key) =>
    base64Encode(rsaPublicKeyToDer(key));

/// Writes [key] as a base64 PKCS#8 `PrivateKeyInfo`.
String rsaPrivateKeyToBase64(pc.RSAPrivateKey key) =>
    base64Encode(rsaPrivateKeyToDer(key));

/// Writes [key] as an X.509 `SubjectPublicKeyInfo`.
Uint8List rsaPublicKeyToDer(pc.RSAPublicKey key) {
  final rsaKey = ASN1Sequence()
    ..add(ASN1Integer(key.modulus!))
    ..add(ASN1Integer(key.exponent!));
  final spki = ASN1Sequence()
    ..add(_algorithmId())
    ..add(ASN1BitString(rsaKey.encodedBytes));
  return spki.encodedBytes;
}

/// Writes [key] as a PKCS#8 `PrivateKeyInfo`, with the CRT values derived
/// from its primes.
Uint8List rsaPrivateKeyToDer(pc.RSAPrivateKey key) {
  final n = key.modulus!;
  final d = key.privateExponent!;
  final p = key.p!;
  final q = key.q!;
  final rsaKey = ASN1Sequence();
  for (final value in [
    BigInt.zero,
    n,
    _writtenPublicExponent,
    d,
    p,
    q,
    d % (p - BigInt.one),
    d % (q - BigInt.one),
    q.modInverse(p),
  ]) {
    rsaKey.add(ASN1Integer(value));
  }
  final pkcs8 = ASN1Sequence()
    ..add(ASN1Integer(BigInt.zero))
    ..add(_algorithmId())
    ..add(ASN1OctetString(rsaKey.encodedBytes));
  return pkcs8.encodedBytes;
}

ASN1Sequence _algorithmId() => ASN1Sequence()
  ..add(ASN1ObjectIdentifier.fromComponentString('1.2.840.113549.1.1.1'))
  ..add(ASN1Null());

/// Signs [message] with [key], RSASSA-PKCS1-v1_5 over [digest].
Uint8List rsaSign(pc.RSAPrivateKey key, Uint8List message, RsaDigest digest) {
  final signer = _signer(digest)
    ..init(
        true,
        pc.ParametersWithRandom(
            pc.PrivateKeyParameter<pc.RSAPrivateKey>(key), seededRandom()));
  return signer.generateSignature(message).bytes;
}

/// Whether [signature] is [key]'s RSASSA-PKCS1-v1_5 signature over [message]
/// with [digest].
bool rsaVerify(pc.RSAPublicKey key, Uint8List message, Uint8List signature,
    RsaDigest digest) {
  final signer = _signer(digest)
    ..init(
        false,
        pc.ParametersWithRandom(
            pc.PublicKeyParameter<pc.RSAPublicKey>(key), seededRandom()));
  return signer.verifySignature(message, pc.RSASignature(signature));
}

pc.RSASigner _signer(RsaDigest digest) => switch (digest) {
      RsaDigest.sha256 =>
        pc.RSASigner(pc.SHA256Digest(), '0609608648016503040201'),
      RsaDigest.sha512 =>
        pc.RSASigner(pc.SHA512Digest(), '0609608648016503040203'),
    };

/// Encrypts [plaintext], which must fit one block, to [key] with PKCS#1 v1.5
/// padding.
Uint8List rsaEncrypt(pc.RSAPublicKey key, Uint8List plaintext) {
  final cipher = pc.PKCS1Encoding(pc.RSAEngine())
    ..init(
        true,
        pc.ParametersWithRandom(
            pc.PublicKeyParameter<pc.RSAPublicKey>(key), seededRandom()));
  return cipher.process(plaintext);
}

/// Decrypts PKCS#1 v1.5 [ciphertext] with [key], one modulus-sized block at a
/// time, and joins the plaintexts.
Uint8List rsaDecrypt(pc.RSAPrivateKey key, Uint8List ciphertext) {
  final cipher = pc.PKCS1Encoding(pc.RSAEngine())
    ..init(
        false,
        pc.ParametersWithRandom(
            pc.PrivateKeyParameter<pc.RSAPrivateKey>(key), seededRandom()));
  final inSize = cipher.inputBlockSize;
  final blocks = (ciphertext.length + inSize - 1) ~/ inSize;
  final out = Uint8List(blocks * cipher.outputBlockSize);
  var written = 0;
  for (var offset = 0; offset < ciphertext.length; offset += inSize) {
    final length = min(inSize, ciphertext.length - offset);
    written += cipher.processBlock(ciphertext, offset, length, out, written);
  }
  return written == out.length ? out : out.sublist(0, written);
}

/// Generates an RSA key pair with a [bits]-bit modulus and public exponent
/// 65537.
///
/// Primes are searched for by trial division and six fixed-base Miller-Rabin
/// rounds, over candidates drawn from [seededRandom].
({pc.RSAPublicKey publicKey, pc.RSAPrivateKey privateKey}) generateRsaKeyPair(
    int bits) {
  final generator = pc.RSAKeyGenerator()
    ..init(pc.ParametersWithRandom(
        pc.RSAKeyGeneratorParameters(BigInt.from(65537), bits, 12),
        seededRandom()));
  final pc.AsymmetricKeyPair<pc.PublicKey, pc.PrivateKey> pair =
      generator.generateKeyPair();
  return (
    publicKey: pair.publicKey as pc.RSAPublicKey,
    privateKey: pair.privateKey as pc.RSAPrivateKey,
  );
}

/// A Fortuna generator seeded once with 32 bytes from `Random.secure()`.
pc.SecureRandom seededRandom() {
  final source = Random.secure();
  final seed = Uint8List(32);
  for (var i = 0; i < seed.length; i++) {
    seed[i] = source.nextInt(256);
  }
  return pc.FortunaRandom()..seed(pc.KeyParameter(seed));
}
