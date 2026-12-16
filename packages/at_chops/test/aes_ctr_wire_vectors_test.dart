import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:test/test.dart';

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List _unhex(String hex) => Uint8List.fromList([
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ]);

/// Catalogue: features/at_chops/web_compile_and_released_bytes.feature
void main() {
  final iv = InitialisationVector(
      Uint8List.fromList(List.generate(16, (i) => 0x10 + i)));
  // 70 bytes: PKCS7 pads to 80, five AES blocks.
  final plaintext =
      Uint8List.fromList(List.generate(70, (i) => (i * 7 + 3) & 0xff));

  // Bytes verified against OpenSSL and against trunk's better_cryptography
  // backend. The released at_chops 3.8.0 fixture pins AES-256 only, so these
  // add AES-128 and AES-192; AES-256 is here too because the browser test
  // pins the same three ciphertexts.
  group('AES-CTR encrypts to the pinned ciphertext and decrypts it back', () {
    final vectors = <int, String>{
      16: '04f4fe6cfef32e5aab4ca741d9caf7ffe1b8448c579a1fa6edcbc4a24c370bd4'
          '29cbc99fcae3f5bf7eb4a31c96eb783603a807dc3434c0f1a701aca269a264b4'
          'f5ce2f1c41c91fc073c08122468b9835',
      24: '90a42a6780e4c521a647eff9a2bc2a4188c7c505329335ffcf955218d3912f0a'
          '495e0e27a93effdba936003cda8bdd479f8a62391828d65ab42dd648695c7f54'
          'fe41ed4f15bb20257d3c77758c0e81fd',
      32: 'eac9fe92ad127ed2cb36d58661b9cde28abbca12740259451d4029839ae5e50f'
          'c5f28deac8c2e26bfe3e5fc21b03964934e3d656bca2e7dd22202c965aa7f6e6'
          '9174a063aca02a9e4796469c4c6320f1',
    };

    for (final entry in vectors.entries) {
      final keyBytes = entry.key;
      final key = AESKey(base64Encode(List.generate(keyBytes, (i) => i)));

      test('AES-${keyBytes * 8} encrypts to the pinned ciphertext', () async {
        final ciphertext =
            await AESEncryptionAlgo(key).encrypt(plaintext, iv: iv);
        expect(_hex(ciphertext), entry.value);
      });

      test('AES-${keyBytes * 8} decrypts the pinned ciphertext', () async {
        final decrypted =
            await AESEncryptionAlgo(key).decrypt(_unhex(entry.value), iv: iv);
        expect(decrypted, plaintext);
      });
    }
  });
}
