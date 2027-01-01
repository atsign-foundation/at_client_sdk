import 'package:at_chops/src/algorithm/encryption/aead_algorithm.dart';
import 'package:at_chops/src/algorithm/encryption/aead_algorithm_order.dart';
import 'package:test/test.dart';

const List<AeadAlgorithm> aesFirst = <AeadAlgorithm>[
  AeadAlgorithm.aes256Gcm,
  AeadAlgorithm.chacha20Poly1305,
];

const List<AeadAlgorithm> chachaFirst = <AeadAlgorithm>[
  AeadAlgorithm.chacha20Poly1305,
  AeadAlgorithm.aes256Gcm,
];

/// The first `OPENSSL_ia32cap` field, CPUID.1.ECX above CPUID.1.EDX, printed
/// as OpenSSL 3.0 to 3.4 do: two unpadded fields.
String ia32capBefore3_5(int ecx) =>
    'CPUINFO: OPENSSL_ia32cap=0x${_firstField(ecx).toRadixString(16)}'
    ':0x29c67af';

/// The same field printed as OpenSSL 3.5 onward do: five 16-digit fields.
String ia32capFrom3_5(int ecx) {
  String field(BigInt v) => '0x${v.toRadixString(16).padLeft(16, '0')}';
  return 'CPUINFO: OPENSSL_ia32cap=${field(_firstField(ecx))}'
      ':${field(BigInt.from(0x29c67af))}:${field(BigInt.zero)}'
      ':${field(BigInt.zero)}:${field(BigInt.zero)}';
}

BigInt _firstField(int ecx) =>
    (BigInt.from(ecx) << 32) | BigInt.from(0x178bfbff);

const int hypervisor = 0x80000000;
const int aesNi = 1 << 25;
const int pclmulqdq = 1 << 1;
const int otherEcxBits = 0x7cda3201;

