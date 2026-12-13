// The RSA signing and key-pair wrappers the vectors cover are the ones this
// package marks deprecated.
// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:test/test.dart';

const _fixtureDir = 'test/data/released/at_chops-3.8.0';

const _hashes = {
  'sha256': HashingAlgoType.sha256,
  'sha512': HashingAlgoType.sha512,
};

/// Catalogue: features/at_chops/rsa_aes_on_pointycastle.feature
///
/// Checks this tree's at_chops against vectors written by the published
/// at_chops 3.8.0, captured by `tests/at_chops_vectors/released/3.8.0`.
void main() {
  final keys = {
    for (final key in _fixture('keys.json')['keys'] as List)
      (key as Map)['id'] as String: _Key(key.cast<String, Object?>()),
  };
  final signatures = _fixture('signatures.json');
  final messages = {
    for (final message in signatures['messages'] as List)
      (message as Map)['id'] as String: _bytes(message['base64']),
  };
  final signatureVectors =
      (signatures['signatures'] as List).cast<Map<String, dynamic>>();
  final rsaCiphertexts =
      (_fixture('rsa_ciphertexts.json')['ciphertexts'] as List)
          .cast<Map<String, dynamic>>();
  final aes = _fixture('aes.json');
  final refusals = _fixture('refusals.json');
  final refusalOutcomes =
      (refusals['outcomes'] as List).cast<Map<String, dynamic>>();

  group('The fixtures hold the vectors the scenarios run over', () {
    test('every kind of vector is present, so no loop below is empty', () {
      expect(_fixture('provenance.json')['writer'], {
        'package': 'at_chops',
        'version': '3.8.0',
        'archiveSha256': isA<String>(),
      });
      expect(keys.keys, ['rsa1024', 'rsa2048-a', 'rsa2048-b', 'rsa4096']);
      expect(
          messages.keys, ['empty', 'short-ascii', 'multi-kilobyte-non-ascii']);
      expect(signatureVectors, hasLength(84));
      expect(rsaCiphertexts, hasLength(8));
      expect((aes['encryptions'] as List), hasLength(56));
      expect(refusalOutcomes, hasLength(42));
    });
  });

  group('A key pair at_chops 3.8.0 wrote signs byte for byte as it did', () {
    for (final vector in signatureVectors) {
      test(_signatureId(vector), () async {
        final signature = await _sign(
          vector['entryPoint'] as String,
          keys[vector['key']]!,
          _hashes[vector['hash']]!,
          messages[vector['message']]!,
        );

        expect(base64Encode(signature), vector['signature'],
            reason: 'the signature ${_signatureId(vector)} made in 3.8.0');
      });
    }
  });

  group('A signature at_chops 3.8.0 made verifies, and a changed one does not',
      () {
    for (final vector in signatureVectors) {
      final signer = keys[vector['key']]!;
      final hash = _hashes[vector['hash']]!;
      final message = messages[vector['message']]!;
      final signature = _bytes(vector['signature']);
      final entryPoint = vector['entryPoint'] as String;
      final isRsaSignatureAlgo = entryPoint.startsWith('RsaSignatureAlgo.');

      test(_signatureId(vector), () async {
        expect(
            await _verify(entryPoint, signer, signer, hash, message, signature),
            isTrue,
            reason: 'its own public key verifies it');
        expect(
            await _verify(entryPoint, signer, signer, hash,
                Uint8List.fromList([...message, 0x21]), signature),
            isFalse,
            reason: 'a message with one byte appended does not verify');
        final others = keys.values.where((other) =>
            other.id != signer.id &&
            (!isRsaSignatureAlgo || other.bits == signer.bits));
        for (final other in others) {
          expect(
              await _verify(
                  entryPoint, signer, other, hash, message, signature),
              isFalse,
              reason: 'the public key of ${other.id} does not verify it');
        }
      });
    }
  });

  group('RSA ciphertext crosses between at_chops 3.8.0 and this version', () {
    for (final vector in rsaCiphertexts) {
      final key = keys[vector['key']]!;
      final plaintext = utf8.encode(vector['plaintext'] as String);
      final ciphertext = _bytes(vector['ciphertext']);

      test('${vector['key']} ${vector['plaintextId']}', () {
        final algo = RsaEncryptionAlgo.fromKeyPair(key.pair);

        expect(algo.decrypt(ciphertext), plaintext,
            reason: 'at_chops decrypts what 3.8.0 encrypted');
        expect(_unpadV15(key.rawBlock(ciphertext)), plaintext,
            reason: 'the 3.8.0 ciphertext is a PKCS#1 v1.5 block around the '
                'plaintext');

        final fresh = algo.encrypt(Uint8List.fromList(plaintext));
        expect(fresh, hasLength(key.bits ~/ 8));
        expect(_unpadV15(key.rawBlock(fresh)), plaintext,
            reason: 'a ciphertext made now opens, with the raw private key, to '
                'the block a 3.8.0 reader expects');
      });
    }

    test('a ciphertext with one byte changed is not read as a block', () {
      final vector = rsaCiphertexts.first;
      final key = keys[vector['key']]!;
      final changed = _bytes(vector['ciphertext']);
      changed[changed.length ~/ 2] ^= 0x01;

      expect(_unpadV15(key.rawBlock(changed)), isNull);
    });
  });

  group(
      'AES counter-mode string encryption is byte-identical to at_chops 3.8.0',
      () {
    final aesKeys = {
      for (final key in aes['keys'] as List)
        (key as Map)['id'] as String: AESKey(key['base64'] as String),
    };
    final ivs = {
      for (final iv in aes['ivs'] as List)
        (iv as Map)['id'] as String:
            InitialisationVector.fromBase64(iv['base64'] as String),
    };
    final strings = {
      for (final string in aes['strings'] as List)
        (string as Map)['id'] as String: string['text'] as String,
    };

    for (final vector
        in (aes['encryptions'] as List).cast<Map<String, dynamic>>()) {
      final path = vector['path'] as String;
      final key = aesKeys[vector['key']]!;
      final iv = ivs[vector['iv']]!;
      final text = strings[vector['string']]!;
      final expected = vector['outcome'] as Map<String, dynamic>;

      test('$path ${vector['key']} ${vector['iv']} ${vector['string']}',
          () async {
        final outcome = await _outcome(() => switch (path) {
              'StringAESEncryptor.encrypt' =>
                StringAESEncryptor(key).encrypt(text, iv: iv),
              'AESEncryptionAlgo.encrypt' => AESEncryptionAlgo(key)
                  .encrypt(Uint8List.fromList(utf8.encode(text)), iv: iv),
              _ => throw ArgumentError(path),
            });

        expect(_publicTypes(outcome), _publicTypes(expected),
            reason: 'what 3.8.0 did with $text');
        if (expected['result'] != 'returned') return;
        final recorded = expected['value'] as String;
        switch (path) {
          case 'StringAESEncryptor.encrypt':
            expect(StringAESEncryptor(key).decrypt(recorded, iv: iv), text,
                reason: 'the 3.8.0 ciphertext decrypts');
          default:
            expect(
                utf8.decode(await AESEncryptionAlgo(key)
                    .decrypt(_bytes(recorded), iv: iv)),
                text,
                reason: 'the 3.8.0 ciphertext decrypts');
        }
      });
    }
  });

  group(
      'A key that is not a valid RSA key is refused as at_chops 3.8.0 '
      'refuses it', () {
    final key = _Key((refusals['key'] as Map).cast<String, Object?>());
    final message = _bytes(refusals['message']);
    final signature = _bytes(refusals['signature']);
    final plaintext = utf8.encode(refusals['plaintext'] as String);
    final ciphertext = _bytes(refusals['ciphertext']);
    final rsa = RsaSignatureAlgo.rsa2048();

    FutureOr<Object?> run(
        String entryPoint, String publicInput, String privateInput) {
      return switch (entryPoint) {
        'RsaSignatureAlgo.signBytes' =>
          rsa.signBytes(message, secretKey: base64Decode(privateInput)),
        'RsaSignatureAlgo.signBytesSync' =>
          rsa.signBytesSync(message, secretKey: base64Decode(privateInput)),
        'RsaSignatureAlgo.verifyBytes' => rsa.verifyBytes(message,
            signature: signature, publicKey: base64Decode(publicInput)),
        'RsaSigningAlgo.sign' => RsaSigningAlgo(
                RsaKeyPair.create(key.publicKey, privateInput),
                HashingAlgoType.sha256)
            .sign(message),
        'RsaSigningAlgo.verify' =>
          RsaSigningAlgo(key.pair, HashingAlgoType.sha256)
              .verify(message, signature, publicKey: publicInput),
        'PkamSigningAlgo.sign' => PkamSigningAlgo(
                AtPkamKeyPair.create(key.publicKey, privateInput),
                HashingAlgoType.sha256)
            .sign(message),
        'PkamSigningAlgo.verify' => PkamSigningAlgo(
                AtPkamKeyPair.create(key.publicKey, key.privateKey),
                HashingAlgoType.sha256)
            .verify(message, signature, publicKey: publicInput),
        'RsaEncryptionAlgo.encrypt' => RsaEncryptionAlgo.fromKeyPair(
                RsaKeyPair.create(publicInput, key.privateKey))
            .encrypt(Uint8List.fromList(plaintext)),
        'RsaEncryptionAlgo.decrypt' => RsaEncryptionAlgo.fromKeyPair(
                RsaKeyPair.create(key.publicKey, privateInput))
            .decrypt(ciphertext),
        _ => throw ArgumentError(entryPoint),
      };
    }

    for (final vector in refusalOutcomes) {
      final entryPoint = vector['entryPoint'] as String;
      final shape = vector['shape'] as String;
      final inputs = (refusals['shapes'] as Map)[shape] as Map;

      test('$entryPoint $shape', () async {
        final outcome = await _outcome(() => run(entryPoint,
            inputs['public'] as String, inputs['private'] as String));

        expect(_publicTypes(outcome), _publicTypes(vector['outcome'] as Map),
            reason: '$entryPoint given a key of shape $shape, as 3.8.0 did');
      });
    }
  });
}

