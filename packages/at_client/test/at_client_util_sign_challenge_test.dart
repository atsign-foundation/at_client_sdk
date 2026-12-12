import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart';
import 'package:test/test.dart';

const _fixtureDir = '../at_chops/test/data/released/at_chops-3.8.0';

/// `AtClientUtil.signChallenge` signs a challenge SHA-256 / PKCS#1 v1.5 with a
/// key of any size at_chops 3.8.0 signed with, as it did.
void main() {
  final signatures = _fixture('signatures.json');
  final challenge = utf8.decode(base64Decode((signatures['messages'] as List)
      .cast<Map<String, dynamic>>()
      .singleWhere((m) => m['id'] == 'short-ascii')['base64'] as String));
  final keys = {
    for (final key
        in (_fixture('keys.json')['keys'] as List).cast<Map<String, dynamic>>())
      key['id'] as String: key,
  };
  final recorded = (signatures['signatures'] as List)
      .cast<Map<String, dynamic>>()
      .where((v) => v['message'] == 'short-ascii' && v['hash'] == 'sha256')
      .toList();

  test('the recorded vectors cover every key size, so no loop below is empty',
      () {
    expect(challenge, challenge.trim(),
        reason: 'the control: trimming leaves this challenge as recorded');
    expect({for (final v in recorded) v['key']}, keys.keys.toSet());
  });

  for (final vector in recorded) {
    final key = keys[vector['key']]!;

    test('${vector['key']} ${vector['entryPoint']}', () {
      final signature = AtClientUtil.signChallenge(
          '  $challenge\n', key['privateKey'] as String);

      expect(signature, vector['signature'],
          reason: 'the signature 3.8.0 made over the trimmed challenge');
    });
  }

  for (final bits in [1024, 2048, 4096]) {
    test('a $bits-bit key signs, and its public key verifies', () async {
      final pair = RsaKeyPair.generate(keySize: bits);

      final signature =
          AtClientUtil.signChallenge(challenge, pair.atPrivateKey.privateKey);

      expect(
          await RsaSignatureAlgo.legacyAnySize().verifyBytes(
              Uint8List.fromList(utf8.encode(challenge)),
              signature: base64Decode(signature),
              publicKey: base64Decode(pair.atPublicKey.publicKey)),
          isTrue);
    });
  }
}

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('$_fixtureDir/$name').readAsStringSync())
        as Map<String, dynamic>;
