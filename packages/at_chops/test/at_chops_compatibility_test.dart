import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_commons/at_commons.dart';
import 'package:at_utils/at_logger.dart';
import 'package:pointycastle/asn1.dart';
import 'package:test/test.dart';

const _fixtureDir = 'test/data/released/at_chops-3.8.0';

/// The fixture key `rsa2048-a`, a message at_chops 3.8.0 signed with it and
/// the [hash] signature it made, through `RsaSigningAlgo.sign`.
({AtEncryptionKeyPair keyPair, String data, String signature})
    _recordedRsaSignature(String hash) {
  Map<String, dynamic> fixture(String name) =>
      jsonDecode(File('$_fixtureDir/$name').readAsStringSync())
          as Map<String, dynamic>;
  final key = (fixture('keys.json')['keys'] as List)
      .cast<Map<String, dynamic>>()
      .singleWhere((key) => key['id'] == 'rsa2048-a');
  final signatures = fixture('signatures.json');
  final message = (signatures['messages'] as List)
      .cast<Map<String, dynamic>>()
      .singleWhere((message) => message['id'] == 'short-ascii');
  final signature = (signatures['signatures'] as List)
      .cast<Map<String, dynamic>>()
      .singleWhere((s) =>
          s['key'] == 'rsa2048-a' &&
          s['message'] == 'short-ascii' &&
          s['hash'] == hash &&
          s['entryPoint'] == 'RsaSigningAlgo.sign');
  return (
    keyPair: AtEncryptionKeyPair.create(
        key['publicKey'] as String, key['privateKey'] as String),
    data: utf8.decode(base64Decode(message['base64'] as String)),
    signature: signature['signature'] as String,
  );
}