String _signatureId(Map<String, dynamic> vector) =>
    '${vector['key']} ${vector['message']} ${vector['hash']} '
    '${vector['entryPoint']}';

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('$_fixtureDir/$name').readAsStringSync())
        as Map<String, dynamic>;

Uint8List _bytes(Object? base64) => base64Decode(base64 as String);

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

/// [outcome] with the VM-private `_TypeError` named by its public type,
/// `TypeError`, in it and in any outcome it holds.
Map<String, Object?> _publicTypes(Map<dynamic, dynamic> outcome) => {
      for (final entry in outcome.entries)
        entry.key as String: entry.key == 'type' && entry.value == '_TypeError'
            ? 'TypeError'
            : entry.value is Map
                ? _publicTypes(entry.value as Map)
                : entry.value,
    };

RsaSignatureAlgo _rsaSignatureAlgo(int bits, HashingAlgoType hash) =>
    switch (bits) {
      2048 => RsaSignatureAlgo.rsa2048(hashing: hash),
      4096 => RsaSignatureAlgo.rsa4096(hashing: hash),
      _ => throw ArgumentError('RsaSignatureAlgo has no $bits-bit variant'),
    };

Future<Uint8List> _sign(
  String entryPoint,
  _Key key,
  HashingAlgoType hash,
  Uint8List message,
) async =>
    switch (entryPoint) {
      'RsaSignatureAlgo.signBytes' => await _rsaSignatureAlgo(key.bits, hash)
          .signBytes(message, secretKey: key.privateDer),
      'RsaSignatureAlgo.signBytesSync' => _rsaSignatureAlgo(key.bits, hash)
          .signBytesSync(message, secretKey: key.privateDer),
      'RsaSigningAlgo.sign' => RsaSigningAlgo(key.pair, hash).sign(message),
      'PkamSigningAlgo.sign' => PkamSigningAlgo(
              AtPkamKeyPair.create(key.publicKey, key.privateKey), hash)
          .sign(message),
      _ => throw ArgumentError(entryPoint),
    };

