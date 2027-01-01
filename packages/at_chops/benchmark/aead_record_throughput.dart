/// Measures AEAD record throughput in MiB/s: seal and open, AES-256-GCM and
/// ChaCha20-Poly1305, OpenSSL and pure Dart, through the public sealer and
/// opener (L2) and through the internal record cipher beneath them (L1), at
/// the record sizes a tunnel sends. L2 rows that change key more often than
/// every 65536 records show what one key change costs.
///
/// Every variant runs once as a warm-up, then [rounds] interleaved rounds;
/// each row prints the median and the spread. Compile it AOT and run it:
///
/// ```
/// dart compile exe benchmark/aead_record_throughput.dart -o aead-bench
/// ./aead-bench [ffiBytes] [dartBytes] [rounds]
/// ```
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_chops/at_chops_ffi.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_checks.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_dart_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_ffi_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_sealer.dart';
import 'package:ffi/ffi.dart';

const List<int> recordSizes = <int>[1400, 4096, 16384];

/// Distinct records pre-sealed for the open rows. Opening one record over
/// and over flatters pure-Dart AES-GCM, whose speed depends on the bytes
/// it hashes; the layer 2 rows open each batch with a fresh opener, since an
/// opener only takes records in order.
const int openBatch = 1024;

typedef _Run = int Function();

Future<void> main(List<String> args) async {
  final int ffiBytes = int.parse(args.isNotEmpty ? args[0] : '268435456');
  final int dartBytes = int.parse(args.length > 1 ? args[1] : '8388608');
  final int rounds = int.parse(args.length > 2 ? args[2] : '5');

  final StringBuffer loaded = StringBuffer();
  final DynamicLibrary? lib = tryLoadLibCrypto(loadedPath: loaded);
  if (lib == null) {
    stdout.writeln('libcrypto: NOT LOADED');
    exit(2);
  }
  final String version = lib
      .lookupFunction<Pointer<Utf8> Function(Int32),
          Pointer<Utf8> Function(int)>('OpenSSL_version')(0)
      .toDartString();
  stdout.writeln('libcrypto: $loaded | $version');
  stdout.writeln('dart: ${Platform.version}');
  stdout.writeln('host: ${Platform.operatingSystemVersion}, '
      '${Platform.numberOfProcessors} cores');
  stdout.writeln('ffiBytes=$ffiBytes dartBytes=$dartBytes rounds=$rounds');

  final Uint8List key =
      Uint8List.fromList(List<int>.generate(32, (int i) => i + 1));
  final Uint8List iv = Uint8List(12);
  final Uint8List aad = Uint8List.fromList(<int>[0x00, 0x2a]);

  final Uint8List sample =
      Uint8List.fromList(List<int>.generate(1400, (int i) => i & 0xff));
  final Uint8List nonce7 = Uint8List(12)..[11] = 7;
  for (final AeadAlgorithm a in AeadAlgorithm.values) {
    final AeadRecordFfiCipher f = AeadRecordFfiCipher.fromLib(lib, a, key);
    final AeadRecordDartCipher d = AeadRecordDartCipher(a, key);
    final Uint8List fs = f.seal(sample, nonce: nonce7);
    final Uint8List ds = d.seal(sample, nonce: nonce7);
    stdout.writeln('control ${a.name}: OpenSSL == pure Dart: '
        '${_hex(fs) == _hex(ds)}, tag ${_hex(fs.sublist(1400))}');
    f.dispose();
    d.dispose();
  }

  for (final int size in recordSizes) {
    final Uint8List plain = Uint8List.fromList(
        List<int>.generate(size, (int i) => (i * 31) & 0xff));
    final Map<String, _Run> variants = <String, _Run>{};
    final List<AeadRecordCipher> owned = <AeadRecordCipher>[];
    int sink = 0;

    for (final AeadAlgorithm a in AeadAlgorithm.values) {
      for (final bool ffi in <bool>[true, false]) {
        final int n = (ffi ? ffiBytes : dartBytes) ~/ size;
        final String tag = '${ffi ? 'ffi ' : 'dart'} ${a.name.padRight(16)}';
        AeadRecordCipher make(Uint8List k) {
          final AeadRecordCipher c = ffi
              ? AeadRecordFfiCipher.fromLib(lib, a, k)
              : AeadRecordDartCipher(a, k);
          owned.add(c);
          return c;
        }

        final AeadRecordCipher sealCipher = make(key);
        final AeadRecordCipher openCipher = make(key);
        final Uint8List nonce = Uint8List(12);
        final int batch = n < openBatch ? n : openBatch;
        final List<Uint8List> nonces = <Uint8List>[
          for (int i = 0; i < batch; i++)
            Uint8List(12)
              ..[10] = i >> 8
              ..[11] = i & 0xff
        ];
        final List<Uint8List> sealed = <Uint8List>[
          for (int i = 0; i < batch; i++)
            sealCipher.seal(plain, nonce: nonces[i], aad: aad)
        ];

        variants['$tag internal L1 seal'] = () {
          for (int i = 0; i < n; i++) {
            nonce[11] = i & 0xff;
            nonce[10] = (i >> 8) & 0xff;
            nonce[9] = (i >> 16) & 0xff;
            sink ^= sealCipher.seal(plain, nonce: nonce, aad: aad)[0];
          }
          return n;
        };
        variants['$tag internal L1 open'] = () {
          for (int i = 0; i < n; i++) {
            final int j = i % batch;
            sink ^= openCipher.open(sealed[j], nonce: nonces[j], aad: aad)[0];
          }
          return n;
        };

        for (final int every in <int>[AeadRecordSpec.recordsPerKey, 1024, 16]) {
          final AeadRecordSealer sealer = aeadRecordSealerWith(make,
              secret: key, iv: iv, recordsPerKey: every);
          variants['$tag L2 seal, key every $every'] = () {
            for (int i = 0; i < n; i++) {
              sink ^= sealer.seal(plain, aad: aad)[0];
            }
            return n;
          };
        }
        final AeadRecordSealer preSealer =
            aeadRecordSealerWith(make, secret: key, iv: iv);
        final List<Uint8List> records = <Uint8List>[
          for (int i = 0; i < batch; i++) preSealer.seal(plain, aad: aad)
        ];
        final AeadRecordCipher l2OpenCipher = make(aeadRecordKeyOf(key));
        variants['$tag L2 open, no key change'] = () {
          int done = 0;
          while (done < n) {
            final AeadRecordOpener opener = aeadRecordOpenerWith(
                (Uint8List _) => l2OpenCipher,
                secret: key,
                iv: iv);
            for (int i = 0; i < batch && done < n; i++, done++) {
              sink ^= opener.open(records[i], aad: aad)[0];
            }
          }
          return n;
        };

        final AeadRecordSealer preSealer16 =
            aeadRecordSealerWith(make, secret: key, iv: iv, recordsPerKey: 16);
        final List<Uint8List> records16 = <Uint8List>[
          for (int i = 0; i < batch; i++) preSealer16.seal(plain, aad: aad)
        ];
        variants['$tag L2 open, key every 16'] = () {
          int done = 0;
          while (done < n) {
            final AeadRecordOpener opener = aeadRecordOpenerWith(make,
                secret: key, iv: iv, recordsPerKey: 16);
            for (int i = 0; i < batch && done < n; i++, done++) {
              sink ^= opener.open(records16[i], aad: aad)[0];
            }
            opener.dispose();
          }
          return n;
        };
      }
    }

    final Map<String, List<double>> results = <String, List<double>>{
      for (final String k in variants.keys) k: <double>[]
    };
    for (int r = 0; r <= rounds; r++) {
      for (final MapEntry<String, _Run> e in variants.entries) {
        final Stopwatch sw = Stopwatch()..start();
        final int records = e.value();
        sw.stop();
        if (r > 0) {
          results[e.key]!
              .add(records * size / 1048576 / (sw.elapsedMicroseconds / 1e6));
        }
      }
    }
    for (final AeadRecordCipher c in owned) {
      c.dispose();
    }
    owned.clear();

    stdout.writeln('\nrecord $size bytes, aad 2 bytes: MiB/s of plaintext, '
        'median of $rounds interleaved rounds after 1 warm-up (min..max)');
    for (final MapEntry<String, List<double>> e in results.entries) {
      final List<double> s = <double>[...e.value]..sort();
      stdout.writeln('  ${e.key.padRight(52)} '
          '${s[s.length ~/ 2].toStringAsFixed(1).padLeft(8)} '
          '(${s.first.toStringAsFixed(1)}..${s.last.toStringAsFixed(1)})');
    }
    for (final AeadAlgorithm a in AeadAlgorithm.values) {
      for (final bool ffi in <bool>[true, false]) {
        _keyChangeCost(lib, a, ffi, plain, key);
      }
    }
    if (sink == -1) stdout.writeln(sink);
  }
}