void main() {
  AtSignLogger.root_level = 'finest';
  group('A group of tests for encryption and decryption', () {
    test('Test rsa encryption/decryption string', () async {
      final atEncryptionKeyPair = AtChopsUtil.generateAtEncryptionKeyPair();
      final atChopsKeys = AtChopsKeys.create(atEncryptionKeyPair, null);
      final atChops = AtChopsImpl(atChopsKeys);
      final data = 'Hello World';

      final encryptionResult =
          await atChops.encryptString(data, EncryptionKeyType.rsa2048);
      expect(encryptionResult.atEncryptionMetaData, isNotNull);
      expect(encryptionResult.result, isNotEmpty);
      expect(encryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.rsa2048);
      expect(encryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'RsaEncryptionAlgo');

      final decryptionResult = await atChops.decryptString(
          encryptionResult.result, EncryptionKeyType.rsa2048);
      expect(decryptionResult.atEncryptionMetaData, isNotNull);
      expect(decryptionResult.result, isNotEmpty);
      expect(decryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.rsa2048);
      expect(decryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'RsaEncryptionAlgo');
      expect(decryptionResult.result, data);
    });

    test('Test symmetric encrypt/decrypt bytes with initialisation vector',
        () async {
      String data = 'Hello World';
      final aesKey = AtChopsUtil.generateSymmetricKey(EncryptionKeyType.aes256);
      final atChopsKeys = AtChopsKeys()..selfEncryptionKey = aesKey;
      final atChops = AtChopsImpl(atChopsKeys);
      final iv = AtChopsUtil.generateRandomIV(16);

      final encryptionResult = await atChops.encryptBytes(
          // ignore: unnecessary_cast
          utf8.encode(data) as Uint8List,
          EncryptionKeyType.aes256,
          iv: iv);
      expect(encryptionResult.atEncryptionMetaData, isNotNull);
      expect(encryptionResult.result, isNotEmpty);
      expect(encryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(encryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(encryptionResult.atEncryptionMetaData.iv, iv);

      final decryptionResult = await atChops.decryptBytes(
          encryptionResult.result, EncryptionKeyType.aes256,
          iv: iv);
      expect(decryptionResult.result, isNotEmpty);
      expect(decryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(decryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(decryptionResult.atEncryptionMetaData.iv, iv);
      expect(utf8.decode(decryptionResult.result), data);
    });

    test('Test symmetric encrypt/decrypt bytes with emoji char', () async {
      String data = 'Hello World🛠';
      final aesKey = AtChopsUtil.generateSymmetricKey(EncryptionKeyType.aes256);
      final atChopsKeys = AtChopsKeys()..selfEncryptionKey = aesKey;
      final atChops = AtChopsImpl(atChopsKeys);
      final iv = AtChopsUtil.generateRandomIV(16);

      final encryptionResult = await atChops.encryptBytes(
          // ignore: unnecessary_cast
          utf8.encode(data) as Uint8List,
          EncryptionKeyType.aes256,
          iv: iv);
      expect(encryptionResult.atEncryptionMetaData, isNotNull);
      expect(encryptionResult.result, isNotEmpty);
      expect(encryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(encryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(encryptionResult.atEncryptionMetaData.iv, iv);

      final decryptionResult = await atChops.decryptBytes(
          encryptionResult.result, EncryptionKeyType.aes256,
          iv: iv);
      expect(decryptionResult.result, isNotEmpty);
      expect(decryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(decryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(decryptionResult.atEncryptionMetaData.iv, iv);
      expect(utf8.decode(decryptionResult.result), data);
    });

    test('Test symmetric encrypt/decrypt bytes with special chars', () async {
      String data = 'Hello World🛠';
      final aesKey = AtChopsUtil.generateSymmetricKey(EncryptionKeyType.aes256);
      final atChopsKeys = AtChopsKeys()..selfEncryptionKey = aesKey;
      final atChops = AtChopsImpl(atChopsKeys);
      final iv = AtChopsUtil.generateRandomIV(16);

      final encryptionResult = await atChops.encryptBytes(
          // ignore: unnecessary_cast
          utf8.encode(data) as Uint8List,
          EncryptionKeyType.aes256,
          iv: iv);
      expect(encryptionResult.atEncryptionMetaData, isNotNull);
      expect(encryptionResult.result, isNotEmpty);
      expect(encryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(encryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(encryptionResult.atEncryptionMetaData.iv, iv);

      final decryptionResult = await atChops.decryptBytes(
          encryptionResult.result, EncryptionKeyType.aes256,
          iv: iv);
      expect(decryptionResult.result, isNotEmpty);
      expect(decryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(decryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(decryptionResult.atEncryptionMetaData.iv, iv);
      expect(utf8.decode(decryptionResult.result), data);
    });

    test('Test symmetric encrypt/decrypt string with initialisation vector',
        () async {
      String data = 'Hello World';
      final aesKey = AtChopsUtil.generateSymmetricKey(EncryptionKeyType.aes256);
      final atChopsKeys = AtChopsKeys()..selfEncryptionKey = aesKey;
      final atChops = AtChopsImpl(atChopsKeys);
      final iv = AtChopsUtil.generateRandomIV(16);

      final encryptionResult =
          await atChops.encryptString(data, EncryptionKeyType.aes256, iv: iv);
      expect(encryptionResult.atEncryptionMetaData, isNotNull);
      expect(encryptionResult.result, isNotEmpty);
      expect(encryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(encryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(encryptionResult.atEncryptionMetaData.iv, iv);

      final decryptionResult = await atChops.decryptString(
          encryptionResult.result, EncryptionKeyType.aes256,
          iv: iv);
      expect(decryptionResult.result, isNotEmpty);
      expect(decryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(decryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(decryptionResult.atEncryptionMetaData.iv, iv);
      expect(decryptionResult.result, data);
    });

    test('Test symmetric encrypt/decrypt string with special chars', () async {
      String data = 'Hello``*+%';
      final aesKey = AtChopsUtil.generateSymmetricKey(EncryptionKeyType.aes256);
      final atChopsKeys = AtChopsKeys()..selfEncryptionKey = aesKey;
      final atChops = AtChopsImpl(atChopsKeys);
      final iv = AtChopsUtil.generateRandomIV(16);

      final encryptionResult =
          await atChops.encryptString(data, EncryptionKeyType.aes256, iv: iv);
      expect(encryptionResult.atEncryptionMetaData, isNotNull);
      expect(encryptionResult.result, isNotEmpty);
      expect(encryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(encryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(encryptionResult.atEncryptionMetaData.iv, iv);

      final decryptionResult = await atChops.decryptString(
          encryptionResult.result, EncryptionKeyType.aes256,
          iv: iv);
      expect(decryptionResult.result, isNotEmpty);
      expect(decryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(decryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(decryptionResult.atEncryptionMetaData.iv, iv);
      expect(decryptionResult.result, data);
    });

    test('Test symmetric encrypt/decrypt string with emoji', () async {
      String data = 'Hello World🛠';
      final aesKey = AtChopsUtil.generateSymmetricKey(EncryptionKeyType.aes256);
      final atChopsKeys = AtChopsKeys()..selfEncryptionKey = aesKey;
      final atChops = AtChopsImpl(atChopsKeys);
      final iv = AtChopsUtil.generateRandomIV(16);

      final encryptionResult =
          await atChops.encryptString(data, EncryptionKeyType.aes256, iv: iv);
      expect(encryptionResult.atEncryptionMetaData, isNotNull);
      expect(encryptionResult.result, isNotEmpty);
      expect(encryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(encryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(encryptionResult.atEncryptionMetaData.iv, iv);

      final decryptionResult = await atChops.decryptString(
          encryptionResult.result, EncryptionKeyType.aes256,
          iv: iv);
      expect(decryptionResult.result, isNotEmpty);
      expect(decryptionResult.atEncryptionMetaData.encryptionKeyType,
          EncryptionKeyType.aes256);
      expect(decryptionResult.atEncryptionMetaData.atEncryptionAlgorithm,
          'AESEncryptionAlgo');
      expect(decryptionResult.atEncryptionMetaData.iv, iv);
      expect(decryptionResult.result, data);
    });

    test('validate decryption behaviour with null iv', () async {
      final aesKey = AtChopsUtil.generateSymmetricKey(EncryptionKeyType.aes256);
      final atChopsKeys = AtChopsKeys()..selfEncryptionKey = aesKey;
      final atChops = AtChopsImpl(atChopsKeys);

      var iv = AtChopsUtil.generateRandomIV(15);
      var utf8EncData = utf8.encode('abcd');
      var encryptionResult = await atChops
          .encryptBytes(utf8EncData, EncryptionKeyType.aes256, iv: iv);

      expect(
          () async => await atChops.decryptBytes(
              encryptionResult.result, EncryptionKeyType.aes256, iv: null),
          throwsA(predicate((e) =>
              e is AtDecryptionException &&
              e.toString().contains(
                  'Initialization vector required for decryption using SymmetricKey'))));
    });

    // A corrupted key fails to decode, and the decoder's message quotes the
    // text it was given. Only the error's type may reach the exception.
    group('a corrupted AES key is not quoted in the exception', () {
      final String key =
          AtChopsUtil.generateSymmetricKey(EncryptionKeyType.aes256).key;
      final String corrupted = '!${key.substring(1)}';
      final AtChopsImpl atChops =
          AtChopsImpl(AtChopsKeys()..selfEncryptionKey = AESKey(corrupted));
      final InitialisationVector iv = AtChopsUtil.generateRandomIV(16);

      Matcher withoutKey<T extends AtException>() => throwsA(predicate((e) =>
          e is T &&
          !e.toString().contains(key.substring(1)) &&
          !e.getTraceMessage().contains(key.substring(1)) &&
          e.message == 'FormatException'));

      test('encryptBytes', () async {
        await expectLater(
            () async => await atChops.encryptBytes(
                utf8.encode('abcd'), EncryptionKeyType.aes256, iv: iv),
            withoutKey<AtEncryptionException>());
      });

      test('decryptBytes', () async {
        await expectLater(
            () async => await atChops.decryptBytes(
                Uint8List(16), EncryptionKeyType.aes256, iv: iv),
            withoutKey<AtDecryptionException>());
      });
    });

    group('a corrupted RSA private key is not quoted in the exception', () {
      final RsaKeyPair keyPair = RsaKeyPair.generate();
      final String key = keyPair.atPrivateKey.privateKey;
      final String corrupted = '!${key.substring(1)}';
      final String publicKey = keyPair.atPublicKey.publicKey;
      final AtChopsImpl atChops = AtChopsImpl(AtChopsKeys.create(
          AtEncryptionKeyPair.create(publicKey, corrupted),
          AtPkamKeyPair.create(publicKey, corrupted)));

      for (final AtSigningMode mode in [
        AtSigningMode.data,
        AtSigningMode.pkam
      ]) {
        test('sign, $mode', () {
          expect(
              () => atChops.sign(AtSigningInput('abcd')..signingMode = mode),
              throwsA(predicate((e) =>
                  e is AtSigningException &&
                  !e.toString().contains(key.substring(1)) &&
                  e.message == 'FormatException')));
        });
      }
    });

    group('an Error raised while using an RSA key is reported by type', () {
      final RsaKeyPair keyPair = RsaKeyPair.generate();
      final String inconsistent =
          _withInconsistentModulus(keyPair.atPrivateKey.privateKey);
      final String publicKey = keyPair.atPublicKey.publicKey;
      final AtChopsImpl atChops = AtChopsImpl(AtChopsKeys.create(
          AtEncryptionKeyPair.create(publicKey, inconsistent),
          AtPkamKeyPair.create(publicKey, inconsistent)));

      test('decryptBytes', () async {
        await expectLater(
            () async => await atChops.decryptBytes(
                Uint8List(256), EncryptionKeyType.rsa2048),
            throwsA(predicate((e) =>
                e is AtDecryptionException && e.message == 'ArgumentError')));
      });

      for (final AtSigningMode mode in [
        AtSigningMode.data,
        AtSigningMode.pkam
      ]) {
        test('sign, $mode', () {
          expect(
              () => atChops.sign(AtSigningInput('abcd')..signingMode = mode),
              throwsA(predicate((e) =>
                  e is AtSigningException && e.message == 'ArgumentError')));
        });
      }
    });

    test('validate encryption/decryption throws AtEncryptionException on unsupported keyName', () async {
      final atChopsKeys = AtChopsKeys();
      final atChops = AtChopsImpl(atChopsKeys);
      
      expect(
          () async => await atChops.encryptString(
              'data', EncryptionKeyType.rsa2048, keyName: 'invalidKeyName'),
          throwsA(predicate((e) =>
              e is AtEncryptionException &&
              e.toString().contains('Encryption keypair not found for keyName: invalidKeyName'))));

      expect(
          () async => await atChops.encryptString(
              'data', EncryptionKeyType.aes256, keyName: 'invalidAesKey', iv: AtChopsUtil.generateRandomIV(16)),
          throwsA(predicate((e) =>
              e is AtEncryptionException &&
              e.toString().contains('Symmetric key not found for keyName: invalidAesKey'))));
    });
  });

  group('A group of tests for data signing and verification', () {
    test(
        'Test MlDsa65PureDartAlgo algorithm-level verifyBytes accepts a valid signature and rejects a tampered one',
        () async {
      final algo = MlDsa65PureDartAlgo();
      final keyPair = await algo.generateKeyPair();
      final data = Uint8List.fromList(utf8.encode('mldsa65 dispatch test'));
      final signature =
          await algo.signBytes(data, secretKey: keyPair.secretKey);

      final verified = await algo.verifyBytes(data,
          signature: signature, publicKey: keyPair.publicKey);
      expect(verified, true);

      final tamperedData =
          Uint8List.fromList(utf8.encode('mldsa65 tampered data'));
      final tamperedVerified = await algo.verifyBytes(tamperedData,
          signature: signature, publicKey: keyPair.publicKey);
      expect(tamperedVerified, false);
    });

    test('Test sign() and verify() with default algorithms', () {
      final recorded = _recordedRsaSignature('sha256');
      final data = recorded.data;
      final encryptionKeypair = recorded.keyPair;
      final atChopsKeys = AtChopsKeys.create(encryptionKeypair, null);
      final atChops = AtChopsImpl(atChopsKeys);

      AtSigningInput signingInput = AtSigningInput(data);
      signingInput.signingAlgorithm =
          DefaultSigningAlgo(encryptionKeypair, signingInput.hashingAlgoType);
      final signingResult = atChops.sign(signingInput);
      expect(signingResult.atSigningMetaData, isNotNull);
      expect(signingResult.result, recorded.signature,
          reason: 'the signature at_chops 3.8.0 made');
      expect(signingResult.atSigningResultType, AtSigningResultType.bytes);
      expect(signingResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(signingResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha256);

      AtSigningVerificationInput? verificationInput =
          AtSigningVerificationInput(data, base64Decode(signingResult.result),
              encryptionKeypair.atPublicKey.publicKey);
      verificationInput.signingAlgorithm = DefaultSigningAlgo(
          encryptionKeypair, verificationInput.hashingAlgoType);
      AtSigningResult verificationResult = atChops.verify(verificationInput);
      expect(verificationResult.atSigningMetaData, isNotNull);
      expect(verificationResult.atSigningResultType, AtSigningResultType.bool);
      expect(verificationResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(verificationResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha256);
      expect(verificationResult.result, true);
    });

    test(
        'Test sign() and verify() with signingAlgo - rsa2048 and hashing algo - sha256',
        () {
      final recorded = _recordedRsaSignature('sha256');
      final data = recorded.data;
      final encryptionKeypair = recorded.keyPair;
      final atChopsKeys = AtChopsKeys.create(encryptionKeypair, null);
      final atChops = AtChopsImpl(atChopsKeys);

      AtSigningInput signingInput = AtSigningInput(data);
      signingInput.signingAlgoType = SigningAlgoType.rsa2048;
      signingInput.hashingAlgoType = HashingAlgoType.sha256;
      AtSigningAlgorithm signingAlgorithm =
          DefaultSigningAlgo(encryptionKeypair, signingInput.hashingAlgoType);
      signingInput.signingAlgorithm = signingAlgorithm;
      final signingResult = atChops.sign(signingInput);
      expect(signingResult.atSigningMetaData, isNotNull);
      expect(signingResult.result, recorded.signature,
          reason: 'the signature at_chops 3.8.0 made');
      expect(signingResult.atSigningResultType, AtSigningResultType.bytes);
      expect(signingResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(signingResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha256);

      AtSigningVerificationInput? verificationInput =
          AtSigningVerificationInput(data, base64Decode(signingResult.result),
              encryptionKeypair.atPublicKey.publicKey);
      verificationInput.signingAlgoType = SigningAlgoType.rsa2048;
      verificationInput.hashingAlgoType = HashingAlgoType.sha256;
      AtSigningAlgorithm verifyAlgorithm = DefaultSigningAlgo(
          encryptionKeypair, verificationInput.hashingAlgoType);
      verificationInput.signingAlgorithm = verifyAlgorithm;
      AtSigningResult verificationResult = atChops.verify(verificationInput);
      expect(verificationResult.atSigningMetaData, isNotNull);
      expect(verificationResult.atSigningResultType, AtSigningResultType.bool);
      expect(verificationResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(verificationResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha256);
      expect(verificationResult.result, true);
    });

    test(
        'Test sign() and verify() with signingAlgo - rsa2048 and hashing algo - sha512',
        () {
      final recorded = _recordedRsaSignature('sha512');
      final data = recorded.data;
      final encryptionKeypair = recorded.keyPair;
      final atChopsKeys = AtChopsKeys.create(encryptionKeypair, null);
      final atChops = AtChopsImpl(atChopsKeys);

      AtSigningInput signingInput = AtSigningInput(data);
      signingInput.signingAlgoType = SigningAlgoType.rsa2048;
      signingInput.hashingAlgoType = HashingAlgoType.sha512;
      AtSigningAlgorithm signingAlgorithm =
          DefaultSigningAlgo(encryptionKeypair, signingInput.hashingAlgoType);
      signingInput.signingAlgorithm = signingAlgorithm;
      final signingResult = atChops.sign(signingInput);
      expect(signingResult.atSigningMetaData, isNotNull);
      expect(signingResult.result, recorded.signature,
          reason: 'the signature at_chops 3.8.0 made');
      expect(signingResult.atSigningResultType, AtSigningResultType.bytes);
      expect(signingResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(signingResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha512);

      AtSigningVerificationInput? verificationInput =
          AtSigningVerificationInput(data, base64Decode(signingResult.result),
              encryptionKeypair.atPublicKey.publicKey);
      verificationInput.signingAlgoType = SigningAlgoType.rsa2048;
      verificationInput.hashingAlgoType = HashingAlgoType.sha512;
      AtSigningAlgorithm verifyAlgorithm = DefaultSigningAlgo(
          encryptionKeypair, verificationInput.hashingAlgoType);
      verificationInput.signingAlgorithm = verifyAlgorithm;
      AtSigningResult verificationResult = atChops.verify(verificationInput);
      expect(verificationResult.atSigningMetaData, isNotNull);
      expect(verificationResult.atSigningResultType, AtSigningResultType.bool);
      expect(verificationResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(verificationResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha512);
      expect(verificationResult.result, true);
    });

    test(
        'Negative test - verify() fails when verifying sha256 sign using sha512',
        () {
      final data = 'data is important';
      final encryptionKeypair = AtChopsUtil.generateAtEncryptionKeyPair();
      final atChopsKeys = AtChopsKeys.create(encryptionKeypair, null);
      final atChops = AtChopsImpl(atChopsKeys);

      AtSigningInput signingInput = AtSigningInput(data);
      signingInput.signingAlgoType = SigningAlgoType.rsa2048;
      signingInput.hashingAlgoType = HashingAlgoType.sha256;
      signingInput.signingAlgorithm =
          DefaultSigningAlgo(encryptionKeypair, signingInput.hashingAlgoType);
      final signingResult = atChops.sign(signingInput);

      AtSigningVerificationInput? verificationInput =
          AtSigningVerificationInput(data, base64Decode(signingResult.result),
              encryptionKeypair.atPublicKey.publicKey);
      verificationInput.signingAlgoType = SigningAlgoType.rsa2048;
      verificationInput.hashingAlgoType = HashingAlgoType.sha512;
      verificationInput.signingAlgorithm = DefaultSigningAlgo(
          encryptionKeypair, verificationInput.hashingAlgoType);

      AtSigningResult verificationResult = atChops.verify(verificationInput);
      expect(verificationResult.atSigningMetaData, isNotNull);
      expect(verificationResult.atSigningResultType, AtSigningResultType.bool);
      expect(verificationResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(verificationResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha512);
      expect(verificationResult.result, false);
    });

    test(
        'Negative test - verify() fails when verifying sha512 sign using sha256',
        () {
      final data = 'data atad';
      final encryptionKeypair = AtChopsUtil.generateAtEncryptionKeyPair();
      final atChopsKeys = AtChopsKeys.create(encryptionKeypair, null);
      final atChops = AtChopsImpl(atChopsKeys);

      AtSigningInput signingInput = AtSigningInput(data);
      signingInput.signingAlgoType = SigningAlgoType.rsa2048;
      signingInput.hashingAlgoType = HashingAlgoType.sha512;
      signingInput.signingAlgorithm =
          DefaultSigningAlgo(encryptionKeypair, signingInput.hashingAlgoType);
      final signingResult = atChops.sign(signingInput);

      AtSigningVerificationInput? verificationInput =
          AtSigningVerificationInput(data, base64Decode(signingResult.result),
              encryptionKeypair.atPublicKey.publicKey);
      verificationInput.signingAlgoType = SigningAlgoType.rsa2048;
      verificationInput.hashingAlgoType = HashingAlgoType.sha256;
      verificationInput.signingAlgorithm = DefaultSigningAlgo(
          encryptionKeypair, verificationInput.hashingAlgoType);

      AtSigningResult verificationResult = atChops.verify(verificationInput);
      expect(verificationResult.atSigningMetaData, isNotNull);
      expect(verificationResult.atSigningResultType, AtSigningResultType.bool);
      expect(verificationResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(verificationResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha256);
      expect(verificationResult.result, false);
    });

    test('Negative test - verify() fails with sha256 as hashing algo', () {
      final data = 'random data string';
      final encryptionKeypair = AtChopsUtil.generateAtEncryptionKeyPair();
      final atChopsKeys = AtChopsKeys.create(encryptionKeypair, null);
      final atChops = AtChopsImpl(atChopsKeys);

      AtSigningVerificationInput? verificationInput =
          AtSigningVerificationInput(
              data, 'dummysignature', encryptionKeypair.atPublicKey.publicKey);
      verificationInput.signingAlgoType = SigningAlgoType.rsa2048;
      verificationInput.hashingAlgoType = HashingAlgoType.sha256;
      AtSigningAlgorithm verifyAlgorithm = DefaultSigningAlgo(
          encryptionKeypair, verificationInput.hashingAlgoType);
      verificationInput.signingAlgorithm = verifyAlgorithm;

      AtSigningResult verificationResult = atChops.verify(verificationInput);
      expect(verificationResult.atSigningMetaData, isNotNull);
      expect(verificationResult.atSigningResultType, AtSigningResultType.bool);
      expect(verificationResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(verificationResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha256);
      expect(verificationResult.result, false);
    });

    test('Negative test - verify() fails with sha512 as hashing algo', () {
      final data = 'some other random data string';
      final encryptionKeypair = AtChopsUtil.generateAtEncryptionKeyPair();
      final atChopsKeys = AtChopsKeys.create(encryptionKeypair, null);
      final atChops = AtChopsImpl(atChopsKeys);

      AtSigningVerificationInput? verificationInput =
          AtSigningVerificationInput(data, 'newdummysignature',
              encryptionKeypair.atPublicKey.publicKey);
      verificationInput.signingAlgoType = SigningAlgoType.rsa2048;
      verificationInput.hashingAlgoType = HashingAlgoType.sha512;
      AtSigningAlgorithm verifyAlgorithm = DefaultSigningAlgo(
          encryptionKeypair, verificationInput.hashingAlgoType);
      verificationInput.signingAlgorithm = verifyAlgorithm;

      AtSigningResult verificationResult = atChops.verify(verificationInput);
      expect(verificationResult.atSigningMetaData, isNotNull);
      expect(verificationResult.atSigningResultType, AtSigningResultType.bool);
      expect(verificationResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(verificationResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha512);
      expect(verificationResult.result, false);
    });

    test('Negative test - verify() fails with incorrect publicKey', () {
      final data = 'data does not matter';
      final encryptionKeypair = AtChopsUtil.generateAtEncryptionKeyPair();
      final anotherEncryptionKeypair =
          AtChopsUtil.generateAtEncryptionKeyPair();
      AtEncryptionKeyPair dummyKeyPair = AtEncryptionKeyPair.create(
          encryptionKeypair.atPrivateKey.privateKey, '');
      final atChopsKeys = AtChopsKeys.create(dummyKeyPair, null);
      final atChops = AtChopsImpl(atChopsKeys);

      AtSigningInput signingInput = AtSigningInput(data);
      signingInput.signingAlgorithm =
          DefaultSigningAlgo(encryptionKeypair, signingInput.hashingAlgoType);
      final signingResult = atChops.sign(signingInput);

      AtSigningVerificationInput? verificationInput =
          AtSigningVerificationInput(data, base64Decode(signingResult.result),
              anotherEncryptionKeypair.atPublicKey.publicKey);
      verificationInput.signingAlgorithm = DefaultSigningAlgo(
          encryptionKeypair, verificationInput.hashingAlgoType);

      AtSigningResult verificationResult = atChops.verify(verificationInput);
      expect(verificationResult.atSigningMetaData, isNotNull);
      expect(verificationResult.atSigningResultType, AtSigningResultType.bool);
      expect(verificationResult.atSigningMetaData.signingAlgoType,
          SigningAlgoType.rsa2048);
      expect(verificationResult.atSigningMetaData.hashingAlgoType,
          HashingAlgoType.sha256);
      expect(verificationResult.result, false);
    });

    test('Negative test - sign() fails without encryptionKeypair', () {
      final atChopsKeys = AtChopsKeys.create(null, null);
      final atChops = AtChopsImpl(atChopsKeys);

      AtSigningInput signingInput = AtSigningInput('abcde');
      signingInput.signingAlgorithm =
          DefaultSigningAlgo(null, signingInput.hashingAlgoType);
      expect(
          () => atChops.sign(signingInput),
          throwsA(isA<AtSigningException>().having((e) => e.toString(),
              'message', 'Exception: encryption key pair not set for rsa signing algo')));
    });

    test('Negative test - sign() with incorrect DataType', () {
      final atChopsKeys = AtChopsKeys.create(null, null);
      final atChops = AtChopsImpl(atChopsKeys);
      final encryptionKeypair = AtChopsUtil.generateAtEncryptionKeyPair();

      AtSigningInput signingInput = AtSigningInput(213456777);
      signingInput.signingAlgorithm =
          DefaultSigningAlgo(encryptionKeypair, signingInput.hashingAlgoType);
      expect(
          () => atChops.sign(signingInput),
          throwsA(isA<InvalidDataException>().having((e) => e.toString(),
              'message', 'Exception: Unrecognized type of data: 213456777')));
    });
  });
}

/// [key], a base64 PKCS#8 RSA private key, with its modulus changed so that
/// it no longer equals p * q.
String _withInconsistentModulus(String key) {
  final ASN1Sequence outer =
      ASN1Parser(base64Decode(key)).nextObject() as ASN1Sequence;
  final ASN1Sequence inner = ASN1Parser(
          (outer.elements![2] as ASN1OctetString).valueBytes)
      .nextObject() as ASN1Sequence;
  final List<BigInt> values = [
    for (final e in inner.elements!) (e as ASN1Integer).integer!
  ];
  values[1] += BigInt.two;
  return base64Encode(ASN1Sequence(elements: [
    ASN1Integer((outer.elements![0] as ASN1Integer).integer!),
    outer.elements![1],
    ASN1OctetString(
        octets: ASN1Sequence(elements: [
      for (final v in values) ASN1Integer(v)
    ]).encode()),
  ]).encode());
}
