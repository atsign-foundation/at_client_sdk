/// Records the Ed25519 public keys and signatures the at_chops this arm
/// resolves makes from fixed seeds, through `Ed25519SigningAlgo`, with the key
/// pair that release takes.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// at_chops 3.8.0's Ed25519SigningAlgo takes this package's key pair type; the
// arm's lockfile already holds the version that release resolves.
// ignore: depend_on_referenced_packages
import 'package:better_cryptography/better_cryptography.dart';
import 'package:at_chops/at_chops.dart';
import 'package:crypto/crypto.dart';

const _seeds = {
  'zeros': '0000000000000000000000000000000000000000000000000000000000000000',
  'ascending':
      '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f',
  'ones': 'ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff',
  'rfc8032-test-1':
      '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
};

/// Writes `ed25519.json` into the fixture directory named in [args], and adds
/// it to that directory's `provenance.json`.
Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr.writeln(
        'usage: dart run bin/capture_ed25519.dart <fixture directory>');
    exit(2);
  }
  final dir = Directory(args.single);
  final output = File('${dir.path}/ed25519.json');
  if (output.existsSync()) {
    throw StateError('${output.path} exists');
  }

  final messages = _messages();
  final vectors = <Map<String, Object?>>[];
  for (final MapEntry(key: seedId, value: seedHex) in _seeds.entries) {
    final seed = _hex(seedHex);
    final pair = await Ed25519().newKeyPairFromSeed(seed);
    final publicKey = (await pair.extractPublicKey()).bytes;
    final algo = Ed25519SigningAlgo()..ed25519KeyPair = pair;
    for (final MapEntry(key: messageId, value: message) in messages.entries) {
      final signature = await algo.sign(message);
      final verified = await algo.verify(message, signature,
          publicKey: String.fromCharCodes(publicKey));
      if (!verified) {
        throw StateError('$seedId/$messageId does not verify');
      }
      vectors.add({
        'seed': seedId,
        'message': messageId,
        'publicKey': base64Encode(publicKey),
        'signature': base64Encode(signature),
      });
    }
  }

  final written = _writeJson(output, {
    'seeds': {
      for (final MapEntry(:key, :value) in _seeds.entries)
        key: base64Encode(_hex(value)),
    },
    'messages': {
      for (final MapEntry(:key, :value) in messages.entries)
        key: base64Encode(value),
    },
    'vectors': vectors,
  });

  final provenanceFile = File('${dir.path}/provenance.json');
  final provenance =
      jsonDecode(provenanceFile.readAsStringSync()) as Map<String, dynamic>;
  (provenance['fixtures'] as List).add(written);
  provenance['ed25519'] = {
    'command': 'cd tests/at_chops_vectors/released/3.8.0 && '
        'dart pub get --enforce-lockfile && '
        'dart run bin/capture_ed25519.dart <fixture directory>',
    'capturedAt': DateTime.now().toUtc().toIso8601String(),
  };
  _writeJson(provenanceFile, provenance);
}

Map<String, Uint8List> _messages() {
  final long = StringBuffer();
  for (var i = 0; long.length < 3000; i++) {
    long.write('line $i: Grüße aus Zürich, 你好，世界, 🔐 — a non-ASCII line\n');
  }
  return {
    'empty': Uint8List(0),
    'short-ascii': Uint8List.fromList(utf8.encode('hello')),
    'multi-kilobyte-non-ascii':
        Uint8List.fromList(utf8.encode(long.toString())),
  };
}

Uint8List _hex(String hex) => Uint8List.fromList([
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ]);

Map<String, String> _writeJson(File file, Object? document) {
  file.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(document)}\n',
  );
  return {'name': file.uri.pathSegments.last, 'sha256': _sha256(file)};
}

String _sha256(File file) => sha256.convert(file.readAsBytesSync()).toString();
