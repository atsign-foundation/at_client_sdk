@Tags(['ffi'])
library;

import 'dart:ffi';
import 'dart:io';

import 'package:at_chops/at_chops_ffi.dart';
import 'package:at_chops/src/algorithm/encryption/aead_algorithm_order.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher_select.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_dart_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_ffi_cipher.dart';
import 'package:at_chops/src/algorithm/ffi/openssl_version.dart';
import 'package:test/test.dart';

import 'aead_record_cases.dart';
import 'recording_allocator.dart';

void main() {
  final DynamicLibrary? lib = tryLoadLibCrypto();
  final Object noLib =
      lib == null ? 'libcrypto not available on this host' : false;
  bool served(AeadAlgorithm a) =>
      lib != null && libCryptoServesAeadAlgorithm(lib, a);

  group('AtPqc.aeadAlgorithmsFastestFirst', () {
    test('holds every algorithm exactly once', () {
      expect(AtPqc.aeadAlgorithmsFastestFirst.toSet(),
          AeadAlgorithm.values.toSet());
      expect(AtPqc.aeadAlgorithmsFastestFirst,
          hasLength(AeadAlgorithm.values.length));
    });

    test('follows the rule for this host', () {
      final String? cpuInfo = lib == null ? null : libCryptoCpuInfo(lib);
      // ignore: avoid_print
      print('libcrypto CPU info: $cpuInfo; '
          'order: ${AtPqc.aeadAlgorithmsFastestFirst.map((a) => a.name)}');
      expect(
          AtPqc.aeadAlgorithmsFastestFirst,
          aeadAlgorithmsFastestFirstFor(
              aesGcmOverOpenSsl: served(AeadAlgorithm.aes256Gcm),
              chacha20Poly1305OverOpenSsl:
                  served(AeadAlgorithm.chacha20Poly1305),
              aesGcmHardware:
                  cpuInfo != null && cpuInfoReportsAesGcmHardware(cpuInfo)));
    });

    test('The faster cipher for this host is named first', () {
      final String? cpuInfo = libCryptoCpuInfo(lib!);
      expect(cpuInfo, isNotNull);
      final bool hardware = cpuInfoReportsAesGcmHardware(cpuInfo!);
      if (Abi.current() == Abi.macosArm64) {
        expect(hardware, isTrue, reason: cpuInfo);
      }
      expect(
          AtPqc.aeadAlgorithmsFastestFirst.first,
          hardware
              ? AeadAlgorithm.aes256Gcm
              : AeadAlgorithm.chacha20Poly1305,
          reason: cpuInfo);

      // A process has one libcrypto, so both kinds of host go through the
      // rule AtPqc applies, with what OpenSSL reports on each.
      AeadAlgorithm firstFor(String reported) => aeadAlgorithmsFastestFirstFor(
              aesGcmOverOpenSsl: true,
              chacha20Poly1305OverOpenSsl: true,
              aesGcmHardware: cpuInfoReportsAesGcmHardware(reported))
          .first;
      expect(firstFor('CPUINFO: OPENSSL_armcap=0x987d'),
          AeadAlgorithm.aes256Gcm);
      expect(firstFor('CPUINFO: OPENSSL_armcap=0x1 env:0x1'),
          AeadAlgorithm.chacha20Poly1305);
    }, skip: noLib);
  });

  group('cpuInfoReportsAesGcmHardware', () {
    test('agrees with the kernel on Linux', () {
      final RegExpMatch? flags =
          RegExp(r'^(?:flags|Features)\s*:(.*)$', multiLine: true)
              .firstMatch(File('/proc/cpuinfo').readAsStringSync());
      expect(flags, isNotNull, reason: 'no CPU flags in /proc/cpuinfo');
      final Set<String> names = flags![1]!.trim().split(RegExp(r'\s+')).toSet();
      final bool kernelSees = names.contains('aes') &&
          (names.contains('pclmulqdq') || names.contains('pmull'));
      final String? cpuInfo = libCryptoCpuInfo(lib!);
      expect(cpuInfo, isNotNull);
      expect(cpuInfoReportsAesGcmHardware(cpuInfo!), kernelSees,
          reason: cpuInfo);
    },
        skip: lib == null
            ? 'libcrypto not available on this host'
            : !Platform.isLinux
                ? 'not Linux'
                : false);
  });

  group('the record cipher and the order share one answer', () {
    for (final AeadAlgorithm a in AeadAlgorithm.values) {
      test('${a.name}: a saved "not served" answer gives the pure-Dart cipher',
          () {
        final AeadRecordCipher c = aeadRecordCipherFor(lib, a, randomBytes(32),
            servedByOpenSsl: false);
        addTearDown(c.dispose);
        expect(c, isA<AeadRecordDartCipher>());
      }, skip: noLib);

      test('${a.name}: a saved "served" answer gives the OpenSSL cipher', () {
        final AeadRecordCipher c =
            aeadRecordCipherFor(lib, a, randomBytes(32), servedByOpenSsl: true);
        addTearDown(c.dispose);
        expect(c, isA<AeadRecordFfiCipher>());
      },
          skip: lib == null
              ? 'libcrypto not available on this host'
              : served(a)
                  ? false
                  : 'libcrypto does not serve ${a.name}');

      test('${a.name}: AtPqc.aeadRecordSealer uses OpenSSL exactly when served',
          () {
        final RecordingAllocator recorder = recordSecretBuffers();
        final AeadRecordSealer s = AtPqc.aeadRecordSealer(a,
            secret: randomBytes(32), iv: randomBytes(12));
        addTearDown(s.dispose);
        s.seal(randomBytes(64));
        expect(recorder.liveCount > 0, served(a),
            reason: 'only the OpenSSL backend allocates native buffers');
      });
    }
  });
}
