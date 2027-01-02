@Tags(['ffi'])
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:at_chops/at_chops_ffi.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher_select.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_dart_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_ffi_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_sealer.dart';
import 'package:test/test.dart';

import 'aead_record_cases.dart';
import 'recording_allocator.dart';

void main() {
  final StringBuffer loadedPath = StringBuffer();
  final DynamicLibrary? lib = tryLoadLibCrypto(loadedPath: loadedPath);

  setUpAll(() {
    if (lib == null) fail('libcrypto not available on this host');
    // ignore: avoid_print
    print('libcrypto loaded from: $loadedPath');
    expect(libCryptoSupportsAesGcm(lib), isTrue);
    expect(libCryptoSupportsChaCha20Poly1305(lib), isTrue);
  });

  AeadRecordFfiCipher makeFfi(AeadAlgorithm a, Uint8List key) {
    if (lib == null) fail('libcrypto not available on this host');
    return AeadRecordFfiCipher.fromLib(lib, a, key);
  }

  defineAeadRecordCipherCases('OpenSSL', makeFfi);
  defineWholeRecordCases(
      'OpenSSL', AtPqc.aeadRecordSealer, AtPqc.aeadRecordOpener);

  for (final AeadAlgorithm a in AeadAlgorithm.values) {
    group('${a.name}: OpenSSL and pure Dart agree', () {
      test(
          'identical records over many calls on one object, each opens '
          'the other\'s', () {
        final Uint8List key = randomBytes(32);
        final AeadRecordFfiCipher ffi = makeFfi(a, key);
        final AeadRecordDartCipher dart = AeadRecordDartCipher(a, key);
        addTearDown(ffi.dispose);
        addTearDown(dart.dispose);
        for (final int size in <int>[
          0,
          1,
          15,
          16,
          17,
          255,
          1400,
          4096,
          16384,
          70000,
          3,
          1400
        ]) {
          final Uint8List nonce = randomBytes(12);
          final Uint8List? aad = size.isEven ? randomBytes(size % 29) : null;
          final Uint8List plain = randomBytes(size);
          final Uint8List fromFfi = ffi.seal(plain, nonce: nonce, aad: aad);
          final Uint8List fromDart = dart.seal(plain, nonce: nonce, aad: aad);
          expect(hexOf(fromFfi), hexOf(fromDart), reason: '$size bytes');
          expect(ffi.open(fromDart, nonce: nonce, aad: aad), plain);
          expect(dart.open(fromFfi, nonce: nonce, aad: aad), plain);
        }
      });

      test('Every implementation makes the same records', () {
        AeadRecordCipher ffi(Uint8List k) => makeFfi(a, k);
        AeadRecordCipher dart(Uint8List k) => AeadRecordDartCipher(a, k);
        final Uint8List secret = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        final AeadRecordSealer ffiSealer =
            aeadRecordSealerWith(ffi, secret: secret, iv: iv);
        final AeadRecordSealer dartSealer =
            aeadRecordSealerWith(dart, secret: secret, iv: iv);
        final AeadRecordOpener ffiOpener =
            aeadRecordOpenerWith(ffi, secret: secret, iv: iv);
        final AeadRecordOpener dartOpener =
            aeadRecordOpenerWith(dart, secret: secret, iv: iv);
        addTearDown(() {
          ffiSealer.dispose();
          dartSealer.dispose();
          ffiOpener.dispose();
          dartOpener.dispose();
        });
        const int n = AeadRecordSpec.recordsPerKey;
        final Set<int> checkpoints = <int>{n - 1, n, n + 1, 2 * n};
        final Uint8List small = Uint8List.fromList(<int>[9]);
        for (int i = 0; i <= 2 * n; i++) {
          final Uint8List plain =
              checkpoints.contains(i) ? randomBytes(5) : small;
          final Uint8List aad = Uint8List.fromList(<int>[0, plain.length]);
          final Uint8List fromFfi = ffiSealer.seal(plain, aad: aad);
          final Uint8List fromDart = dartSealer.seal(plain, aad: aad);
          final String want = hexOf(plain);
          if (hexOf(fromFfi) != hexOf(fromDart)) fail('record $i differs');
          if (hexOf(dartOpener.open(fromFfi, aad: aad)) != want ||
              hexOf(ffiOpener.open(fromDart, aad: aad)) != want) {
            fail('record $i opened wrongly');
          }
        }
        expect(ffiOpener.recordsOpened, 2 * n + 1);
        expect(dartOpener.recordsOpened, 2 * n + 1);

        final Iterable<AeadVector> vectors =
            publishedVectors.where((AeadVector v) => v.algorithm == a);
        expect(vectors, isNotEmpty);
        for (final AeadVector v in vectors) {
          final String record = hexOf(<int>[...v.cipherText, ...v.tag]);
          for (final AeadRecordCipher c in <AeadRecordCipher>[
            ffi(v.key),
            dart(v.key)
          ]) {
            addTearDown(c.dispose);
            expect(hexOf(c.seal(v.plaintext, nonce: v.nonce, aad: v.aad)),
                record,
                reason: '${v.name}, ${c.runtimeType}');
          }
        }
      });
    });
  }

  group('AES-256-GCM: AesGcm256FfiAlgo interop', () {
    for (final int size in <int>[0, 1, 1400]) {
      test('$size bytes, both directions', () async {
        final Uint8List key = randomBytes(32);
        final Uint8List nonce = randomBytes(12);
        final Uint8List aad = randomBytes(5);
        final Uint8List plain = randomBytes(size);
        final AeadRecordFfiCipher c = makeFfi(AeadAlgorithm.aes256Gcm, key);
        addTearDown(c.dispose);
        final AesGcm256FfiAlgo oneShot =
            AesGcm256FfiAlgo.fromLib(lib!, AESKey(base64Encode(key)));
        final Uint8List fromOneShot = await oneShot.encrypt(plain,
            iv: InitialisationVector(nonce), aad: aad);
        final Uint8List fromRecord = c.seal(plain, nonce: nonce, aad: aad);
        expect(hexOf(fromRecord), hexOf(fromOneShot));
        expect(c.open(fromOneShot, nonce: nonce, aad: aad), plain);
        expect(
            await oneShot.decrypt(fromRecord,
                iv: InitialisationVector(nonce), aad: aad),
            plain);
      });
    }
  });

  for (final AeadAlgorithm a in AeadAlgorithm.values) {
    test('${a.name}: selection picks OpenSSL when libcrypto supports it', () {
      final AeadRecordCipher c = aeadRecordCipherFor(lib, a, randomBytes(32),
          servedByOpenSsl: libCryptoServesAeadAlgorithm(lib!, a));
      addTearDown(c.dispose);
      expect(c, isA<AeadRecordFfiCipher>());
    });
  }

  for (final AeadAlgorithm a in AeadAlgorithm.values) {
    test('${a.name}: AtPqc.aeadRecordSealer resolves to OpenSSL here', () {
      final RecordingAllocator recorder = recordSecretBuffers();
      final AeadRecordSealer s = AtPqc.aeadRecordSealer(a,
          secret: randomBytes(32), iv: randomBytes(12));
      addTearDown(s.dispose);
      s.seal(randomBytes(64));
      expect(recorder.liveCount, isPositive,
          reason: 'only the OpenSSL backend allocates native buffers');

      final AeadRecordSealer d = AeadRecordSealer.pureDart(a,
          secret: randomBytes(32), iv: randomBytes(12));
      addTearDown(d.dispose);
      final int before = recorder.liveCount;
      d.seal(randomBytes(64));
      expect(recorder.liveCount, before,
          reason: 'negative control: pure Dart allocates none');
    });
  }

  test('AeadRecordFfiCipher.fromLib refuses a wrong key before any lookup', () {
    expect(
        () => AeadRecordFfiCipher.fromLib(
            DynamicLibrary.process(), AeadAlgorithm.aes256Gcm, Uint8List(31)),
        throwsArgumentError);
  });
}
