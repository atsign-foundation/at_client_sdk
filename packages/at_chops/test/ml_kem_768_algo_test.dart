import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_chops/src/algorithm/spec/ml_kem_768_spec.dart';
import 'package:test/test.dart';

void main() {
  group('ML-KEM-768 pure-Dart', () {
    test('encapsulate/decapsulate round-trip yields matching shared secrets',
        () async {
      final MlKem768KeyPair kp = await MlKem768KeyPair.generate();
      final Uint8List pub = base64Decode(kp.atPublicKey.publicKey);
      final Uint8List priv = base64Decode(kp.atPrivateKey.privateKey);

      final algo = MlKem768PureDartAlgo.instance;
      final enc = await algo.encapsulate(pub);
      final Uint8List recovered = await algo.decapsulate(priv, enc.ciphertext);

      expect(recovered, equals(enc.sharedSecret));
      expect(enc.sharedSecret.length, equals(32));
    });

    test('Generated key pair has FIPS 203 key sizes', () async {
      final MlKem768KeyPair kp = await MlKem768KeyPair.generate();
      expect(base64Decode(kp.atPublicKey.publicKey).length, equals(1184));
      expect(base64Decode(kp.atPrivateKey.privateKey).length, equals(2400));
    });

    test('the sizes it checks against are FIPS 203 Table 3', () {
      const MlKem768PureDartAlgo algo = MlKem768PureDartAlgo.instance;
      expect(algo.publicKeyBytes, 1184);
      expect(algo.secretKeyBytes, 2400);
      expect(algo.ciphertextBytes, 1088);
      expect(algo.sharedSecretBytes, 32);
    });

    test(
        'Decapsulating tampered ciphertext does not throw and (per FIPS 203)'
        ' returns an implicit-rejection secret different from the real one',
        () async {
      final MlKem768KeyPair kp = await MlKem768KeyPair.generate();
      final Uint8List pub = base64Decode(kp.atPublicKey.publicKey);
      final Uint8List priv = base64Decode(kp.atPrivateKey.privateKey);

      final algo = MlKem768PureDartAlgo.instance;
      final enc = await algo.encapsulate(pub);

      final Uint8List tampered = Uint8List.fromList(enc.ciphertext);
      tampered[0] ^= 0x01;

      final Uint8List bad = await algo.decapsulate(priv, tampered);
      expect(bad, isNot(equals(enc.sharedSecret)));
      expect(bad.length, equals(32));
    });

    test('encapsulate throws ArgumentError for a too-short public key',
        () async {
      final Uint8List badPub = Uint8List(MlKem768Sizes.publicKeyBytes - 1);
      expect(
          () => MlKem768PureDartAlgo.instance.encapsulate(badPub),
          throwsA(isA<ArgumentError>().having(
              (e) => e.message, 'message', contains('ML-KEM-768 public key'))));
    });

    test('encapsulate throws ArgumentError for a too-long public key',
        () async {
      final Uint8List badPub = Uint8List(MlKem768Sizes.publicKeyBytes + 1);
      expect(
          () => MlKem768PureDartAlgo.instance.encapsulate(badPub),
          throwsA(isA<ArgumentError>().having(
              (e) => e.message, 'message', contains('ML-KEM-768 public key'))));
    });

    test('decapsulate throws ArgumentError for a wrong-length ciphertext',
        () async {
      final MlKem768KeyPair kp = await MlKem768KeyPair.generate();
      final Uint8List priv = base64Decode(kp.atPrivateKey.privateKey);
      final Uint8List badCt = Uint8List(MlKem768Sizes.ciphertextBytes + 1);

      expect(
          () => MlKem768PureDartAlgo.instance.decapsulate(priv, badCt),
          throwsA(isA<ArgumentError>().having(
              (e) => e.message, 'message', contains('ML-KEM-768 ciphertext'))));
    });

    test('decapsulate throws ArgumentError for a wrong-length secret key',
        () async {
      // secretKey length is checked before ciphertext is touched, so a
      // same-length dummy ciphertext suffices — no real encapsulate() needed.
      final Uint8List badSecretKey = Uint8List(2399);
      final Uint8List ct = Uint8List(MlKem768Sizes.ciphertextBytes);

      expect(
          () => MlKem768PureDartAlgo.instance.decapsulate(badSecretKey, ct),
          throwsA(isA<ArgumentError>().having(
              (e) => e.message, 'message', contains('ML-KEM-768 secret key'))));
    });
  });
}
