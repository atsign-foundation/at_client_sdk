/// Writes RSA and AES test vectors with the at_chops this arm resolves, through
/// its public API only, and records what it does with malformed keys.
library;

// The RSA signing and key-pair wrappers the vectors cover are the ones this
// release marks deprecated.
// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:crypto/crypto.dart';

const _rsaKeyBits = {
  'rsa1024': 1024,
  'rsa2048-a': 2048,
  'rsa2048-b': 2048,
  'rsa4096': 4096,
};

const _hashes = {
  'sha256': HashingAlgoType.sha256,
  'sha512': HashingAlgoType.sha512,
};

const _refusalKey = 'rsa2048-a';

const _rsaPlaintexts = {
  'ascii': 'The quick brown fox jumps over the lazy dog',
  'non-ascii': 'Grüße, 世界 🔐',
};

const _aesStrings = {
  'empty': '',
  '1-char': 'a',
  '15-bytes': 'fifteen bytes!!',
  '16-bytes': 'sixteen bytes!!!',
  '17-bytes': 'seventeen bytes!!!',
  '16-bytes-4-emoji': '🔐🔑🧾🛠',
  'multi-block-non-ascii': 'Grüße aus Zürich: 你好，世界! 🔐 The quick brown fox '
      'jumps over the lazy dog. Zwölf Boxkämpfer jagen Viktor quer über den '
      'großen Sylter Deich.',
};

const _notBase64 = 'this is not base64!';
const _garbage = 'not a key, just bytes the parser cannot read';

/// Writes every fixture into the directory named in [args], plus
/// `provenance.json`.
Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr.writeln('usage: dart run bin/capture.dart <empty output directory>');
    exit(2);
  }
  final outDir = Directory(args.single);
  if (outDir.existsSync() && outDir.listSync().isNotEmpty) {
    throw StateError('${outDir.path} is not empty');
  }
  outDir.createSync(recursive: true);

  final lock = File('pubspec.lock');
  final atChops = _lockedPackage(lock.readAsStringSync(), 'at_chops');

  final keys = _rsaKeys();
  final files = <String, Object?>{
    'keys.json': {'keys': keys},
    'signatures.json': await _signatures(keys),
    'rsa_ciphertexts.json': _rsaCiphertexts(keys),
    'aes.json': await _aes(),
    'refusals.json': await _refusals(keys),
  };
  final written = [
    for (final MapEntry(:key, :value) in files.entries)
      _writeJson(File('${outDir.path}/$key'), value),
  ];

  final provenance = {
    'writer': {
      'package': 'at_chops',
      'version': atChops.version,
      'archiveSha256': atChops.sha256,
    },
    'lockfile': {
      'path': 'tests/at_chops_vectors/released/${atChops.version}/pubspec.lock',
      'sha256': _sha256(lock),
    },
    'dart': Platform.version,
    'command': 'cd tests/at_chops_vectors/released/${atChops.version} && '
        'dart pub get --enforce-lockfile && '
        'dart run bin/capture.dart <empty output directory>',
    'capturedAt': DateTime.now().toUtc().toIso8601String(),
    'fixtures': written,
  };
  _writeJson(File('${outDir.path}/provenance.json'), provenance);
}

List<Map<String, Object?>> _rsaKeys() => [
      for (final MapEntry(:key, :value) in _rsaKeyBits.entries)
        () {
          final pair = RsaKeyPair.generate(keySize: value);
          return {
            'id': key,
            'bits': value,
            'publicKey': pair.atPublicKey.publicKey,
            'privateKey': pair.atPrivateKey.privateKey,
          };
        }(),
    ];

RsaKeyPair _pair(Map<String, Object?> key) =>
    RsaKeyPair.create(key['publicKey'] as String, key['privateKey'] as String);

Map<String, Uint8List> _messages() {
  final long = StringBuffer();
  for (var i = 0; long.length < 3000; i++) {
    long.write('line $i: Grüße aus Zürich, 你好，世界, 🔐 — a non-ASCII line\n');
  }
  return {
    'empty': Uint8List(0),
    'short-ascii': utf8.encode('_a7028ce7-aaa8-4c52-9cf4-b94ca3bdf971@alice:'
        'c2834cd4-bb16-4801-8abc-efe79cdceb8f'),
    'multi-kilobyte-non-ascii': utf8.encode(long.toString()),
  };
}

