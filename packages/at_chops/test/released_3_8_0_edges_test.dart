// The RSA signing wrappers the key-structure outcomes cover are the ones this
// package marks deprecated.
// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:test/test.dart';

const _fixtureDir = 'test/data/released/at_chops-3.8.0';

/// Catalogue: features/at_chops/rsa_aes_on_pointycastle.feature
///
/// Checks this tree's at_chops against what the published at_chops 3.8.0 did
/// at the edges of its RSA encryption, AES and key-reading API, recorded by
/// `tests/at_chops_vectors/released/3.8.0/bin/capture_edges.dart` over the
/// fixture keys.
void main() {
  final keys = {
    for (final key in _fixture('keys.json')['keys'] as List)
      (key as Map)['id'] as String: _Key(key.cast<String, Object?>()),
  };
  final aes = _fixture('aes.json');
  final aesKeys = {
    for (final key in aes['keys'] as List)
      (key as Map)['id'] as String: key['base64'] as String,
  };
  final edges = _fixture('edges.json');
  final rsaEncrypt = _list(edges['rsaEncrypt']);
  final rsaDecrypt = _list(edges['rsaDecrypt']);
  final aesEncrypt = _list(edges['aesEncrypt']);
  final aesDecrypt = _list(edges['aesDecrypt']);
  final structures = edges['keyStructures'] as Map<String, dynamic>;
  final structureOutcomes = _list(structures['outcomes']);

  group('The edge fixtures hold the outcomes the groups below run over', () {
    test('every kind of outcome is present, so no loop below is empty', () {
      expect(_fixture('provenance.json')['fixtures'],
          contains(containsPair('name', 'edges.json')));
      expect(keys.keys, ['rsa1024', 'rsa2048-a', 'rsa2048-b', 'rsa4096']);
      expect(rsaEncrypt, hasLength(12), reason: '4 keys, 3 plaintexts');
      expect(rsaDecrypt, hasLength(32), reason: '4 keys, 8 ciphertexts');
      expect(aesEncrypt, hasLength(8), reason: '2 keys, 2 IVs, 2 paths');
      expect(aesDecrypt, hasLength(56),
          reason: '4 key and IV pairs, 7 blocks, '
              '2 paths');
      expect(structureOutcomes, hasLength(19),
          reason: '1 public shape on 4 entry points, 3 private shapes on 5');
      expect(
          edges.keys,
          containsAll([
            'rsaEncrypt',
            'rsaDecrypt',
            'aesEncrypt',
            'aesDecrypt',
            'keyStructures',
          ]));
    });

    test('both outcomes, a value and a refusal, are recorded in each kind', () {
      for (final (name, entries) in [
        ('rsaEncrypt', rsaEncrypt),
        ('rsaDecrypt', rsaDecrypt),
        ('aesDecrypt', aesDecrypt),
        ('keyStructures', structureOutcomes),
      ]) {
        final results = entries.map((e) => (e['outcome'] as Map)['result']);
        expect(results, containsAll(['returned', 'threw']), reason: name);
      }
      expect(aesEncrypt.map((e) => (e['outcome'] as Map)['result']).toSet(),
          {'returned'});
    });
  });

  group(
      'RSA encryption of an empty or over-long plaintext gives what '
      'at_chops 3.8.0 gave', () {
    for (final vector in rsaEncrypt) {
      final key = keys[vector['key']]!;
      final recorded = vector['outcome'] as Map<String, dynamic>;
      final plaintext = _bytes(vector['plaintext']);

      test('${vector['key']} ${vector['case']}', () async {
        final algo = RsaEncryptionAlgo.fromKeyPair(key.pair);

        final outcome = await _encryptOutcome(algo, plaintext, algo);

        expect(_withoutCiphertext(outcome), _withoutCiphertext(recorded),
            reason: 'what 3.8.0 did with ${vector['case']}');
        if (recorded['result'] != 'returned') return;
        expect(
            await _outcome(() => algo.decrypt(_bytes(recorded['ciphertext']))),
            recorded['decrypts'],
            reason: 'the ciphertext 3.8.0 made opens as it did');
      });
    }
  });

  group(
      'RSA decryption of an empty, cut, extended, multi-block or '
      'foreign ciphertext gives what at_chops 3.8.0 gave', () {
    for (final vector in rsaDecrypt) {
      final key = keys[vector['key']]!;

      test('${vector['key']} ${vector['case']}', () async {
        final outcome = await _outcome(() =>
            RsaEncryptionAlgo.fromKeyPair(key.pair)
                .decrypt(_bytes(vector['ciphertext'])));

        expect(outcome, vector['outcome'],
            reason: 'what 3.8.0 did with ${vector['case']}');
      });
    }

    test(
        'two ciphertexts joined open to their two plaintexts, one after the '
        'other', () {
      final vector = rsaDecrypt.firstWhere((v) =>
          v['key'] == 'rsa2048-a' &&
          v['case'] == 'two valid ciphertexts concatenated');
      final single = rsaDecrypt.firstWhere(
          (v) => v['key'] == 'rsa2048-a' && v['case'] == 'valid ciphertext');
      final one = _bytes((single['outcome'] as Map)['value']);

      final joined = RsaEncryptionAlgo.fromKeyPair(keys['rsa2048-a']!.pair)
          .decrypt(_bytes(vector['ciphertext']));

      expect(joined, [...one, ...one]);
    });
  });

  group('AES encryption of a 17-byte string gives what at_chops 3.8.0 gave',
      () {
    final ivs = {
      for (final iv in aes['ivs'] as List)
        (iv as Map)['id'] as String:
            InitialisationVector.fromBase64(iv['base64'] as String),
    };
    for (final vector in aesEncrypt) {
      final path = vector['path'] as String;
      final key = AESKey(aesKeys[vector['key']]!);
      final iv = ivs[vector['iv']]!;
      final text = vector['text'] as String;

      test('$path ${vector['key']} ${vector['iv']}', () async {
        expect(utf8.encode(text), hasLength(17));

        final outcome = await _outcome(() => switch (path) {
              'StringAESEncryptor.encrypt' =>
                StringAESEncryptor(key).encrypt(text, iv: iv),
              'AESEncryptionAlgo.encrypt' => AESEncryptionAlgo(key)
                  .encrypt(Uint8List.fromList(utf8.encode(text)), iv: iv),
              _ => throw ArgumentError(path),
            });

        expect(outcome, vector['outcome'],
            reason: 'what 3.8.0 did with seventeen bytes');
      });
    }
  });

  group(
      'AES decryption of a block with a bad pad, malformed text, a short '
      'key or a short initialisation vector gives what at_chops 3.8.0 gave',
      () {
    for (final vector in aesDecrypt) {
      final path = vector['path'] as String;
      final key = AESKey(vector['keyBase64'] as String);
      final iv = InitialisationVector(_bytes(vector['ivBase64']));
      final input = _bytes(vector['input']);

      test('$path ${vector['key']} ${vector['iv']} ${vector['case']}',
          () async {
        final outcome = await _outcome(() => switch (path) {
              'StringAESEncryptor.decrypt' =>
                StringAESEncryptor(key).decrypt(base64Encode(input), iv: iv),
              'AESEncryptionAlgo.decrypt' =>
                AESEncryptionAlgo(key).decrypt(input, iv: iv),
              _ => throw ArgumentError(path),
            });

        expect(outcome, vector['outcome'],
            reason: 'what 3.8.0 did with ${vector['case']}');
      });
    }
  });

  group(
      'A key that parses but has the wrong structure is read as at_chops '
      '3.8.0 read it', () {
    final key = _Key((structures['key'] as Map).cast<String, Object?>());
    final message = _bytes(structures['message']);
    final signature = _bytes(structures['signature']);
    final plaintext = utf8.encode(structures['plaintext'] as String);
    final ciphertext = _bytes(structures['ciphertext']);
    final rsa = RsaSignatureAlgo.rsa2048();
    final trueAlgo = RsaEncryptionAlgo.fromKeyPair(key.pair);

    Future<Map<String, Object?>> run(String entryPoint, String shape) {
      final der = _bytes(shape);
      return switch (entryPoint) {
        'RsaEncryptionAlgo.encrypt' => _encryptOutcome(
            RsaEncryptionAlgo.fromKeyPair(
                RsaKeyPair.create(shape, key.privateKey)),
            Uint8List.fromList(plaintext),
            trueAlgo),
        _ => _outcome(() => switch (entryPoint) {
              'RsaSignatureAlgo.signBytes' =>
                rsa.signBytes(message, secretKey: der),
              'RsaSignatureAlgo.signBytesSync' =>
                rsa.signBytesSync(message, secretKey: der),
              'RsaSignatureAlgo.verifyBytes' =>
                rsa.verifyBytes(message, signature: signature, publicKey: der),
              'RsaSigningAlgo.sign' => RsaSigningAlgo(
                      RsaKeyPair.create(key.publicKey, shape),
                      HashingAlgoType.sha256)
                  .sign(message),
              'RsaSigningAlgo.verify' =>
                RsaSigningAlgo(key.pair, HashingAlgoType.sha256)
                    .verify(message, signature, publicKey: shape),
              'PkamSigningAlgo.sign' => PkamSigningAlgo(
                      AtPkamKeyPair.create(key.publicKey, shape),
                      HashingAlgoType.sha256)
                  .sign(message),
              'PkamSigningAlgo.verify' => PkamSigningAlgo(
                      AtPkamKeyPair.create(key.publicKey, key.privateKey),
                      HashingAlgoType.sha256)
                  .verify(message, signature, publicKey: shape),
              'RsaEncryptionAlgo.decrypt' => RsaEncryptionAlgo.fromKeyPair(
                      RsaKeyPair.create(key.publicKey, shape))
                  .decrypt(ciphertext),
              _ => throw ArgumentError(entryPoint),
            }),
      };
    }

    for (final vector in structureOutcomes) {
      final entryPoint = vector['entryPoint'] as String;
      final shape = vector['shape'] as String;
      final input = (structures['shapes'] as Map)[shape] as Map;

      test('$entryPoint given $shape', () async {
        final outcome = await run(entryPoint, input['der'] as String);

        expect(_withoutCiphertext(outcome),
            _withoutCiphertext(vector['outcome'] as Map<String, dynamic>),
            reason: '$entryPoint given $shape, as 3.8.0 did');
      });
    }
  });
}

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('$_fixtureDir/$name').readAsStringSync())
        as Map<String, dynamic>;

