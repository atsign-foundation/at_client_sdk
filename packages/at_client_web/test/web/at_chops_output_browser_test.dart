@TestOn('browser')
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart' show DartAesCtr;
import 'package:test/test.dart';

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List _unhex(String hex) => Uint8List.fromList([
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ]);

/// Catalogue: features/at_chops/web_compile_and_released_bytes.feature
void main() {
  group(
      "In a browser, AES-CTR and Ed25519 run on package:cryptography's browser "
      "implementation and keep their bytes", () {
    group('the AES-CTR algorithm at_chops builds in the browser', () {
      test('package:cryptography uses its browser implementation', () {
        expect(Cryptography.instance, isA<BrowserCryptography>());
        expect(BrowserCryptography.isSupported, true);
      });

      final aesCtrs = <int, AesCtr>{
        16: AesCtr.with128bits(macAlgorithm: MacAlgorithm.empty),
        24: AesCtr.with192bits(macAlgorithm: MacAlgorithm.empty),
        32: AesCtr.with256bits(macAlgorithm: MacAlgorithm.empty),
      };
      for (final entry in aesCtrs.entries) {
        final expected = entry.key == 24 ? 'DartAesCtr' : 'BrowserAesCtr';
        test('a ${entry.key}-byte key builds $expected', () {
          expect(entry.value.runtimeType.toString(), expected);
          // BrowserAesCtr is not exported; DartAesCtr is, so pin that side too.
          if (entry.key == 24) {
            expect(entry.value, isA<DartAesCtr>());
          } else {
            expect(entry.value, isNot(isA<DartAesCtr>()));
          }
        });
      }

      test('Ed25519 builds BrowserEd25519', () {
        expect(Ed25519().runtimeType.toString(), 'BrowserEd25519');
      });
    });

    final iv = InitialisationVector(
        Uint8List.fromList(List.generate(16, (i) => 0x10 + i)));
    // 70 bytes: PKCS7 pads to 80, five AES blocks.
    final plaintext =
        Uint8List.fromList(List.generate(70, (i) => (i * 7 + 3) & 0xff));

    // Bytes verified against OpenSSL and against trunk's better_cryptography
    // backend.
    group('AES-CTR ciphertext for a fixed key, IV and multi-block plaintext',
        () {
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

    group('Ed25519 for a fixed seed and message', () {
      final seed = List.generate(32, (i) => i);
      final message = Uint8List.fromList(utf8.encode('hello'));
      // These equal at_chops 3.8.0's `ascending` / `short-ascii` vector in
      // packages/at_chops/test/data/released/at_chops-3.8.0/ed25519.json.
      const publicKeyHex =
          '03a107bff3ce10be1d70dd18e74bc09967e4d6309ba50d5f1ddc8664125531b8';
      const signatureHex =
          'e1a7fca94a835127885b99e2eba733d6ee5bf5dc463ed8385eb6f1dcaa1117c0'
          'f151750a10f46f5b3796a91203578f702c85c67c334b5689a516284d499f710f';

      test('the seed derives the pinned public key', () async {
        final keyPair = await Ed25519().newKeyPairFromSeed(seed);
        expect(_hex((await keyPair.extractPublicKey()).bytes), publicKeyHex);
      });

      test('signing produces the pinned signature', () async {
        final signingAlgo = Ed25519SigningAlgo()
          ..ed25519KeyPair = await Ed25519().newKeyPairFromSeed(seed);
        expect(_hex(await signingAlgo.sign(message)), signatureHex);
      });

      test('the pinned signature verifies against the pinned public key',
          () async {
        final verified = await Ed25519SigningAlgo().verify(
            message, _unhex(signatureHex),
            publicKey: String.fromCharCodes(_unhex(publicKeyHex)));
        expect(verified, true);
      });
    });
  });
}
