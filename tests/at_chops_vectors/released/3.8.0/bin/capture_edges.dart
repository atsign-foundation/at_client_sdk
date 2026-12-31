/// Records what the at_chops this arm resolves does at the edges of its RSA
/// encryption, AES and key-reading API, through its public API only, over the
/// keys and AES keys `bin/capture.dart` already wrote.
library;

// The RSA signing wrappers the key-structure outcomes cover are the ones this
// release marks deprecated.
// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:crypto/crypto.dart';

const _rsaPlaintext = 'The quick brown fox jumps over the lazy dog';
const _structureKey = 'rsa2048-a';
const _seventeenBytes = 'seventeen bytes!!';

/// Writes `edges.json` into the fixture directory named in [args], and adds it
/// to that directory's `provenance.json`.
Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr
        .writeln('usage: dart run bin/capture_edges.dart <fixture directory>');
    exit(2);
  }
  final dir = Directory(args.single);
  final edges = File('${dir.path}/edges.json');
  if (edges.existsSync()) {
    throw StateError('${edges.path} exists');
  }
  final keys = [
    for (final key in _read(dir, 'keys.json')['keys'] as List)
      (key as Map).cast<String, Object?>(),
  ];
  final aes = _read(dir, 'aes.json');

  final document = {
    'rsaEncrypt': await _rsaEncrypt(keys),
    'rsaDecrypt': await _rsaDecrypt(keys),
    'aesEncrypt': await _aesEncrypt(aes),
    'aesDecrypt': await _aesDecrypt(aes),
    'keyStructures': await _keyStructures(keys),
  };
  final written = _writeJson(edges, document);

  final provenanceFile = File('${dir.path}/provenance.json');
  final provenance =
      jsonDecode(provenanceFile.readAsStringSync()) as Map<String, dynamic>;
  (provenance['fixtures'] as List).add(written);
  provenance['edges'] = {
    'command': 'cd tests/at_chops_vectors/released/3.8.0 && '
        'dart pub get --enforce-lockfile && '
        'dart run bin/capture_edges.dart <fixture directory>',
    'capturedAt': DateTime.now().toUtc().toIso8601String(),
  };
  _writeJson(provenanceFile, provenance);
}

Map<String, dynamic> _read(Directory dir, String name) =>
    jsonDecode(File('${dir.path}/$name').readAsStringSync())
        as Map<String, dynamic>;

RsaKeyPair _pair(Map<String, Object?> key) =>
    RsaKeyPair.create(key['publicKey'] as String, key['privateKey'] as String);

Uint8List _ascii(int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) 0x41 + i % 26]);

Future<List<Map<String, Object?>>> _rsaEncrypt(
    List<Map<String, Object?>> keys) async {
  final entries = <Map<String, Object?>>[];
  for (final key in keys) {
    final pair = _pair(key);
    final algo = RsaEncryptionAlgo.fromKeyPair(pair);
    final fits = (key['bits'] as int) ~/ 8 - 11;
    final plaintexts = {
      'empty plaintext': Uint8List(0),
      'longest plaintext that fits one block': _ascii(fits),
      'one byte more than fits one block': _ascii(fits + 1),
    };
    for (final MapEntry(key: name, value: plaintext) in plaintexts.entries) {
      entries.add({
        'key': key['id'],
        'case': name,
        'plaintext': base64Encode(plaintext),
        'outcome': await _encryptOutcome(algo, plaintext, algo),
      });
    }
  }
  return entries;
}

