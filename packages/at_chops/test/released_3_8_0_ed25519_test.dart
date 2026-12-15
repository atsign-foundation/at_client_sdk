import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:better_cryptography/better_cryptography.dart';
import 'package:test/test.dart';

const _fixture = 'test/data/released/at_chops-3.8.0/ed25519.json';

/// Catalogue: features/at_chops/web_compile_and_released_bytes.feature
///
/// Checks this tree's Ed25519 against public keys and signatures written by
/// the published at_chops 3.8.0, captured by
/// `tests/at_chops_vectors/released/3.8.0`.
void main() {
  final fixture = jsonDecode(File(_fixture).readAsStringSync()) as Map;
  final seeds = (fixture['seeds'] as Map).cast<String, String>();
  final messages = (fixture['messages'] as Map).cast<String, String>();
  final vectors = (fixture['vectors'] as List).cast<Map<String, dynamic>>();

  test('the fixture holds a vector for every seed and message', () {
    expect(seeds.keys, ['zeros', 'ascending', 'ones', 'rfc8032-test-1']);
    expect(messages.keys, ['empty', 'short-ascii', 'multi-kilobyte-non-ascii']);
    expect(vectors, hasLength(seeds.length * messages.length));
    expect(base64Decode(messages['empty']!), isEmpty);
  });

  group('an Ed25519 signature is byte-identical to at_chops 3.8.0', () {
    for (final vector in vectors) {
      final id = '${vector['seed']} signing ${vector['message']}';
      test(id, () async {
        final pair = await Ed25519()
            .newKeyPairFromSeed(base64Decode(seeds[vector['seed']]!));
        final algo = Ed25519SigningAlgo()..ed25519KeyPair = pair;

        final signature = await algo.sign(_bytes(messages[vector['message']]!));
        final publicKey = (await pair.extractPublicKey()).bytes;

        expect(base64Encode(signature), vector['signature'],
            reason: 'the signature $id made in 3.8.0');
        expect(base64Encode(publicKey), vector['publicKey'],
            reason: 'the public key $id made in 3.8.0');
      });

      test('$id verifies the 3.8.0 signature', () async {
        final algo = Ed25519SigningAlgo();

        final verified = await algo.verify(
          _bytes(messages[vector['message']]!),
          _bytes(vector['signature'] as String),
          publicKey:
              String.fromCharCodes(base64Decode(vector['publicKey'] as String)),
        );

        expect(verified, isTrue, reason: 'the 3.8.0 signature of $id');
      });
    }
  });
}

Uint8List _bytes(String base64) => Uint8List.fromList(base64Decode(base64));
