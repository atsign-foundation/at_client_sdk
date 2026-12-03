import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';

Future<void> main() async {
  // Alice generates a key pair. Both public and secret keys are raw bytes.
  final algo = MlDsa65PureDartAlgo();
  final ({Uint8List publicKey, Uint8List secretKey}) kp =
      await algo.generateKeyPair();

  print(
      'Public key (${kp.publicKey.length} bytes): ${base64Encode(kp.publicKey)}');
  print(
      'Secret key (${kp.secretKey.length} bytes): ${base64Encode(kp.secretKey)}');

  // Alice signs a message with her secret key.
  final Uint8List message = Uint8List.fromList(utf8.encode('hello pqc'));
  final Uint8List signature =
      await algo.signBytes(message, secretKey: kp.secretKey);

  print('Signature (${signature.length} bytes): ${base64Encode(signature)}');

  // Bob verifies the signature against Alice's public key.
  final bool ok = await algo.verifyBytes(message,
      signature: signature, publicKey: kp.publicKey);

  print('Verified: $ok');

  // Alice can instead derive her key pair from a 32-byte seed and store only
  // the seed, guarded as carefully as a secret key, since it is the private
  // key.
  final Uint8List seed = algo.newSeed();
  final fromSeed = await algo.keyPairFromSeed(seed);

  // After a restart, the same seed gives back the same key pair.
  final again = await algo.keyPairFromSeed(seed);
  final bool samePair =
      base64Encode(again.publicKey) == base64Encode(fromSeed.publicKey) &&
          base64Encode(again.secretKey) == base64Encode(fromSeed.secretKey);

  print('Seed (${seed.length} bytes) gives the same key pair again: '
      '$samePair');
}
