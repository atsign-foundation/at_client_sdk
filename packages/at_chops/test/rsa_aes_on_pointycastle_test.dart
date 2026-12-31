import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:asn1lib/asn1lib.dart';
import 'package:at_chops/at_chops.dart';
import 'package:at_chops/src/algorithm/rsa_core.dart';
import 'package:at_chops/src/key/impl/ed25519_key.dart';
import 'package:at_commons/at_commons.dart';
import 'package:pointycastle/asymmetric/api.dart' as pc;
import 'package:test/test.dart';

const _fixtureDir = 'test/data/released/at_chops-3.8.0';

/// Catalogue: features/at_chops/rsa_aes_on_pointycastle.feature
///
/// What the 3.8.0 vectors cannot show by themselves: the encoder against the
/// fixture keys, generated keys, generated key and initialisation vector
/// lengths, and the RSA signer for keys from 1024 to 4096 bits.
void main() {
  final keys = [
    for (final key in _fixture('keys.json')['keys'] as List)
      (key as Map).cast<String, Object?>(),
  ];
  final signatures = _fixture('signatures.json');
  final messages = {
    for (final message in signatures['messages'] as List)
      (message as Map)['id'] as String:
          base64Decode(message['base64'] as String),
  };
  final signatureVectors =
      (signatures['signatures'] as List).cast<Map<String, dynamic>>();

  test('the fixtures hold the keys and signatures these tests run over', () {
    expect(keys.map((k) => k['bits']), [1024, 2048, 2048, 4096]);
    expect(messages, hasLength(3));
    expect(signatureVectors, hasLength(84));
  });

  group('A key pair at_chops writes is encoded as at_chops 3.8.0 encoded it',
      () {
    for (final key in keys) {
      final publicKey = key['publicKey'] as String;
      final privateKey = key['privateKey'] as String;

      test('${key['id']} public key', () {
        final read = rsaPublicKeyFromBase64(publicKey);

        expect(rsaPublicKeyToBase64(read), publicKey,
            reason: 'the SPKI string 3.8.0 wrote for ${key['id']}');
        final again = rsaPublicKeyFromBase64(rsaPublicKeyToBase64(read));
        expect(again.modulus, read.modulus);
        expect(again.exponent, BigInt.from(65537));
        expect(read.modulus!.bitLength, key['bits']);
      });

      test('${key['id']} private key', () {
        final read = rsaPrivateKeyFromBase64(privateKey);

        expect(rsaPrivateKeyToBase64(read), privateKey,
            reason: 'the PKCS#8 string 3.8.0 wrote for ${key['id']}');
        final again = rsaPrivateKeyFromBase64(rsaPrivateKeyToBase64(read));
        expect(again.modulus, read.modulus);
        expect(again.privateExponent, read.privateExponent);
        expect(again.p, read.p);
        expect(again.q, read.q);
        expect(again.modulus, rsaPublicKeyFromBase64(publicKey).modulus,
            reason: 'the private key is the public key\'s pair');
      });
    }
  });

  group('A generated RSA key pair has the requested size and works', () {
    final message = Uint8List.fromList(utf8.encode('a generated key works'));

    for (final bits in [2048, 4096]) {
      test('$bits bits, through RsaKeyPair.generate', () async {
        final pair = RsaKeyPair.generate(keySize: bits);
        final publicKey = rsaPublicKeyFromBase64(pair.atPublicKey.publicKey);
        final privateKey =
            rsaPrivateKeyFromBase64(pair.atPrivateKey.privateKey);

        expect(publicKey.modulus!.bitLength, bits);
        expect(publicKey.exponent, BigInt.from(65537));
        expect(privateKey.modulus, publicKey.modulus);
        expect(privateKey.publicExponent, BigInt.from(65537),
            reason: 'the private exponent inverts 65537');
        expect(
            RsaSignatureAlgo.modulusBitsOf(
                base64Decode(pair.atPrivateKey.privateKey)),
            bits);

        final algo = bits == 2048
            ? RsaSignatureAlgo.rsa2048()
            : RsaSignatureAlgo.rsa4096();
        final signature = await algo.signBytes(message,
            secretKey: base64Decode(pair.atPrivateKey.privateKey));
        expect(
            await algo.verifyBytes(message,
                signature: signature,
                publicKey: base64Decode(pair.atPublicKey.publicKey)),
            isTrue);

        final rsa = RsaEncryptionAlgo.fromKeyPair(pair);
        final ciphertext = rsa.encrypt(message);
        expect(ciphertext, hasLength(bits ~/ 8));
        expect(rsa.decrypt(ciphertext), message);
      });

      test('$bits bits, through RsaSignatureAlgo.generateKeyPair', () async {
        final algo = bits == 2048
            ? RsaSignatureAlgo.rsa2048()
            : RsaSignatureAlgo.rsa4096();
        final pair = await algo.generateKeyPair();
        final publicKey = rsaPublicKeyFromDer(pair.publicKey);

        expect(publicKey.modulus!.bitLength, bits);
        expect(publicKey.exponent, BigInt.from(65537));
        expect(RsaSignatureAlgo.modulusBitsOf(pair.secretKey), bits);
        final signature =
            await algo.signBytes(message, secretKey: pair.secretKey);
        expect(
            await algo.verifyBytes(message,
                signature: signature, publicKey: pair.publicKey),
            isTrue);
      });
    }

    test('two generated key pairs differ', () {
      final a = RsaKeyPair.generate();
      final b = RsaKeyPair.generate();

      expect(a.atPublicKey.publicKey, isNot(b.atPublicKey.publicKey));
      expect(a.atPrivateKey.privateKey, isNot(b.atPrivateKey.privateKey));
    });
  });

  group('Generated keys and initialisation vectors have the requested length',
      () {
    for (final length in [16, 24, 32]) {
      test('AESKey.generate($length)', () {
        final key = AESKey.generate(length);
        final bytes = base64Decode(key.key);

        expect(bytes, hasLength(length));
        expect(key.getLength(), length);
        expect(base64Encode(bytes), key.key);
        expect(AESKey.generate(length).key, isNot(key.key));
      });
    }

    for (final (type, length) in [
      (EncryptionKeyType.aes128, 16),
      (EncryptionKeyType.aes192, 24),
      (EncryptionKeyType.aes256, 32),
    ]) {
      test('AtChopsUtil.generateSymmetricKey($type)', () {
        final key = AtChopsUtil.generateSymmetricKey(type);

        expect(base64Decode(key.key), hasLength(length));
        expect(base64Encode(base64Decode(key.key)), key.key);
      });
    }

    test('Ed25519Key.generate(32)', () {
      final key = Ed25519Key.generate(32);

      expect(base64Decode(key.key), hasLength(32));
      expect(base64Encode(base64Decode(key.key)), key.key);
      expect(Ed25519Key.generate(32).key, isNot(key.key));
    });

    for (final length in [12, 16]) {
      test('InitialisationVector.random($length)', () {
        final iv = InitialisationVector.random(length);

        expect(iv.ivBytes, hasLength(length));
        expect(
            InitialisationVector.fromBase64(base64Encode(iv.ivBytes)).ivBytes,
            iv.ivBytes);
        expect(InitialisationVector.random(length).ivBytes, isNot(iv.ivBytes));
      });

      test('AtChopsUtil.generateRandomIV($length)', () {
        final iv = AtChopsUtil.generateRandomIV(length);

        expect(iv.ivBytes, hasLength(length));
        expect(
            AtChopsUtil.generateIVFromBase64String(base64Encode(iv.ivBytes))
                .ivBytes,
            iv.ivBytes);
        expect(AtChopsUtil.generateRandomIV(length).ivBytes, isNot(iv.ivBytes));
      });
    }
  });

  group('RSA encryption pads each ciphertext differently', () {
    for (final key in keys) {
      test('${key['id']}', () {
        final algo = RsaEncryptionAlgo.fromKeyPair(RsaKeyPair.create(
            key['publicKey'] as String, key['privateKey'] as String));
        final plaintext = Uint8List.fromList(utf8.encode('the same plaintext'));

        final first = algo.encrypt(plaintext);
        final second = algo.encrypt(plaintext);

        expect(first, isNot(second));
        expect(algo.decrypt(first), plaintext);
        expect(algo.decrypt(second), plaintext);
      });
    }
  });

  group('RsaSignatureAlgo.legacySizes', () {
    final hashes = {
      'sha256': HashingAlgoType.sha256,
      'sha512': HashingAlgoType.sha512,
    };

    test('reports rsa2048 and generates a 2048-bit key pair', () async {
      final algo = RsaSignatureAlgo.legacySizes();

      expect(algo.signingAlgoType, SigningAlgoType.rsa2048);
      expect(algo.name, 'rsa2048');
      final pair = await algo.generateKeyPair();
      expect(RsaSignatureAlgo.modulusBitsOf(pair.secretKey), 2048);
    });

    for (final key in keys) {
      for (final messageId in messages.keys) {
        for (final hash in hashes.keys) {
          final recorded = signatureVectors
              .where((v) =>
                  v['key'] == key['id'] &&
                  v['message'] == messageId &&
                  v['hash'] == hash)
              .map((v) => v['signature'] as String)
              .toSet();

          test('${key['id']} $messageId $hash', () async {
            expect(recorded, hasLength(1),
                reason: 'every 3.8.0 entry point made the same signature');
            final algo = RsaSignatureAlgo.legacySizes(hashing: hashes[hash]!);
            final message = messages[messageId]!;
            final publicKey = base64Decode(key['publicKey'] as String);

            final signature = await algo.signBytes(message,
                secretKey: base64Decode(key['privateKey'] as String));

            expect(base64Encode(signature), recorded.single,
                reason: 'the signature 3.8.0 made with ${key['id']}');
            expect(
                await algo.verifyBytes(message,
                    signature: signature, publicKey: publicKey),
                isTrue);
            expect(
                await algo.verifyBytes(Uint8List.fromList([...message, 0x21]),
                    signature: signature, publicKey: publicKey),
                isFalse);
            for (final other in keys.where((k) => k['id'] != key['id'])) {
              expect(
                  await algo.verifyBytes(message,
                      signature: signature,
                      publicKey: base64Decode(other['publicKey'] as String)),
                  isFalse,
                  reason: 'the public key of ${other['id']} does not verify');
            }
          });
        }
      }
    }

    test('refuses a 512-bit key', () async {
      final pair = generateRsaKeyPair(512);
      final secretKey = rsaPrivateKeyToDer(pair.privateKey);
      final publicKey = rsaPublicKeyToDer(pair.publicKey);
      final message = Uint8List.fromList(utf8.encode('too small'));
      final signature = rsaSign(pair.privateKey, message, RsaDigest.sha256);
      expect(rsaVerify(pair.publicKey, message, signature, RsaDigest.sha256),
          isTrue,
          reason: 'the signature is a valid one, so only the size refuses it');
      expect(RsaSignatureAlgo.modulusBitsOf(secretKey), 512);
      final algo = RsaSignatureAlgo.legacySizes();

      await expectLater(
          algo.signBytes(message, secretKey: secretKey),
          throwsA(isA<AtSigningException>()
              .having((e) => e.message, 'message', contains('512-bit'))));
      expect(() => algo.signBytesSync(message, secretKey: secretKey),
          throwsA(isA<AtSigningException>()));
      expect(
          await algo.verifyBytes(message,
              signature: signature, publicKey: publicKey),
          isFalse);
    });

    test('takes a 4096-bit key and refuses one of 4104 bits', () async {
      final message = Uint8List.fromList(utf8.encode('one bit size too big'));
      final algo = RsaSignatureAlgo.legacySizes();
      final key4096 = keys.singleWhere((k) => k['bits'] == 4096);
      final signature = await algo.signBytes(message,
          secretKey: base64Decode(key4096['privateKey'] as String));
      expect(
          await algo.verifyBytes(message,
              signature: signature,
              publicKey: base64Decode(key4096['publicKey'] as String)),
          isTrue,
          reason: 'a 4096-bit key signs and verifies');

      final pair = generateRsaKeyPair(4104);
      final secretKey = rsaPrivateKeyToDer(pair.privateKey);
      final publicKey = rsaPublicKeyToDer(pair.publicKey);
      final oversize = rsaSign(pair.privateKey, message, RsaDigest.sha256);
      expect(rsaVerify(pair.publicKey, message, oversize, RsaDigest.sha256),
          isTrue,
          reason: 'the signature is a valid one, so only the size refuses it');
      expect(RsaSignatureAlgo.modulusBitsOf(secretKey), 4104);

      await expectLater(
          algo.signBytes(message, secretKey: secretKey),
          throwsA(isA<AtSigningException>().having((e) => e.message, 'message',
              allOf(contains('4104-bit'), contains('1024 to 4096')))));
      expect(
          () => algo.signBytesSync(message, secretKey: secretKey),
          throwsA(isA<AtSigningException>().having((e) => e.message, 'message',
              allOf(contains('4104-bit'), contains('1024 to 4096')))));
      expect(
          await algo.verifyBytes(message,
              signature: oversize, publicKey: publicKey),
          isFalse);
    });

    test('a 32768-bit public key does not verify, and is refused quickly',
        () async {
      final message = Uint8List.fromList(utf8.encode('a huge modulus'));
      final algo = RsaSignatureAlgo.legacySizes();
      final fixture = keys.singleWhere((k) => k['id'] == 'rsa2048-a');
      final small = rsaPublicKeyFromBase64(fixture['publicKey'] as String);
      final smallSignature = rsaSign(
          rsaPrivateKeyFromBase64(fixture['privateKey'] as String),
          message,
          RsaDigest.sha256);
      final smallBlock = _bigIntBytes(
          _bytesBigInt(smallSignature).modPow(small.exponent!, small.modulus!),
          256);
      final digestInfo = smallBlock.sublist(smallBlock.indexOf(0, 2) + 1);
      const modulusBytes = 4096;
      final block = Uint8List(modulusBytes)
        ..[1] = 1
        ..fillRange(2, modulusBytes - digestInfo.length - 1, 0xff)
        ..setRange(modulusBytes - digestInfo.length, modulusBytes, digestInfo);
      final root = (BigInt.one << 10922) + (BigInt.one << 10921) + BigInt.two;
      final modulus = root * root * root - _bytesBigInt(block);
      expect(modulus.bitLength, 32768);
      final exponent = BigInt.from(3);
      final signature = _bigIntBytes(root, modulusBytes);
      expect(
          rsaVerify(pc.RSAPublicKey(modulus, exponent), message, signature,
              RsaDigest.sha256),
          isTrue,
          reason: 'the signature is a valid one, so only the size refuses it');

      expect(
          await algo.verifyBytes(message,
              signature: signature, publicKey: _spki(modulus, exponent)),
          isFalse);

      final costly = _spki(modulus, modulus - BigInt.two);
      final watch = Stopwatch()..start();
      final verified = await algo.verifyBytes(message,
          signature: Uint8List(modulusBytes)..[1] = 1, publicKey: costly);
      watch.stop();
      expect(verified, isFalse);
      expect(watch.elapsedMilliseconds, lessThan(1000),
          reason: 'a key over 4096 bits is refused before any arithmetic');
    });

    test('refuses a digest other than sha256 or sha512', () {
      expect(() => RsaSignatureAlgo.legacySizes(hashing: HashingAlgoType.md5),
          throwsA(isA<AtSigningException>()));
    });
  });

  group(
      'RsaSignatureAlgo verifies only with a public exponent below the modulus',
      () {
    final message =
        Uint8List.fromList(utf8.encode('an exponent at or above the modulus'));

    for (final bits in [2048, 4096]) {
      test('a $bits-bit key whose exponent is raised by twice phi(n)',
          () async {
        final fixture = keys.firstWhere((k) => k['bits'] == bits);
        final private =
            rsaPrivateKeyFromBase64(fixture['privateKey'] as String);
        final public = rsaPublicKeyFromBase64(fixture['publicKey'] as String);
        final signature = rsaSign(private, message, RsaDigest.sha256);
        final phi = (private.p! - BigInt.one) * (private.q! - BigInt.one);
        final raised = public.exponent! + phi * BigInt.two;
        expect(raised >= public.modulus!, isTrue);
        expect(
            rsaVerify(pc.RSAPublicKey(public.modulus!, raised), message,
                signature, RsaDigest.sha256),
            isTrue,
            reason: 'the signature is a valid one, so only the exponent '
                'refuses it');

        for (final algo in [
          RsaSignatureAlgo.legacySizes(),
          bits == 2048
              ? RsaSignatureAlgo.rsa2048()
              : RsaSignatureAlgo.rsa4096(),
        ]) {
          expect(
              await algo.verifyBytes(message,
                  signature: signature,
                  publicKey: base64Decode(fixture['publicKey'] as String)),
              isTrue,
              reason: 'the key as published verifies');
          expect(
              await algo.verifyBytes(message,
                  signature: signature,
                  publicKey: _spki(public.modulus!, raised)),
              isFalse);
        }
      });
    }

    test('a 4096-bit key with a million-bit exponent is refused quickly',
        () async {
      final fixture = keys.firstWhere((k) => k['bits'] == 4096);
      final public = rsaPublicKeyFromBase64(fixture['publicKey'] as String);
      final costly =
          _spki(public.modulus!, (BigInt.one << 1000000) + BigInt.one);
      final watch = Stopwatch()..start();
      final verified = await RsaSignatureAlgo.legacySizes().verifyBytes(
          message,
          signature: Uint8List(512)..[1] = 1,
          publicKey: costly);
      watch.stop();
      expect(verified, isFalse);
      expect(watch.elapsedMilliseconds, lessThan(1000),
          reason: 'an exponent at or above the modulus is refused before any '
              'arithmetic');
    });
  });

  group('RsaSignatureAlgo.modulusBitsOf', () {
    for (final key in keys) {
      test('${key['id']}', () {
        expect(
            RsaSignatureAlgo.modulusBitsOf(
                base64Decode(key['privateKey'] as String)),
            key['bits']);
      });
    }

    test('an unreadable key throws AtSigningException', () {
      expect(
          () => RsaSignatureAlgo.modulusBitsOf(
              Uint8List.fromList(utf8.encode('not a key'))),
          throwsA(isA<AtSigningException>()));
      expect(
          () => RsaSignatureAlgo.modulusBitsOf(
              base64Decode(keys.first['publicKey'] as String)),
          throwsA(isA<AtSigningException>()),
          reason: 'a public key is not a private key');
    });
  });
}

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('$_fixtureDir/$name').readAsStringSync())
        as Map<String, dynamic>;

Uint8List _spki(BigInt modulus, BigInt exponent) {
  final rsaKey = ASN1Sequence()
    ..add(ASN1Integer(modulus))
    ..add(ASN1Integer(exponent));
  final algorithm = ASN1Sequence()
    ..add(ASN1ObjectIdentifier.fromComponentString('1.2.840.113549.1.1.1'))
    ..add(ASN1Null());
  return (ASN1Sequence()
        ..add(algorithm)
        ..add(ASN1BitString(rsaKey.encodedBytes)))
      .encodedBytes;
}

BigInt _bytesBigInt(List<int> bytes) =>
    bytes.fold(BigInt.zero, (a, b) => (a << 8) | BigInt.from(b));

Uint8List _bigIntBytes(BigInt value, int length) {
  final out = Uint8List(length);
  var rest = value;
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (rest & BigInt.from(0xff)).toInt();
    rest >>= 8;
  }
  return out;
}