Future<Uint8List> _signWith(
  String entryPoint,
  Map<String, Object?> key,
  HashingAlgoType hash,
  Uint8List message,
) async {
  final pair = _pair(key);
  final secretKey = base64Decode(pair.atPrivateKey.privateKey);
  final rsa = switch (key['bits']) {
    2048 => RsaSignatureAlgo.rsa2048(hashing: hash),
    4096 => RsaSignatureAlgo.rsa4096(hashing: hash),
    _ => null,
  };
  return switch (entryPoint) {
    'RsaSignatureAlgo.signBytes' =>
      await rsa!.signBytes(message, secretKey: secretKey),
    'RsaSignatureAlgo.signBytesSync' =>
      rsa!.signBytesSync(message, secretKey: secretKey),
    'RsaSigningAlgo.sign' => RsaSigningAlgo(pair, hash).sign(message),
    'PkamSigningAlgo.sign' => PkamSigningAlgo(
        AtPkamKeyPair.create(
            pair.atPublicKey.publicKey, pair.atPrivateKey.privateKey),
        hash,
      ).sign(message),
    _ => throw ArgumentError(entryPoint),
  };
}

Future<Map<String, Object?>> _signatures(
  List<Map<String, Object?>> keys,
) async {
  final messages = _messages();
  final signatures = <Map<String, Object?>>[];
  for (final key in keys) {
    final entryPoints = [
      if (key['bits'] != 1024) ...[
        'RsaSignatureAlgo.signBytes',
        'RsaSignatureAlgo.signBytesSync',
      ],
      'RsaSigningAlgo.sign',
      'PkamSigningAlgo.sign',
    ];
    for (final message in messages.entries) {
      for (final hash in _hashes.entries) {
        for (final entryPoint in entryPoints) {
          final signature =
              await _signWith(entryPoint, key, hash.value, message.value);
          signatures.add({
            'key': key['id'],
            'message': message.key,
            'hash': hash.key,
            'entryPoint': entryPoint,
            'signature': base64Encode(signature),
          });
        }
      }
    }
  }
  return {
    'messages': [
      for (final MapEntry(:key, :value) in messages.entries)
        {
          'id': key,
          'utf8Length': value.length,
          'base64': base64Encode(value),
        },
    ],
    'signatures': signatures,
  };
}

Map<String, Object?> _rsaCiphertexts(List<Map<String, Object?>> keys) => {
      'ciphertexts': [
        for (final key in keys)
          for (final plaintext in _rsaPlaintexts.entries)
            {
              'key': key['id'],
              'plaintextId': plaintext.key,
              'plaintext': plaintext.value,
              'ciphertext': base64Encode(
                  RsaEncryptionAlgo.fromKeyPair(_pair(key))
                      .encrypt(utf8.encode(plaintext.value))),
            },
      ],
    };

Future<Map<String, Object?>> _aes() async {
  final keys = {
    'aes-a': AESKey.generate(32),
    'aes-b': AESKey.generate(32),
  };
  final randomIv = InitialisationVector.random(16);
  final ivs = {
    'random': InitialisationVector.fromBase64(base64Encode(randomIv.ivBytes)),
    'legacy': InitialisationVector.legacy(),
  };
  final encryptions = <Map<String, Object?>>[];
  for (final key in keys.entries) {
    for (final iv in ivs.entries) {
      for (final string in _aesStrings.entries) {
        for (final path in [
          'StringAESEncryptor.encrypt',
          'AESEncryptionAlgo.encrypt',
        ]) {
          encryptions.add({
            'path': path,
            'key': key.key,
            'iv': iv.key,
            'string': string.key,
            'outcome': await _outcome(() => switch (path) {
                  'StringAESEncryptor.encrypt' => StringAESEncryptor(key.value)
                      .encrypt(string.value, iv: iv.value),
                  _ => AESEncryptionAlgo(key.value).encrypt(
                      Uint8List.fromList(utf8.encode(string.value)),
                      iv: iv.value),
                }),
          });
        }
      }
    }
  }
  return {
    'keys': [
      for (final MapEntry(:key, :value) in keys.entries)
        {'id': key, 'length': value.getLength(), 'base64': value.key},
    ],
    'ivs': [
      for (final MapEntry(:key, :value) in ivs.entries)
        {'id': key, 'base64': base64Encode(value.ivBytes)},
    ],
    'strings': [
      for (final MapEntry(:key, :value) in _aesStrings.entries)
        {'id': key, 'text': value, 'utf8Length': utf8.encode(value).length},
    ],
    'encryptions': encryptions,
  };
}