/// Prints the parts of one key change, measured directly: deriving the next
/// secret and key, and a new cipher's first seal and dispose against a seal
/// on a kept cipher. Differencing throughput medians amplifies their noise
/// by the interval, so the rows above do not give this figure.
void _keyChangeCost(DynamicLibrary lib, AeadAlgorithm a, bool ffi,
    Uint8List plain, Uint8List secret) {
  const int reps = 2000;
  final Uint8List nonce = Uint8List(12);
  AeadRecordCipher make(Uint8List k) =>
      ffi ? AeadRecordFfiCipher.fromLib(lib, a, k) : AeadRecordDartCipher(a, k);
  final AeadRecordCipher kept = make(secret);
  int sink = 0;
  double perRep(void Function() body) {
    final Stopwatch sw = Stopwatch()..start();
    for (int i = 0; i < reps; i++) {
      body();
    }
    sw.stop();
    return sw.elapsedMicroseconds / reps;
  }

  late double derive, fresh, warm;
  for (int round = 0; round < 3; round++) {
    derive =
        perRep(() => sink ^= aeadRecordKeyOf(aeadRecordNextSecret(secret))[0]);
    fresh = perRep(() {
      final AeadRecordCipher c = make(secret);
      sink ^= c.seal(plain, nonce: nonce)[0];
      c.dispose();
    });
    warm = perRep(() => sink ^= kept.seal(plain, nonce: nonce)[0]);
  }
  kept.dispose();
  if (sink == -1) stdout.writeln(sink);
  stdout.writeln(
      '  key change, ${ffi ? 'ffi ' : 'dart'} ${a.name.padRight(16)}: '
      'derive ${derive.toStringAsFixed(1)} us + new cipher '
      '${(fresh - warm).toStringAsFixed(1)} us (its first seal and dispose, '
      'less a seal on a kept cipher)');
}

String _hex(List<int> b) =>
    b.map((int x) => x.toRadixString(16).padLeft(2, '0')).join();