Future<List<Map<String, Object?>>> _rsaDecrypt(
    List<Map<String, Object?>> keys) async {
  final entries = <Map<String, Object?>>[];
  final plaintext = Uint8List.fromList(utf8.encode(_rsaPlaintext));
  Uint8List encryptTo(Map<String, Object?> key) =>
      RsaEncryptionAlgo.fromKeyPair(_pair(key)).encrypt(plaintext);

  for (final key in keys) {
    final algo = RsaEncryptionAlgo.fromKeyPair(_pair(key));
    final valid = encryptTo(key);
    final inputs = {
      'empty ciphertext': Uint8List(0),
      'valid ciphertext': valid,
      'valid ciphertext minus its last byte':
          valid.sublist(0, valid.length - 1),
      'valid ciphertext plus one byte': Uint8List.fromList([...valid, 0x5a]),
      'two valid ciphertexts concatenated':
          Uint8List.fromList([...valid, ...encryptTo(key)]),
      for (final other in keys)
        if (other['id'] != key['id'])
          'ciphertext made for ${other['id']}': encryptTo(other),
    };
    for (final MapEntry(key: name, value: input) in inputs.entries) {
      entries.add({
        'key': key['id'],
        'case': name,
        'ciphertext': base64Encode(input),
        'outcome': await _outcome(() => algo.decrypt(input)),
      });
    }
  }
  return entries;
}

AESKey _aesKey(Uint8List bytes) => AESKey(base64Encode(bytes));

InitialisationVector _iv(Uint8List bytes) => InitialisationVector(bytes);

Future<List<Map<String, Object?>>> _aesEncrypt(Map<String, dynamic> aes) async {
  const text = _seventeenBytes;
  if (utf8.encode(text).length != 17) throw StateError('not 17 bytes');
  final entries = <Map<String, Object?>>[];
  for (final key in aes['keys'] as List) {
    for (final iv in aes['ivs'] as List) {
      final aesKey = AESKey(key['base64'] as String);
      final ivValue = InitialisationVector.fromBase64(iv['base64'] as String);
      for (final path in [
        'StringAESEncryptor.encrypt',
        'AESEncryptionAlgo.encrypt',
      ]) {
        entries.add({
          'path': path,
          'key': key['id'],
          'iv': iv['id'],
          'text': text,
          'outcome': await _outcome(() => switch (path) {
                'StringAESEncryptor.encrypt' =>
                  StringAESEncryptor(aesKey).encrypt(text, iv: ivValue),
                _ => AESEncryptionAlgo(aesKey).encrypt(
                    Uint8List.fromList(utf8.encode(text)),
                    iv: ivValue),
              }),
        });
      }
    }
  }
  return entries;
}

Future<List<Map<String, Object?>>> _aesDecrypt(Map<String, dynamic> aes) async {
  final entries = <Map<String, Object?>>[];
  for (final key in aes['keys'] as List) {
    for (final iv in aes['ivs'] as List) {
      final keyBytes = base64Decode(key['base64'] as String);
      final ivBytes = base64Decode(iv['base64'] as String);
      final algo = AESEncryptionAlgo(_aesKey(keyBytes));
      final block = await algo.encrypt(Uint8List.fromList(utf8.encode('a')),
          iv: _iv(ivBytes));
      Uint8List changed(int index, int xor) =>
          (Uint8List.fromList(block))..[index] ^= xor;
      final malformed = await algo.encrypt(
          Uint8List.fromList([0xc3, 0x28, 0xff, 0xfe]),
          iv: _iv(ivBytes));

      final cases = <String, ({Uint8List input, Uint8List key, Uint8List iv})>{
        'a pad count above the block size': (
          input: changed(15, 0x0f ^ 0xff),
          key: keyBytes,
          iv: ivBytes,
        ),
        'a pad count of zero': (
          input: changed(15, 0x0f),
          key: keyBytes,
          iv: ivBytes,
        ),
        'pad bytes that disagree with the pad count': (
          input: changed(5, 0x01),
          key: keyBytes,
          iv: ivBytes,
        ),
        'a valid pad around malformed UTF-8': (
          input: malformed,
          key: keyBytes,
          iv: ivBytes,
        ),
        'a key of 15 bytes': (
          input: block,
          key: keyBytes.sublist(0, 15),
          iv: ivBytes,
        ),
        'an initialisation vector of 15 bytes': (
          input: block,
          key: keyBytes,
          iv: ivBytes.sublist(0, 15),
        ),
        'an initialisation vector of 15 bytes that dropped a last byte of 7': (
          input: await algo.encrypt(Uint8List.fromList(utf8.encode('a')),
              iv: _iv(Uint8List.fromList([...ivBytes.sublist(0, 15), 7]))),
          key: keyBytes,
          iv: ivBytes.sublist(0, 15),
        ),
      };
      for (final MapEntry(key: name, value: c) in cases.entries) {
        for (final path in [
          'StringAESEncryptor.decrypt',
          'AESEncryptionAlgo.decrypt',
        ]) {
          entries.add({
            'path': path,
            'case': name,
            'key': key['id'],
            'iv': iv['id'],
            'keyBase64': base64Encode(c.key),
            'ivBase64': base64Encode(c.iv),
            'input': base64Encode(c.input),
            'outcome': await _outcome(() => switch (path) {
                  'StringAESEncryptor.decrypt' =>
                    StringAESEncryptor(_aesKey(c.key))
                        .decrypt(base64Encode(c.input), iv: _iv(c.iv)),
                  _ => AESEncryptionAlgo(_aesKey(c.key))
                      .decrypt(c.input, iv: _iv(c.iv)),
                }),
          });
        }
      }
    }
  }
  return entries;
}

