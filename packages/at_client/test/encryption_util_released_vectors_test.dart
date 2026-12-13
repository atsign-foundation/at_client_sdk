import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/src/util/encryption_util.dart';
import 'package:test/test.dart';

const _fixtureDir = '../at_chops/test/data/released/at_chops-3.8.0';

/// Checks `EncryptionUtil` against vectors written by the published at_chops
/// 3.8.0, which the at_chops package's own vectors test also runs: what the
/// util adds to the algorithm classes is the key and IV encodings, the legacy
/// IV when none is given, and the base64 and UTF-8 framing.
void main() {
  final keys = {
    for (final key in _fixture('keys.json')['keys'] as List)
      (key as Map)['id'] as String: key.cast<String, Object?>(),
  };
  final aes = _fixture('aes.json');
  final aesKeys = {
    for (final key in aes['keys'] as List)
      (key as Map)['id'] as String: key['base64'] as String,
  };
  final ivs = {
    for (final iv in aes['ivs'] as List)
      (iv as Map)['id'] as String: iv['base64'] as String,
  };
  final strings = {
    for (final string in aes['strings'] as List)
      (string as Map)['id'] as String: string['text'] as String,
  };
  final encryptions = (aes['encryptions'] as List)
      .cast<Map<String, dynamic>>()
      .where((vector) => vector['path'] == 'StringAESEncryptor.encrypt')
      .toList();

  test('the vectors are present, so no loop below is empty', () {
    expect(keys.keys, ['rsa1024', 'rsa2048-a', 'rsa2048-b', 'rsa4096']);
    expect(encryptions, hasLength(28));
    expect(encryptions.where((v) => v['iv'] == 'legacy'), hasLength(14));
    expect(encryptions.where((v) => v['outcome']['result'] == 'returned'),
        hasLength(24));
  });

  group('EncryptionUtil.encryptValue and decryptValue match at_chops 3.8.0',
      () {
    for (final vector in encryptions) {
      final id = '${vector['key']} ${vector['iv']} ${vector['string']}';
      final key = aesKeys[vector['key']]!;
      final text = strings[vector['string']]!;
      final isLegacy = vector['iv'] == 'legacy';
      final outcome = vector['outcome'] as Map<String, dynamic>;

      test('$id, the IV given as base64', () async {
        expect(
            await _outcome(() => EncryptionUtil.encryptValue(text, key,
                ivBase64: ivs[vector['iv']])),
            outcome);
        if (outcome['result'] == 'returned') {
          expect(
              EncryptionUtil.decryptValue(outcome['value'] as String, key,
                  ivBase64: ivs[vector['iv']]),
              text,
              reason: 'the 3.8.0 ciphertext decrypts');
        }
      });

      if (isLegacy) {
        test('$id, no IV given', () async {
          expect(await _outcome(() => EncryptionUtil.encryptValue(text, key)),
              outcome,
              reason: 'no IV is the 16 zero bytes the legacy vectors used');
          if (outcome['result'] == 'returned') {
            expect(EncryptionUtil.decryptValue(outcome['value'] as String, key),
                text,
                reason: 'the 3.8.0 ciphertext decrypts with no IV given');
          }
        });
      }
    }
  });

  group('EncryptionUtil.encryptKey seals an AES key for an RSA public key', () {
    for (final key in keys.values) {
      test('${key['id']}', () {
        const aesKey = 'RsaGPeRl3ZNheQyjDDjBzaMLUy8hz4VvonChQs8ZJio=';
        final sealed = base64Decode(
            EncryptionUtil.encryptKey(aesKey, key['publicKey'] as String));

        expect(sealed, hasLength((key['bits'] as int) ~/ 8));
        expect(
            utf8.decode(RsaEncryptionAlgo.fromKeyPair(RsaKeyPair.create(
                    key['publicKey'] as String, key['privateKey'] as String))
                .decrypt(sealed)),
            aesKey,
            reason: 'its private key opens it to the UTF-8 of the AES key');
      });
    }
  });

  group('EncryptionUtil generates keys and IVs of the requested length', () {
    test('an AES key is 32 bytes as base64', () {
      expect(base64Decode(EncryptionUtil.generateAESKey()), hasLength(32));
    });

    test('an IV is 16 bytes by default and otherwise the length asked for', () {
      expect(base64Decode(EncryptionUtil.generateIV()), hasLength(16));
      expect(
          base64Decode(EncryptionUtil.generateIV(length: 12)), hasLength(12));
    });
  });
}

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('$_fixtureDir/$name').readAsStringSync())
        as Map<String, dynamic>;

/// What [action] did: the value it returned, or the runtime type name of what
/// it threw.
Future<Map<String, Object?>> _outcome(
    FutureOr<Object?> Function() action) async {
  try {
    return {'result': 'returned', 'value': await action()};
  } catch (e) {
    return {'result': 'threw', 'type': e.runtimeType.toString()};
  }
}