List<Map<String, dynamic>> _list(Object? value) =>
    (value as List).cast<Map<String, dynamic>>();

Uint8List _bytes(Object? base64) => base64Decode(base64 as String);

Map<String, Object?> _withoutCiphertext(Map<String, Object?> outcome) =>
    {...outcome}..remove('ciphertext');

/// What encrypting [plaintext] with [encryptor] did. An encryption is random,
/// so a ciphertext is recorded by its length and by what [decryptor] makes of
/// it.
Future<Map<String, Object?>> _encryptOutcome(
  RsaEncryptionAlgo encryptor,
  Uint8List plaintext,
  RsaEncryptionAlgo decryptor,
) async {
  final Uint8List ciphertext;
  try {
    ciphertext = encryptor.encrypt(plaintext);
  } catch (e) {
    return {'result': 'threw', 'type': e.runtimeType.toString()};
  }
  return {
    'result': 'returned',
    'length': ciphertext.length,
    'ciphertext': base64Encode(ciphertext),
    'decrypts': await _outcome(() => decryptor.decrypt(ciphertext)),
  };
}

/// What [action] did: the value it returned, with bytes as base64, or the
/// runtime type name of what it threw.
Future<Map<String, Object?>> _outcome(
    FutureOr<Object?> Function() action) async {
  try {
    final value = await action();
    return {
      'result': 'returned',
      'value': value is List<int> ? base64Encode(value) : value,
    };
  } catch (e) {
    return {'result': 'threw', 'type': e.runtimeType.toString()};
  }
}

class _Key {
  _Key(Map<String, Object?> fixture)
      : publicKey = fixture['publicKey'] as String,
        privateKey = fixture['privateKey'] as String;

  final String publicKey;
  final String privateKey;

  RsaKeyPair get pair => RsaKeyPair.create(publicKey, privateKey);
}
