import 'dart:typed_data';

import 'package:at_chops/at_chops_ffi.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_checks.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_dart_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher_select.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_sealer.dart';
import 'package:test/test.dart';

import 'aead_record_cases.dart';

void main() {
  defineAeadRecordCipherCases('pure Dart', AeadRecordDartCipher.new);
  defineWholeRecordCases(
      'pure Dart', AeadRecordSealer.pureDart, AeadRecordOpener.pureDart);

  group('AeadRecordNonce', () {
    test('XORs the record number into the last eight bytes, big-endian', () {
      final AeadRecordNonce zero = AeadRecordNonce(Uint8List(12));
      final AeadRecordNonce iv =
          AeadRecordNonce(hexBytes('a1b2c3d4e5f60718293a4b5c'));
      final Map<int, List<String>> cases = <int, List<String>>{
        0: <String>['000000000000000000000000', 'a1b2c3d4e5f60718293a4b5c'],
        7: <String>['000000000000000000000007', 'a1b2c3d4e5f60718293a4b5b'],
        0xffffffff: <String>[
          '0000000000000000ffffffff',
          'a1b2c3d4e5f60718d6c5b4a3'
        ],
        0x100000000: <String>[
          '000000000000000100000000',
          'a1b2c3d4e5f60719293a4b5c'
        ],
        0x0123456789abcdef: <String>[
          '000000000123456789abcdef',
          'a1b2c3d4e4d5427fa09186b3'
        ],
      };
      cases.forEach((int n, List<String> want) {
        expect(hexOf(zero.at(n)), want[0], reason: 'zero iv, record $n');
        expect(hexOf(iv.at(n)), want[1], reason: 'iv, record $n');
      });
    });
  });

  group('key ratchet vectors (computed independently with Python hmac)', () {
    test('secret_0 = 01..20 gives the pinned keys and secrets', () {
      final Uint8List secret0 =
          Uint8List.fromList(List<int>.generate(32, (int i) => i + 1));
      final Uint8List secret1 = aeadRecordNextSecret(secret0);
      final Uint8List secret2 = aeadRecordNextSecret(secret1);
      expect(hexOf(aeadRecordKeyOf(secret0)),
          '6e6ccd8f40b201b5a182480f286c6d6c5e0bed08700e3e197177933c06a92a50');
      expect(hexOf(secret1),
          '08255cd16bf17f56a78eceadacfdd6be8511150de1417148fac1ed2130776f24');
      expect(hexOf(aeadRecordKeyOf(secret1)),
          'b34b560c3a5cb854792ba7510fb6873e990fdabd25e5d34c748c8a53a6a92548');
      expect(hexOf(secret2),
          'b4ca5ea9c45d103da08406250f357d34b3eb150b8c0a99f34ac97b6aa34f95be');
      expect(hexOf(aeadRecordKeyOf(secret2)),
          '6b69fa571da0479618a4e1fcefe25477f2d6fdb5c9bd9c72d962dbc888e50249');
    });

    test('each derivation is one HMAC-SHA256 over the label and 0x01', () {
      final Uint8List secret0 =
          Uint8List.fromList(List<int>.generate(32, (int i) => i + 1));
      expect(
          hexOf(aeadRecordKeyOf(secret0)),
          hexOf(HmacSha256.compute(
              secret0,
              Uint8List.fromList(
                  <int>[...'at_chops aead record key'.codeUnits, 1]))));
      expect(
          hexOf(aeadRecordNextSecret(secret0)),
          hexOf(HmacSha256.compute(
              secret0,
              Uint8List.fromList(
                  <int>[...'at_chops aead record secret'.codeUnits, 1]))));
      expect(AeadRecordSpec.keyLabel, 'at_chops aead record key');
      expect(AeadRecordSpec.updateLabel, 'at_chops aead record secret');
      expect(AeadRecordSpec.recordsPerKey, 65536);
      expect(AeadRecordSpec.maxRecordLength, 65536);
    });
  });

  group('backend selection', () {
    for (final AeadAlgorithm a in AeadAlgorithm.values) {
      group(a.name, () {
        test('A host with no OpenSSL still works', () {
          // The choice AtPqc makes when it could load no libcrypto.
          AeadRecordCipher noLibCrypto(Uint8List k) =>
              aeadRecordCipherFor(null, a, k, servedByOpenSsl: false);
          final AeadRecordCipher c = noLibCrypto(Uint8List(32));
          addTearDown(c.dispose);
          expect(c, isA<AeadRecordDartCipher>());
          expect(c.algorithm, a);

          final Uint8List key = randomBytes(32);
          final Uint8List iv = randomBytes(12);
          final Uint8List aad = Uint8List.fromList(<int>[0, 7]);
          final AeadRecordSealer atPqcSealer =
              AtPqc.aeadRecordSealer(a, secret: key, iv: iv);
          final AeadRecordOpener atPqcOpener =
              AtPqc.aeadRecordOpener(a, secret: key, iv: iv);
          final AeadRecordSealer noLibSealer =
              aeadRecordSealerWith(noLibCrypto, secret: key, iv: iv);
          final AeadRecordOpener noLibOpener =
              aeadRecordOpenerWith(noLibCrypto, secret: key, iv: iv);
          addTearDown(() {
            atPqcSealer.dispose();
            atPqcOpener.dispose();
            noLibSealer.dispose();
            noLibOpener.dispose();
          });
          for (int i = 0; i < 5; i++) {
            final Uint8List plain = randomBytes(i * 300);
            final Uint8List r1 = atPqcSealer.seal(plain, aad: aad);
            final Uint8List r2 = noLibSealer.seal(plain, aad: aad);
            expect(hexOf(r1), hexOf(r2), reason: 'record $i');
            expect(noLibOpener.open(r1, aad: aad), plain);
            expect(atPqcOpener.open(r2, aad: aad), plain);
          }
        });

        test('AtPqc refuses a bad iv or secret', () {
          expect(
              () => AtPqc.aeadRecordSealer(a,
                  secret: Uint8List(32), iv: Uint8List(8)),
              throwsArgumentError);
          expect(
              () => AtPqc.aeadRecordSealer(a,
                  secret: Uint8List(31), iv: Uint8List(12)),
              throwsArgumentError);
          expect(
              () => AtPqc.aeadRecordOpener(a,
                  secret: Uint8List(33), iv: Uint8List(12)),
              throwsArgumentError);
        });
      });
    }
  });
}