/// Verifies [signature], made through [signEntryPoint] by [signer], with the
/// verifier of the same family and [publicKeyOf]'s public key.
Future<bool> _verify(
  String signEntryPoint,
  _Key signer,
  _Key publicKeyOf,
  HashingAlgoType hash,
  Uint8List message,
  Uint8List signature,
) async =>
    switch (signEntryPoint) {
      'RsaSignatureAlgo.signBytes' ||
      'RsaSignatureAlgo.signBytesSync' =>
        await _rsaSignatureAlgo(signer.bits, hash).verifyBytes(message,
            signature: signature, publicKey: publicKeyOf.publicDer),
      'RsaSigningAlgo.sign' => RsaSigningAlgo(null, hash)
          .verify(message, signature, publicKey: publicKeyOf.publicKey),
      'PkamSigningAlgo.sign' => PkamSigningAlgo(null, hash)
          .verify(message, signature, publicKey: publicKeyOf.publicKey),
      _ => throw ArgumentError(signEntryPoint),
    };

/// The plaintext inside a PKCS#1 v1.5 encryption block, or null when [block]
/// is not one: `0x00 0x02`, at least eight non-zero padding bytes, `0x00`.
Uint8List? _unpadV15(Uint8List block) {
  if (block.length < 11 || block[0] != 0x00 || block[1] != 0x02) return null;
  final separator = block.indexOf(0x00, 2);
  if (separator < 10) return null;
  return Uint8List.sublistView(block, separator + 1);
}

