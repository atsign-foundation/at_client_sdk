import 'package:at_chops/src/algorithm/encryption/aead_algorithm.dart';

final RegExp _cpuCapField =
    RegExp(r'^CPUINFO: OPENSSL_(armcap|ia32cap)=0x([0-9a-fA-F]+)');

const int _armv8Aes = 1 << 2;
const int _armv8Pmull = 1 << 5;
const int _cpuid1EcxAesNi = 1 << 25;
const int _cpuid1EcxPclmulqdq = 1 << 1;

/// Whether [cpuInfo], libcrypto's `OpenSSL_version(OPENSSL_CPU_INFO)` string,
/// reports both AES and carry-less multiply instructions.
///
/// Reads only the first capability field; anything it does not recognise is
/// `false`.
bool cpuInfoReportsAesGcmHardware(String cpuInfo) {
  final RegExpMatch? match = _cpuCapField.firstMatch(cpuInfo);
  if (match == null) return false;
  final String hex = match[2]!;
  if (match[1] == 'armcap') {
    final int? armcap = int.tryParse(hex, radix: 16);
    return armcap != null &&
        armcap & _armv8Aes != 0 &&
        armcap & _armv8Pmull != 0;
  }
  final String padded = hex.padLeft(16, '0');
  if (padded.length > 16) return false;
  final int ecx = int.parse(padded.substring(0, 8), radix: 16);
  return ecx & _cpuid1EcxAesNi != 0 && ecx & _cpuid1EcxPclmulqdq != 0;
}

/// Every [AeadAlgorithm] once, fastest first, for a host where OpenSSL serves
/// AES-256-GCM when [aesGcmOverOpenSsl], ChaCha20-Poly1305 when
/// [chacha20Poly1305OverOpenSsl], and the CPU has AES and carry-less multiply
/// instructions when [aesGcmHardware].
List<AeadAlgorithm> aeadAlgorithmsFastestFirstFor(
    {required bool aesGcmOverOpenSsl,
    required bool chacha20Poly1305OverOpenSsl,
    required bool aesGcmHardware}) {
  if (aesGcmOverOpenSsl && aesGcmHardware) return _aesFirst;
  if (chacha20Poly1305OverOpenSsl) return _chachaFirst;
  if (aesGcmOverOpenSsl) return _aesFirst;
  return _chachaFirst;
}

final List<AeadAlgorithm> _aesFirst = List<AeadAlgorithm>.unmodifiable(
    <AeadAlgorithm>[AeadAlgorithm.aes256Gcm, AeadAlgorithm.chacha20Poly1305]);

final List<AeadAlgorithm> _chachaFirst = List<AeadAlgorithm>.unmodifiable(
    <AeadAlgorithm>[AeadAlgorithm.chacha20Poly1305, AeadAlgorithm.aes256Gcm]);
