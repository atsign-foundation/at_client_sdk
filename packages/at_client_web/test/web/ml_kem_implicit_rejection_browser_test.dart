@TestOn('browser')
library;

import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:test/test.dart';

String _hex(List<int> bytes) =>
    bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List _flipFirstByte(Uint8List ciphertext) =>
    Uint8List.fromList(ciphertext)..[0] ^= 0x01;

/// Catalogue: features/at_chops/ml_kem_implicit_rejection.feature
void main() {
  group(
      'In a browser, ML-KEM decapsulates a tampered ciphertext to '
      'SHAKE256(z || ciphertext)', () {
    final Uint8List seed =
        Uint8List.fromList(List<int>.generate(64, (int i) => i));
    final Uint8List randomness =
        Uint8List.fromList(List<int>.generate(32, (int i) => 0x80 + i));

    test('ML-KEM-768', () async {
      const MlKem768PureDartAlgo algo = MlKem768PureDartAlgo.instance;
      final ({Uint8List publicKey, Uint8List secretKey}) keyPair =
          await algo.generateKeyPair(seed);
      final ({Uint8List ciphertext, Uint8List sharedSecret}) sealed =
          await algo.encapsulateDerand(keyPair.publicKey, randomness);

      final Uint8List rejected = await algo.decapsulate(
          keyPair.secretKey, _flipFirstByte(sealed.ciphertext));

      expect(_hex(sealed.sharedSecret),
          'ef91db44b6cd5b2c50f483481a3d6e2a08cc149764fcb8dc568851332da45ed9');
      expect(_hex(rejected),
          '016b585c8abc901fa45387c496d0ed74332aa06501ace2bb65ab9f8458a35bfc');
    });

    test('ML-KEM-1024', () async {
      const MlKem1024PureDartAlgo algo = MlKem1024PureDartAlgo.instance;
      final ({Uint8List publicKey, Uint8List secretKey}) keyPair =
          await algo.generateKeyPair(seed);
      final ({Uint8List ciphertext, Uint8List sharedSecret}) sealed =
          await algo.encapsulateDerand(keyPair.publicKey, randomness);

      final Uint8List rejected = await algo.decapsulate(
          keyPair.secretKey, _flipFirstByte(sealed.ciphertext));

      expect(_hex(sealed.sharedSecret),
          '7d9404fdb9a12fafe778c3cec2c017de229fdb1c8564964830db5541970e8079');
      expect(_hex(rejected),
          'd35f7dfb8f0945bf574a3b2ae51630bb7766e769b68cb6983bab3e337f4b97dc');
    });
  });
}