Future<Map<String, Object?>> _refusals(List<Map<String, Object?>> keys) async {
  final key = keys.singleWhere((key) => key['id'] == _refusalKey);
  final pair = _pair(key);
  final publicKey = pair.atPublicKey.publicKey;
  final privateKey = pair.atPrivateKey.privateKey;
  final message = _messages()['short-ascii']!;
  final signature = await _signWith(
      'RsaSignatureAlgo.signBytes', key, HashingAlgoType.sha256, message);
  final plaintext = utf8.encode(_rsaPlaintexts['ascii']!);
  final ciphertext = RsaEncryptionAlgo.fromKeyPair(pair).encrypt(plaintext);

  Uint8List half(String base64Der) {
    final der = base64Decode(base64Der);
    return der.sublist(0, der.length ~/ 2);
  }

  final shapes = {
    'not-base64': (public: _notBase64, private: _notBase64),
    'base64-of-garbage': (
      public: base64Encode(utf8.encode(_garbage)),
      private: base64Encode(utf8.encode(_garbage)),
    ),
    'empty-string': (public: '', private: ''),
    'other-encoding': (public: privateKey, private: publicKey),
    'cut-in-half': (
      public: base64Encode(half(publicKey)),
      private: base64Encode(half(privateKey)),
    ),
  };

  const bytesEntryPoints = {
    'RsaSignatureAlgo.signBytes',
    'RsaSignatureAlgo.signBytesSync',
    'RsaSignatureAlgo.verifyBytes',
  };
  final rsa = RsaSignatureAlgo.rsa2048();
  final entryPoints = <String,
      FutureOr<Object?> Function(({String public, String private}) shape)>{
    'RsaSignatureAlgo.signBytes': (shape) =>
        rsa.signBytes(message, secretKey: base64Decode(shape.private)),
    'RsaSignatureAlgo.signBytesSync': (shape) =>
        rsa.signBytesSync(message, secretKey: base64Decode(shape.private)),
    'RsaSignatureAlgo.verifyBytes': (shape) => rsa.verifyBytes(message,
        signature: signature, publicKey: base64Decode(shape.public)),
    'RsaSigningAlgo.sign': (shape) => RsaSigningAlgo(
            RsaKeyPair.create(publicKey, shape.private), HashingAlgoType.sha256)
        .sign(message),
    'RsaSigningAlgo.verify': (shape) =>
        RsaSigningAlgo(pair, HashingAlgoType.sha256)
            .verify(message, signature, publicKey: shape.public),
    'PkamSigningAlgo.sign': (shape) => PkamSigningAlgo(
            AtPkamKeyPair.create(publicKey, shape.private),
            HashingAlgoType.sha256)
        .sign(message),
    'PkamSigningAlgo.verify': (shape) => PkamSigningAlgo(
            AtPkamKeyPair.create(publicKey, privateKey), HashingAlgoType.sha256)
        .verify(message, signature, publicKey: shape.public),
    'RsaEncryptionAlgo.encrypt': (shape) => RsaEncryptionAlgo.fromKeyPair(
            RsaKeyPair.create(shape.public, privateKey))
        .encrypt(Uint8List.fromList(plaintext)),
    'RsaEncryptionAlgo.decrypt': (shape) => RsaEncryptionAlgo.fromKeyPair(
            RsaKeyPair.create(publicKey, shape.private))
        .decrypt(ciphertext),
  };

  final outcomes = <Map<String, Object?>>[];
  for (final entryPoint in entryPoints.entries) {
    for (final shape in shapes.entries) {
      if (shape.key == 'not-base64' &&
          bytesEntryPoints.contains(entryPoint.key)) {
        continue;
      }
      outcomes.add({
        'entryPoint': entryPoint.key,
        'shape': shape.key,
        'outcome': await _outcome(() => entryPoint.value(shape.value)),
      });
    }
  }
  return {
    'key': key,
    'message': base64Encode(message),
    'signature': base64Encode(signature),
    'plaintext': _rsaPlaintexts['ascii'],
    'ciphertext': base64Encode(ciphertext),
    'shapes': {
      for (final MapEntry(:key, :value) in shapes.entries)
        key: {'public': value.public, 'private': value.private},
    },
    'outcomes': outcomes,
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

Map<String, String> _writeJson(File file, Object? document) {
  file.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(document)}\n',
  );
  return {'name': file.uri.pathSegments.last, 'sha256': _sha256(file)};
}

String _sha256(File file) => sha256.convert(file.readAsBytesSync()).toString();

({String version, String sha256}) _lockedPackage(String lock, String name) {
  final entry = RegExp(
    '^  $name:\\n((?:    .*\\n)+)',
    multiLine: true,
  ).firstMatch(lock);
  if (entry == null) throw StateError('$name is not in pubspec.lock');
  String field(String key) =>
      RegExp('$key: "?([^"\\n]+)"?').firstMatch(entry.group(1)!)!.group(1)!;
  return (version: field('version'), sha256: field('sha256'));
}
