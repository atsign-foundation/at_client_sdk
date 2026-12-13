import 'dart:convert';
import 'dart:io';

import 'package:pq_matrix_scenario/pq_matrix_scenario.dart'
    show rsaPublicKeyIsReadable;
import 'package:test/test.dart';

/// `rsa` is false for each public-key shape at_chops cannot read, and true for
/// the keys it can, whatever their size.
///
/// The shapes and keys are those at_chops 3.8.0 was recorded refusing and
/// accepting, read from the at_chops package's fixtures.
void main() {
  const fixtures =
      '../../../packages/at_chops/test/data/released/at_chops-3.8.0';
  final refusals = _json('$fixtures/refusals.json');
  final keys = (_json('$fixtures/keys.json')['keys'] as List)
      .cast<Map<String, dynamic>>();
  final shapes = (refusals['shapes'] as Map).cast<String, Map>();

  test('the fixtures hold the shapes and keys the loops below run over', () {
    expect(shapes.keys, [
      'not-base64',
      'base64-of-garbage',
      'empty-string',
      'other-encoding',
      'cut-in-half',
    ]);
    expect(keys.map((key) => key['bits']), [1024, 2048, 2048, 4096]);
  });

  for (final key in keys) {
    test('a ${key['bits']}-bit _apsk public key ${key['id']} is readable', () {
      rsaPublicKeyIsReadable(key['publicKey'] as String);
    });
  }

  for (final entry in shapes.entries) {
    test('the ${entry.key} public key is not readable', () {
      expect(() => rsaPublicKeyIsReadable(entry.value['public'] as String),
          throwsA(anything));
    });
  }

  test('a private key given where a public key belongs is not readable', () {
    expect(() => rsaPublicKeyIsReadable(keys.first['privateKey'] as String),
        throwsA(anything));
  });
}

Map<String, dynamic> _json(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