class _Key {
  _Key(Map<String, Object?> fixture)
      : id = fixture['id'] as String,
        bits = fixture['bits'] as int,
        publicKey = fixture['publicKey'] as String,
        privateKey = fixture['privateKey'] as String;

  final String id;
  final int bits;
  final String publicKey;
  final String privateKey;

  RsaKeyPair get pair => RsaKeyPair.create(publicKey, privateKey);
  Uint8List get publicDer => base64Decode(publicKey);
  Uint8List get privateDer => base64Decode(privateKey);

  /// [ciphertext] raised to the private exponent, the bytes of the block RSA
  /// encryption wrapped around the plaintext, read straight from the key's
  /// PKCS#8 encoding.
  Uint8List rawBlock(Uint8List ciphertext) {
    final der = privateDer;
    final outer = _tlv(der, 0);
    final version = _tlv(der, outer.start);
    final algorithm = _tlv(der, version.end);
    final octets = _tlv(der, algorithm.end);
    final rsaKey = _tlv(der, octets.start);
    final rsaVersion = _tlv(der, rsaKey.start);
    final modulus = _tlv(der, rsaVersion.end);
    final exponent = _tlv(der, modulus.end);
    final privateExponent = _tlv(der, exponent.end);
    final n = _integer(der, modulus);
    final d = _integer(der, privateExponent);
    final size = (n.bitLength + 7) ~/ 8;
    final block =
        _integer(ciphertext, (tag: 0x02, start: 0, end: ciphertext.length))
            .modPow(d, n);
    final out = Uint8List(size);
    var rest = block;
    for (var i = size - 1; i >= 0; i--) {
      out[i] = (rest & BigInt.from(0xff)).toInt();
      rest >>= 8;
    }
    return out;
  }
}

typedef _Tlv = ({int tag, int start, int end});

_Tlv _tlv(Uint8List bytes, int at) {
  var length = bytes[at + 1];
  var start = at + 2;
  if (length & 0x80 != 0) {
    final lengthBytes = length & 0x7f;
    length = 0;
    for (var i = 0; i < lengthBytes; i++) {
      length = (length << 8) | bytes[start + i];
    }
    start += lengthBytes;
  }
  return (tag: bytes[at], start: start, end: start + length);
}

BigInt _integer(Uint8List bytes, _Tlv tlv) {
  var value = BigInt.zero;
  for (var i = tlv.start; i < tlv.end; i++) {
    value = (value << 8) | BigInt.from(bytes[i]);
  }
  return value;
}