const _publicEntryPoints = [
  'RsaSignatureAlgo.verifyBytes',
  'RsaSigningAlgo.verify',
  'PkamSigningAlgo.verify',
  'RsaEncryptionAlgo.encrypt',
];

const _privateEntryPoints = [
  'RsaSignatureAlgo.signBytes',
  'RsaSignatureAlgo.signBytesSync',
  'RsaSigningAlgo.sign',
  'PkamSigningAlgo.sign',
  'RsaEncryptionAlgo.decrypt',
];

Future<Map<String, Object?>> _keyStructures(
    List<Map<String, Object?>> keys) async {
  final key = keys.singleWhere((key) => key['id'] == _structureKey);
  final pair = _pair(key);
  final publicKey = pair.atPublicKey.publicKey;
  final privateKey = pair.atPrivateKey.privateKey;
  final message = Uint8List.fromList(utf8.encode('a message to sign'));
  final rsa = RsaSignatureAlgo.rsa2048();
  final signature =
      await rsa.signBytes(message, secretKey: base64Decode(privateKey));
  final plaintext = Uint8List.fromList(utf8.encode(_rsaPlaintext));
  final trueAlgo = RsaEncryptionAlgo.fromKeyPair(pair);
  final ciphertext = trueAlgo.encrypt(plaintext);

  final spki = _children(_node(base64Decode(publicKey), 0).content);
  final pkcs8 = _children(_node(base64Decode(privateKey), 0).content);
  final inner = _children(_node(pkcs8[2].content, 0).content);

  Uint8List pkcs8With(List<Uint8List> rsaKey) => _der(0x30, [
        ...pkcs8[0].raw,
        ...pkcs8[1].raw,
        ..._der(0x04, _der(0x30, [for (final part in rsaKey) ...part])),
      ]);

  final p = _integerValue(inner[4].content);
  final shapes = {
    'an SPKI whose second element is an OCTET STRING': (
      side: 'public',
      der: _der(0x30, [
        ...spki[0].raw,
        ..._der(0x04, _rsaPublicKeyOf(spki[1].content)),
      ]),
    ),
    'a PKCS#8 whose third element is an INTEGER': (
      side: 'private',
      der: _der(0x30, [
        ...pkcs8[0].raw,
        ...pkcs8[1].raw,
        ..._integer(BigInt.from(5)),
      ]),
    ),
    'an RSAPrivateKey of four elements': (
      side: 'private',
      der: pkcs8With([for (final part in inner.take(4)) part.raw]),
    ),
    'an RSAPrivateKey whose p times q is not the modulus': (
      side: 'private',
      der: pkcs8With([
        for (var i = 0; i < inner.length; i++)
          i == 4 ? _integer(p + BigInt.two) : inner[i].raw,
      ]),
    ),
  };

  final outcomes = <Map<String, Object?>>[];
  for (final MapEntry(key: name, value: shape) in shapes.entries) {
    final entryPoints =
        shape.side == 'public' ? _publicEntryPoints : _privateEntryPoints;
    final shapeBase64 = base64Encode(shape.der);
    for (final entryPoint in entryPoints) {
      final outcome = switch (entryPoint) {
        'RsaEncryptionAlgo.encrypt' => await _encryptOutcome(
            RsaEncryptionAlgo.fromKeyPair(
                RsaKeyPair.create(shapeBase64, privateKey)),
            plaintext,
            trueAlgo),
        _ => await _outcome(() => switch (entryPoint) {
              'RsaSignatureAlgo.signBytes' =>
                rsa.signBytes(message, secretKey: shape.der),
              'RsaSignatureAlgo.signBytesSync' =>
                rsa.signBytesSync(message, secretKey: shape.der),
              'RsaSignatureAlgo.verifyBytes' => rsa.verifyBytes(message,
                  signature: signature, publicKey: shape.der),
              'RsaSigningAlgo.sign' => RsaSigningAlgo(
                      RsaKeyPair.create(publicKey, shapeBase64),
                      HashingAlgoType.sha256)
                  .sign(message),
              'RsaSigningAlgo.verify' =>
                RsaSigningAlgo(pair, HashingAlgoType.sha256)
                    .verify(message, signature, publicKey: shapeBase64),
              'PkamSigningAlgo.sign' => PkamSigningAlgo(
                      AtPkamKeyPair.create(publicKey, shapeBase64),
                      HashingAlgoType.sha256)
                  .sign(message),
              'PkamSigningAlgo.verify' => PkamSigningAlgo(
                      AtPkamKeyPair.create(publicKey, privateKey),
                      HashingAlgoType.sha256)
                  .verify(message, signature, publicKey: shapeBase64),
              'RsaEncryptionAlgo.decrypt' => RsaEncryptionAlgo.fromKeyPair(
                      RsaKeyPair.create(publicKey, shapeBase64))
                  .decrypt(ciphertext),
              _ => throw ArgumentError(entryPoint),
            }),
      };
      outcomes.add({
        'entryPoint': entryPoint,
        'shape': name,
        'outcome': outcome,
      });
    }
  }
  return {
    'key': key,
    'message': base64Encode(message),
    'signature': base64Encode(signature),
    'plaintext': _rsaPlaintext,
    'ciphertext': base64Encode(ciphertext),
    'shapes': {
      for (final MapEntry(key: name, value: shape) in shapes.entries)
        name: {'side': shape.side, 'der': base64Encode(shape.der)},
    },
    'outcomes': outcomes,
  };
}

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