void main() {
  group('aeadAlgorithmsFastestFirstFor', () {
    final Map<(bool, bool, bool), List<AeadAlgorithm>> expected =
        <(bool, bool, bool), List<AeadAlgorithm>>{
      (true, true, true): aesFirst,
      (true, false, true): aesFirst,
      (true, true, false): chachaFirst,
      (false, true, true): chachaFirst,
      (false, true, false): chachaFirst,
      (true, false, false): aesFirst,
      (false, false, true): chachaFirst,
      (false, false, false): chachaFirst,
    };

    for (final MapEntry<(bool, bool, bool), List<AeadAlgorithm>> e
        in expected.entries) {
      final (bool aes, bool chacha, bool hardware) = e.key;
      test(
          'AES-GCM over OpenSSL $aes, ChaCha20-Poly1305 over OpenSSL $chacha, '
          'AES-GCM hardware $hardware', () {
        expect(
            aeadAlgorithmsFastestFirstFor(
                aesGcmOverOpenSsl: aes,
                chacha20Poly1305OverOpenSsl: chacha,
                aesGcmHardware: hardware),
            e.value);
      });
    }

    test('the table covers every combination', () {
      expect(expected, hasLength(8));
    });

    test('the list is unmodifiable', () {
      final List<AeadAlgorithm> order = aeadAlgorithmsFastestFirstFor(
          aesGcmOverOpenSsl: true,
          chacha20Poly1305OverOpenSsl: true,
          aesGcmHardware: true);
      expect(() => order.add(AeadAlgorithm.aes256Gcm), throwsUnsupportedError);
      expect(() => order[0] = AeadAlgorithm.chacha20Poly1305,
          throwsUnsupportedError);
    });
  });

  group('cpuInfoReportsAesGcmHardware on ARM', () {
    test('Apple M4, detected', () {
      expect(cpuInfoReportsAesGcmHardware('CPUINFO: OPENSSL_armcap=0x987d'),
          isTrue);
    });

    test('Apple M4, masked to NEON by OPENSSL_armcap', () {
      expect(
          cpuInfoReportsAesGcmHardware('CPUINFO: OPENSSL_armcap=0x1 env:0x1'),
          isFalse);
    });

    test('Linux arm64', () {
      expect(
          cpuInfoReportsAesGcmHardware('CPUINFO: OPENSSL_armcap=0xfd'), isTrue);
    });

    test('carry-less multiply without AES', () {
      expect(cpuInfoReportsAesGcmHardware('CPUINFO: OPENSSL_armcap=0x21'),
          isFalse);
    });

    test('Apple M4, masked to NEON with AES and carry-less multiply', () {
      expect(
          cpuInfoReportsAesGcmHardware('CPUINFO: OPENSSL_armcap=0x25 env:0x25'),
          isTrue);
    });

    test('Apple M4, masked to NEON with SHA-1 and carry-less multiply', () {
      expect(
          cpuInfoReportsAesGcmHardware('CPUINFO: OPENSSL_armcap=0x29 env:0x29'),
          isFalse);
    });

    test('AES without carry-less multiply', () {
      expect(
          cpuInfoReportsAesGcmHardware('CPUINFO: OPENSSL_armcap=0x5'), isFalse);
    });
  });

  group('cpuInfoReportsAesGcmHardware on x86', () {
    test('emulated amd64, OpenSSL 3.0.13', () {
      expect(
          cpuInfoReportsAesGcmHardware(
              'CPUINFO: OPENSSL_ia32cap=0x7ed8320f4f8b8f15:0x128'),
          isTrue);
    });

    for (final (String release, String Function(int) format)
        in <(String, String Function(int))>[
      ('OpenSSL 3.0 to 3.4', ia32capBefore3_5),
      ('OpenSSL 3.5 onward', ia32capFrom3_5),
    ]) {
      test('$release: AES-NI and PCLMULQDQ under a hypervisor', () {
        final String info =
            format(otherEcxBits | hypervisor | aesNi | pclmulqdq);
        expect(info, matches(RegExp('=0x[89a-f]')),
            reason: 'positive control: bit 63 set');
        expect(cpuInfoReportsAesGcmHardware(info), isTrue);
      });

      test('$release: AES-NI and PCLMULQDQ on bare metal', () {
        final String info = format(otherEcxBits | aesNi | pclmulqdq);
        expect(info, matches(RegExp('=0x[0-7]')),
            reason: 'positive control: bit 63 clear');
        expect(cpuInfoReportsAesGcmHardware(info), isTrue);
      });

      test('$release: AES-NI without PCLMULQDQ', () {
        expect(
            cpuInfoReportsAesGcmHardware(
                format(otherEcxBits | hypervisor | aesNi)),
            isFalse);
      });

      test('$release: PCLMULQDQ without AES-NI', () {
        expect(
            cpuInfoReportsAesGcmHardware(
                format(otherEcxBits | hypervisor | pclmulqdq)),
            isFalse);
      });

      test('$release: neither', () {
        expect(cpuInfoReportsAesGcmHardware(format(otherEcxBits | hypervisor)),
            isFalse);
      });
    }

    test('OpenSSL 3.0 to 3.4: a field shorter than 16 digits', () {
      final String info = ia32capBefore3_5(aesNi | pclmulqdq);
      expect(info, startsWith('CPUINFO: OPENSSL_ia32cap=0x2000002178bfbff:'),
          reason: 'positive control: 15 digits, unpadded');
      expect(cpuInfoReportsAesGcmHardware(info), isTrue);
    });

    test('OpenSSL 3.0 to 3.4: a field with nothing above bit 31', () {
      expect(
          cpuInfoReportsAesGcmHardware(
              'CPUINFO: OPENSSL_ia32cap=0x178bfbff:0x0'),
          isFalse);
    });

    test('a field of 17 digits', () {
      expect(
          cpuInfoReportsAesGcmHardware(
              'CPUINFO: OPENSSL_ia32cap=0x1fedb3203178bfbff:0x0'),
          isFalse);
    });
  });

  group('cpuInfoReportsAesGcmHardware on anything else', () {
    test('a build with no capability string', () {
      expect(cpuInfoReportsAesGcmHardware('CPUINFO: N/A'), isFalse);
    });

    test('empty', () {
      expect(cpuInfoReportsAesGcmHardware(''), isFalse);
    });

    test('garbage', () {
      expect(cpuInfoReportsAesGcmHardware('not available'), isFalse);
    });

    test('RISC-V', () {
      expect(
          cpuInfoReportsAesGcmHardware(
              'CPUINFO: OPENSSL_riscvcap=RV64GC_ZBA_ZBB_ZBS'),
          isFalse);
    });

    test('the capability field not at the start', () {
      expect(cpuInfoReportsAesGcmHardware(' CPUINFO: OPENSSL_armcap=0x987d'),
          isFalse);
    });
  });
}