typedef _Node = ({int tag, Uint8List content, Uint8List raw});

_Node _node(Uint8List bytes, int at) {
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
  return (
    tag: bytes[at],
    content: bytes.sublist(start, start + length),
    raw: bytes.sublist(at, start + length),
  );
}

List<_Node> _children(Uint8List content) {
  final nodes = <_Node>[];
  var at = 0;
  while (at < content.length) {
    final node = _node(content, at);
    nodes.add(node);
    at += node.raw.length;
  }
  return nodes;
}

/// The RSAPublicKey sequence inside an SPKI's BIT STRING content, past its
/// unused-bits byte.
Uint8List _rsaPublicKeyOf(Uint8List bitStringContent) =>
    bitStringContent.sublist(1);

BigInt _integerValue(Uint8List content) =>
    content.fold(BigInt.zero, (a, b) => (a << 8) | BigInt.from(b));

Uint8List _integer(BigInt value) {
  final bytes = <int>[];
  var rest = value;
  while (rest > BigInt.zero) {
    bytes.insert(0, (rest & BigInt.from(0xff)).toInt());
    rest >>= 8;
  }
  if (bytes.isEmpty || bytes.first & 0x80 != 0) bytes.insert(0, 0);
  return _der(0x02, bytes);
}

Uint8List _der(int tag, List<int> content) {
  final length = content.length;
  if (length >= 0x10000) throw StateError('content too long');
  return Uint8List.fromList([
    tag,
    if (length < 0x80)
      length
    else if (length < 0x100) ...[
      0x81,
      length
    ] else ...[
      0x82,
      length >> 8,
      length & 0xff
    ],
    ...content,
  ]);
}

Map<String, String> _writeJson(File file, Object? document) {
  file.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(document)}\n',
  );
  return {'name': file.uri.pathSegments.last, 'sha256': _sha256(file)};
}

String _sha256(File file) => sha256.convert(file.readAsBytesSync()).toString();
