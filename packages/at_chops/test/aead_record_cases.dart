import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:at_chops/at_chops.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_checks.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_sealer.dart';
import 'package:at_commons/at_commons.dart';
import 'package:test/test.dart';

/// Builds a record cipher of one backend.
typedef MakeAeadRecordCipher = AeadRecordCipher Function(
    AeadAlgorithm algorithm, Uint8List key);

Uint8List hexBytes(String s) {
  final String t = s.replaceAll(RegExp(r'\s'), '');
  final Uint8List out = Uint8List(t.length ~/ 2);
  for (int i = 0; i < out.length; i++) {
    out[i] = int.parse(t.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String hexOf(List<int> b) =>
    b.map((int x) => x.toRadixString(16).padLeft(2, '0')).join();

final Random _random = Random(20261214);

Uint8List randomBytes(int n) =>
    Uint8List.fromList(List<int>.generate(n, (_) => _random.nextInt(256)));

/// A published vector: key, nonce, aad, plaintext, ciphertext and tag.
class AeadVector {
  final String name;
  final AeadAlgorithm algorithm;
  final Uint8List key, nonce, aad, plaintext, cipherText, tag;
  AeadVector(this.name, this.algorithm,
      {required String key,
      required String nonce,
      required String aad,
      required this.plaintext,
      required String cipherText,
      required String tag})
      : key = hexBytes(key),
        nonce = hexBytes(nonce),
        aad = hexBytes(aad),
        cipherText = hexBytes(cipherText),
        tag = hexBytes(tag);
}

/// McGrew and Viega, "The Galois/Counter Mode of Operation", Test Case 16
/// (AES-256, 96-bit IV, 20-byte aad, 60-byte plaintext).
final AeadVector gcmTestCase16 = AeadVector(
  'AES-256-GCM, McGrew-Viega Test Case 16',
  AeadAlgorithm.aes256Gcm,
  key: 'feffe9928665731c6d6a8f9467308308'
      'feffe9928665731c6d6a8f9467308308',
  nonce: 'cafebabefacedbaddecaf888',
  aad: 'feedfacedeadbeeffeedfacedeadbeefabaddad2',
  plaintext: hexBytes('d9313225f88406e5a55909c5aff5269a'
      '86a7a9531534f7da2e4c303d8a318a72'
      '1c3c0c95956809532fcf0e2449a6b525'
      'b16aedf5aa0de657ba637b39'),
  cipherText: '522dc1f099567d07f47f37a32a84427d'
      '643a8cdcbfe5c0c97598a2bd2555d1aa'
      '8cb08e48590dbb3da7b08b1056828838'
      'c5f61e6393ba7a0abcc9f662',
  tag: '76fc6ece0f4e1768cddf8853bb2d551b',
);

/// RFC 8439 section 2.8.2, the AEAD_CHACHA20_POLY1305 example.
final AeadVector rfc8439Section282 = AeadVector(
  'ChaCha20-Poly1305, RFC 8439 section 2.8.2',
  AeadAlgorithm.chacha20Poly1305,
  key: '808182838485868788898a8b8c8d8e8f'
      '909192939495969798999a9b9c9d9e9f',
  nonce: '070000004041424344454647',
  aad: '50515253c0c1c2c3c4c5c6c7',
  plaintext: Uint8List.fromList(utf8.encode(
      "Ladies and Gentlemen of the class of '99: If I could offer you only "
      'one tip for the future, sunscreen would be it.')),
  cipherText: 'd31a8d34648e60db7b86afbc53ef7ec2'
      'a4aded51296e08fea9e2b5a736ee62d6'
      '3dbea45e8ca9671282fafb69da92728b'
      '1a71de0a9e060b2905d6a5b67ecd3b36'
      '92ddbd7f2d778b8c9803aee328091b58'
      'fab324e4fad675945585808b4831d7bc'
      '3ff4def08e4b7a9de576d26586cec64b'
      '6116',
  tag: '1ae10b594f09e26a7e902ecbd0600691',
);

final List<AeadVector> publishedVectors = <AeadVector>[
  gcmTestCase16,
  rfc8439Section282,
];

/// Matches an [AtDecryptionException] from a failed tag check.
final Matcher throwsTagFailure = throwsA(isA<AtDecryptionException>()
    .having((e) => e.message, 'message', contains('authentication failed')));

/// Delegates to a real cipher and counts the calls that reach it.
class CountingCipher extends AeadRecordCipher {
  final AeadRecordCipher inner;
  int seals = 0;
  int opens = 0;
  int disposes = 0;

  /// While set, [seal] throws instead of reaching [inner].
  bool failSeals = false;
  CountingCipher(this.inner);

  @override
  AeadAlgorithm get algorithm => inner.algorithm;

  @override
  Uint8List seal(Uint8List plaintext,
      {required Uint8List nonce, Uint8List? aad}) {
    seals++;
    if (failSeals) throw StateError('seal failed');
    return inner.seal(plaintext, nonce: nonce, aad: aad);
  }

  @override
  Uint8List open(Uint8List sealed, {required Uint8List nonce, Uint8List? aad}) {
    opens++;
    return inner.open(sealed, nonce: nonce, aad: aad);
  }

  @override
  void dispose() {
    disposes++;
    inner.dispose();
  }
}

/// Uint8List for record number [n] as 64-bit big-endian.
Uint8List be64(int n) {
  final Uint8List out = Uint8List(8);
  final int high = n ~/ 0x100000000;
  final int low = n % 0x100000000;
  for (int i = 0; i < 4; i++) {
    out[i] = (high >> (24 - 8 * i)) & 0xff;
    out[4 + i] = (low >> (24 - 8 * i)) & 0xff;
  }
  return out;
}

/// A literal record: [frame] is the 2-byte plaintext length, which is the
/// record's associated data, then the record.
typedef WholeRecord = ({String nonce, String plaintext, String frame});

/// Records of one direction with secret 01..20 and iv
/// a1b2c3d4e5f60718293a4b5c, on both sides of two key changes. Every record not
/// listed carries the single plaintext byte 00.
const Map<AeadAlgorithm, Map<int, WholeRecord>> wholeRecords =
    <AeadAlgorithm, Map<int, WholeRecord>>{
  AeadAlgorithm.aes256Gcm: <int, WholeRecord>{
    65535: (
      nonce: 'a1b2c3d4e5f60718293ab4a3',
      plaintext: '68656c6c6f',
      frame: '0005f2e0ef523a9cb26cf514a5af4559b7b7c82cce3bd5'
    ),
    65536: (
      nonce: 'a1b2c3d4e5f60718293b4b5c',
      plaintext: '68656c6c6f',
      frame: '00055629b12217a8d9f302318ab0a666db4cbbb63e6bf8'
    ),
    65537: (
      nonce: 'a1b2c3d4e5f60718293b4b5d',
      plaintext: '68656c6c6f',
      frame: '0005454c429340f0a5908d2f1960dcc3781c577a5b40c5'
    ),
    131072: (
      nonce: 'a1b2c3d4e5f6071829384b5c',
      plaintext: '68656c6c6f',
      frame: '0005a3dd5700734eeec02c0059544d7a80c1541b5ef2c3'
    ),
    131073: (
      nonce: 'a1b2c3d4e5f6071829384b5d',
      plaintext: '',
      frame: '00000f44573a66451fb602cb08cf4e66b906'
    ),
  },
  AeadAlgorithm.chacha20Poly1305: <int, WholeRecord>{
    65535: (
      nonce: 'a1b2c3d4e5f60718293ab4a3',
      plaintext: '68656c6c6f',
      frame: '00051e979664af9aa73f8bf05aad3e5a08677e1d0b65d5'
    ),
    65536: (
      nonce: 'a1b2c3d4e5f60718293b4b5c',
      plaintext: '68656c6c6f',
      frame: '00053c2e08d17bc3b446f49d3d9184b8da1a414bf67160'
    ),
    65537: (
      nonce: 'a1b2c3d4e5f60718293b4b5d',
      plaintext: '68656c6c6f',
      frame: '0005efb9cb02658bcafcb3ef54abfedcf3298b30786306'
    ),
    131072: (
      nonce: 'a1b2c3d4e5f6071829384b5c',
      plaintext: '68656c6c6f',
      frame: '0005060000b5af132961c776123b05957e74856d070b6e'
    ),
    131073: (
      nonce: 'a1b2c3d4e5f6071829384b5d',
      plaintext: '',
      frame: '0000fdcc416084fc719bab176dcea85f255f'
    ),
  },
};

/// Checks a backend's sealer and opener against [wholeRecords].
void defineWholeRecordCases(
    String backend,
    AeadRecordSealer Function(AeadAlgorithm algorithm,
            {required Uint8List secret, required Uint8List iv})
        sealerOf,
    AeadRecordOpener Function(AeadAlgorithm algorithm,
            {required Uint8List secret, required Uint8List iv})
        openerOf) {
  for (final AeadAlgorithm algorithm in AeadAlgorithm.values) {
    test(
        '$backend ${algorithm.name}: whole records from record 0 are the '
        'literal ones', () {
      final Uint8List secret =
          Uint8List.fromList(List<int>.generate(32, (int i) => i + 1));
      final Uint8List iv = hexBytes('a1b2c3d4e5f60718293a4b5c');
      final AeadRecordSealer s = sealerOf(algorithm, secret: secret, iv: iv);
      final AeadRecordOpener o = openerOf(algorithm, secret: secret, iv: iv);
      addTearDown(s.dispose);
      addTearDown(o.dispose);
      final AeadRecordNonce nonce = AeadRecordNonce(iv);
      final Map<int, WholeRecord> listed = wholeRecords[algorithm]!;
      final Uint8List unlisted = Uint8List(1);
      for (int i = 0; i <= 131073; i++) {
        final WholeRecord? want = listed[i];
        final Uint8List plain =
            want == null ? unlisted : hexBytes(want.plaintext);
        final Uint8List aad =
            Uint8List.fromList(<int>[plain.length >> 8, plain.length & 0xff]);
        final Uint8List record = s.seal(plain, aad: aad);
        if (want == null) {
          if (o.open(record, aad: aad).single != 0) {
            fail('record $i opened wrongly');
          }
          continue;
        }
        expect(hexOf(nonce.at(i)), want.nonce, reason: 'record $i');
        expect(hexOf(<int>[...aad, ...record]), want.frame,
            reason: 'record $i');
        expect(hexOf(o.open(hexBytes(want.frame).sublist(2), aad: aad)),
            want.plaintext,
            reason: 'record $i');
      }
      expect(s.recordsSealed, 131074);
    });
  }
}

void _ignore(Object? message) {}

/// The cases every backend must pass, defined against [make].
void defineAeadRecordCipherCases(String backend, MakeAeadRecordCipher make) {
  final List<AeadRecordCipher> live = <AeadRecordCipher>[];
  AeadRecordCipher cipher(AeadAlgorithm a, Uint8List key) =>
      make(a, key)..also(live.add);
  tearDown(() {
    for (final AeadRecordCipher c in live) {
      c.dispose();
    }
    live.clear();
  });

  group('$backend: published vectors', () {
    for (final AeadVector v in publishedVectors) {
      test('${v.name}: seal gives the published ciphertext and tag', () {
        final Uint8List sealed = cipher(v.algorithm, v.key)
            .seal(v.plaintext, nonce: v.nonce, aad: v.aad);
        expect(
            hexOf(sealed.sublist(0, v.plaintext.length)), hexOf(v.cipherText));
        expect(hexOf(sealed.sublist(v.plaintext.length)), hexOf(v.tag));
        expect(sealed.length, v.cipherText.length + 16);
      });

      test('${v.name}: open of the published record gives the plaintext', () {
        final Uint8List record =
            Uint8List.fromList(<int>[...v.cipherText, ...v.tag]);
        expect(
            cipher(v.algorithm, v.key).open(record, nonce: v.nonce, aad: v.aad),
            v.plaintext);
      });
    }
  });

  for (final AeadAlgorithm algorithm in AeadAlgorithm.values) {
    final String a = algorithm.name;

    group('$backend $a: one-shot interop', () {
      Future<Uint8List> oneShotSeal(
          Uint8List key, Uint8List nonce, Uint8List aad, Uint8List plain) {
        return switch (algorithm) {
          AeadAlgorithm.aes256Gcm =>
            AesGcm256EncryptionAlgo(AESKey(base64Encode(key)))
                .encrypt(plain, iv: InitialisationVector(nonce), aad: aad),
          AeadAlgorithm.chacha20Poly1305 => const ChaCha20Poly1305Algo()
              .encrypt(plain, key: key, nonce: nonce, aad: aad),
        };
      }

      Future<Uint8List> oneShotOpen(
          Uint8List key, Uint8List nonce, Uint8List aad, Uint8List sealed) {
        return switch (algorithm) {
          AeadAlgorithm.aes256Gcm =>
            AesGcm256EncryptionAlgo(AESKey(base64Encode(key)))
                .decrypt(sealed, iv: InitialisationVector(nonce), aad: aad),
          AeadAlgorithm.chacha20Poly1305 => const ChaCha20Poly1305Algo()
              .decrypt(sealed, key: key, nonce: nonce, aad: aad),
        };
      }

      for (final int size in <int>[0, 1, 16, 17, 1400]) {
        test('$size bytes: one-shot record opens here, and the reverse',
            () async {
          final Uint8List key = randomBytes(32);
          final Uint8List nonce = randomBytes(12);
          final Uint8List aad = randomBytes(size % 7);
          final Uint8List plain = randomBytes(size);
          final AeadRecordCipher c = cipher(algorithm, key);

          final Uint8List fromOneShot =
              await oneShotSeal(key, nonce, aad, plain);
          final Uint8List fromRecord = c.seal(plain, nonce: nonce, aad: aad);
          expect(hexOf(fromRecord), hexOf(fromOneShot));
          expect(c.open(fromOneShot, nonce: nonce, aad: aad), plain);
          expect(await oneShotOpen(key, nonce, aad, fromRecord), plain);
        });
      }
    });

    group('$backend $a: tamper', () {
      late Uint8List key, nonce, aad, plain, sealed;
      late AeadRecordCipher c;
      setUp(() {
        key = randomBytes(32);
        nonce = randomBytes(12);
        aad = Uint8List.fromList(utf8.encode('record header'));
        plain = randomBytes(64);
        c = cipher(algorithm, key);
        sealed = c.seal(plain, nonce: nonce, aad: aad);
      });

      Uint8List flip(Uint8List b, int i) => Uint8List.fromList(b)..[i] ^= 0x01;

      test('A record that was changed is refused', () {
        final Uint8List iv = randomBytes(12);
        AeadRecordCipher maker(Uint8List k) => cipher(algorithm, k);
        final Uint8List record =
            aeadRecordSealerWith(maker, secret: key, iv: iv)
                .seal(plain, aad: aad);
        AeadRecordOpener opener() =>
            aeadRecordOpenerWith(maker, secret: key, iv: iv);
        final Map<String, (Uint8List, Uint8List?)> changed =
            <String, (Uint8List, Uint8List?)>{
          'one bit in the ciphertext': (flip(record, 5), aad),
          'one bit in the tag': (flip(record, record.length - 1), aad),
          'one bit in the aad': (record, flip(aad, 0)),
          'the aad left out': (record, null),
        };
        changed.forEach((String what, (Uint8List, Uint8List?) c) {
          expect(() => opener().open(c.$1, aad: c.$2), throwsTagFailure,
              reason: what);
        });
        expect(opener().open(record, aad: aad), plain,
            reason: 'positive control: the unchanged record opens');
      });

      test('one bit in the nonce', () {
        expect(() => c.open(sealed, nonce: flip(nonce, 11), aad: aad),
            throwsTagFailure);
        expect(c.open(sealed, nonce: nonce, aad: aad), plain);
      });

      test('one bit in a tag-only record', () {
        final Uint8List empty = c.seal(Uint8List(0), nonce: nonce, aad: aad);
        expect(() => c.open(flip(empty, 0), nonce: nonce, aad: aad),
            throwsTagFailure);
        expect(c.open(empty, nonce: nonce, aad: aad), isEmpty);
      });

      test('the wrong key', () {
        final AeadRecordCipher other = cipher(algorithm, randomBytes(32));
        expect(
            () => other.open(sealed, nonce: nonce, aad: aad), throwsTagFailure);
        expect(c.open(sealed, nonce: nonce, aad: aad), plain);
      });
    });

    group('$backend $a: sealer and opener', () {
      late Uint8List key, iv;
      late AeadRecordSealer sealer;
      late List<Uint8List> plains, records;
      setUp(() {
        key = randomBytes(32);
        iv = randomBytes(12);
        sealer = aeadRecordSealerWith((Uint8List k) => cipher(algorithm, k),
            secret: key, iv: iv);
        plains = <Uint8List>[for (int i = 0; i < 10; i++) randomBytes(i * 37)];
        records = <Uint8List>[for (final Uint8List p in plains) sealer.seal(p)];
      });

      AeadRecordOpener opener([AeadRecordCipher? c]) =>
          aeadRecordOpenerWith((Uint8List k) => c ?? cipher(algorithm, k),
              secret: key, iv: iv);

      test('Records open in the order they were sealed', () {
        final AeadRecordOpener o = opener();
        for (int i = 0; i < records.length; i++) {
          expect(o.open(records[i]), plains[i], reason: 'record $i');
        }
        expect(o.recordsOpened, 10);
        expect(sealer.recordsSealed, 10);
      });

      test('A record repeated, missing or out of order is refused', () {
        final AeadRecordOpener twice = opener();
        expect(twice.open(records[0]), plains[0]);
        expect(() => twice.open(records[0]), throwsTagFailure);
        expect(twice.recordsOpened, 1);

        final AeadRecordOpener missing = opener();
        expect(missing.open(records[0]), plains[0]);
        expect(() => missing.open(records[2]), throwsTagFailure);
        expect(missing.recordsOpened, 1);

        final AeadRecordOpener swapped = opener();
        expect(() => swapped.open(records[1]), throwsTagFailure,
            reason: 'the first two changed places');
        expect(swapped.recordsOpened, 0);
      });

      test('After one refused record, an opener opens nothing more', () {
        final CountingCipher counting =
            CountingCipher(cipher(algorithm, aeadRecordKeyOf(key)));
        final AeadRecordOpener o = opener(counting);
        expect(o.open(records[0]), plains[0]);
        final Uint8List tampered = Uint8List.fromList(records[1])..[0] ^= 1;
        expect(() => o.open(tampered), throwsTagFailure);
        expect(counting.opens, 2);
        expect(
            () => o.open(records[1]),
            throwsA(isA<StateError>()
                .having((e) => e.message, 'message', contains('poisoned'))));
        expect(counting.opens, 2);
        expect(o.recordsOpened, 1);
        expect(opener().open(records[0]), plains[0]);
      });

      test('an opener with another iv opens nothing', () {
        final AeadRecordOpener o = aeadRecordOpenerWith(
            (Uint8List k) => cipher(algorithm, k),
            secret: key,
            iv: randomBytes(12));
        expect(() => o.open(records[0]), throwsTagFailure);
      });
    });

    group('$backend $a: construction checks', () {
      test('secret, iv and recordsPerKey are checked before a cipher is made',
          () {
        int made = 0;
        AeadRecordCipher make(Uint8List k) {
          made++;
          return cipher(algorithm, k);
        }

        final Uint8List secret = randomBytes(32);
        expect(
            () => aeadRecordSealerWith(make, secret: secret, iv: Uint8List(11)),
            throwsArgumentError);
        expect(
            () => aeadRecordSealerWith(make,
                secret: Uint8List(31), iv: Uint8List(12)),
            throwsArgumentError);
        expect(
            () => aeadRecordOpenerWith(make,
                secret: secret, iv: Uint8List(12), recordsPerKey: 0),
            throwsArgumentError);
        expect(
            () => aeadRecordOpenerWith(make,
                secret: Uint8List(33), iv: Uint8List(12)),
            throwsArgumentError);
        expect(
            () => aeadRecordOpenerWith(make, secret: secret, iv: Uint8List(13)),
            throwsArgumentError);
        expect(made, 0);
        aeadRecordSealerWith(make, secret: secret, iv: Uint8List(12));
        expect(made, 1, reason: 'positive control: a valid sealer makes one');
      });
    });

    group('$backend $a: nonce construction', () {
      test('a zero iv gives 4 zero bytes then the record number', () {
        final Uint8List key = randomBytes(32);
        final AeadRecordCipher layer1 = cipher(algorithm, aeadRecordKeyOf(key));
        final AeadRecordSealer s = aeadRecordSealerWith(
            (Uint8List k) => cipher(algorithm, k),
            secret: key,
            iv: Uint8List(12));
        for (int n = 0; n < 300; n++) {
          final Uint8List plain = randomBytes(3);
          final Uint8List got = s.seal(plain);
          if (<int>[0, 1, 255, 256, 299].contains(n)) {
            final Uint8List nonce =
                Uint8List.fromList(<int>[0, 0, 0, 0, ...be64(n)]);
            expect(hexOf(got), hexOf(layer1.seal(plain, nonce: nonce)),
                reason: 'record $n');
          }
        }
      });

      test('a non-zero iv is XORed with the record number', () {
        final Uint8List key = randomBytes(32);
        final Uint8List iv = hexBytes('a1b2c3d4e5f60718293a4b5c');
        final AeadRecordCipher layer1 = cipher(algorithm, aeadRecordKeyOf(key));
        final AeadRecordSealer s = aeadRecordSealerWith(
            (Uint8List k) => cipher(algorithm, k),
            secret: key,
            iv: iv);
        final Map<int, String> handComputed = <int, String>{
          0: 'a1b2c3d4e5f60718293a4b5c',
          1: 'a1b2c3d4e5f60718293a4b5d',
          256: 'a1b2c3d4e5f60718293a4a5c',
          299: 'a1b2c3d4e5f60718293a4a77',
        };
        for (int n = 0; n < 300; n++) {
          final Uint8List plain = randomBytes(3);
          final Uint8List got = s.seal(plain);
          final String? nonceHex = handComputed[n];
          if (nonceHex != null) {
            expect(hexOf(got),
                hexOf(layer1.seal(plain, nonce: hexBytes(nonceHex))),
                reason: 'record $n');
          }
        }
      });
    });

    group('$backend $a: empty plaintext with aad', () {
      final Uint8List aad = Uint8List.fromList(<int>[0x00, 0x2a]);

      test('layer 1 seals 16 bytes, opens to none, refuses a changed aad', () {
        final AeadRecordCipher c = cipher(algorithm, randomBytes(32));
        final Uint8List nonce = randomBytes(12);
        final Uint8List sealed = c.seal(Uint8List(0), nonce: nonce, aad: aad);
        expect(sealed.length, 16);
        expect(c.open(sealed, nonce: nonce, aad: aad), isEmpty);
        expect(
            () => c.open(sealed,
                nonce: nonce, aad: Uint8List.fromList(<int>[0x00, 0x2b])),
            throwsTagFailure);
      });

      test('An empty record is a record', () {
        final Uint8List key = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        final AeadRecordSealer s = aeadRecordSealerWith(
            (Uint8List k) => cipher(algorithm, k),
            secret: key,
            iv: iv);
        final Uint8List r0 = s.seal(Uint8List(0), aad: aad);
        final Uint8List r1 = s.seal(Uint8List(0), aad: aad);
        expect(r0.length, 16);
        expect(s.recordsSealed, 2);
        final AeadRecordOpener o = aeadRecordOpenerWith(
            (Uint8List k) => cipher(algorithm, k),
            secret: key,
            iv: iv);
        expect(o.open(r0, aad: aad), isEmpty);
        expect(o.open(r1, aad: aad), isEmpty);
        expect(o.recordsOpened, 2);
        final AeadRecordOpener tampered = aeadRecordOpenerWith(
            (Uint8List k) => cipher(algorithm, k),
            secret: key,
            iv: iv);
        expect(
            () => tampered.open(r0, aad: Uint8List.fromList(<int>[0x01, 0x2a])),
            throwsTagFailure);
        final AeadRecordOpener bare = aeadRecordOpenerWith(
            (Uint8List k) => cipher(algorithm, k),
            secret: key,
            iv: iv);
        expect(() => bare.open(r0), throwsTagFailure,
            reason: 'the aad left out');
      });
    });

    group('$backend $a: cross-library vector (OpenSSL 3.6.3, mbedtls 3.6.8)',
        () {
      final Uint8List key =
          Uint8List.fromList(List<int>.generate(32, (int i) => i + 1));
      final Uint8List plain =
          Uint8List.fromList(List<int>.generate(1400, (int i) => i & 0xff));
      final String tag = switch (algorithm) {
        AeadAlgorithm.aes256Gcm => '23481e5a902eee0aa3901ec09de15575',
        AeadAlgorithm.chacha20Poly1305 => 'fdf1628d0edc8a522656f6b53fc35c0a',
      };
      final Uint8List nonce7 = Uint8List(12)..[11] = 7;

      test('layer 1 at nonce 00..07 gives the agreed tag and opens', () {
        final AeadRecordCipher c = cipher(algorithm, key);
        final Uint8List sealed = c.seal(plain, nonce: nonce7);
        expect(sealed.length, 1416);
        expect(hexOf(sealed.sublist(1400)), tag);
        expect(c.open(sealed, nonce: nonce7), plain);
      });

      test('layer 2 record 7 with a zero iv is layer 1 under key_0', () {
        final Uint8List expected =
            cipher(algorithm, aeadRecordKeyOf(key)).seal(plain, nonce: nonce7);
        final AeadRecordSealer s = aeadRecordSealerWith(
            (Uint8List k) => cipher(algorithm, k),
            secret: key,
            iv: Uint8List(12));
        for (int i = 0; i < 7; i++) {
          s.seal(randomBytes(5));
        }
        final Uint8List eighth = s.seal(plain);
        expect(hexOf(eighth), hexOf(expected));
        expect(hexOf(eighth.sublist(1400)), isNot(tag),
            reason: 'layer 2 never seals under the secret itself');
      });
    });

    group('$backend $a: sealer and opener ownership', () {
      test('A disposed sealer or opener does nothing more', () {
        final Uint8List key = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        final AeadRecordSealer s = aeadRecordSealerWith(
            (Uint8List k) => make(algorithm, k),
            secret: key,
            iv: iv);
        final AeadRecordOpener o = aeadRecordOpenerWith(
            (Uint8List k) => make(algorithm, k),
            secret: key,
            iv: iv);
        expect(o.open(s.seal(randomBytes(4))), hasLength(4));
        final List<Uint8List> held = <Uint8List>[
          aeadRecordHeldSecret(s),
          aeadRecordHeldSecret(o),
        ];
        for (final Uint8List h in held) {
          expect(hexOf(h), hexOf(key), reason: 'positive control');
        }
        s.dispose();
        o.dispose();
        for (final Uint8List h in held) {
          expect(h.every((int b) => b == 0), isTrue,
              reason: 'secret left after dispose');
        }
        expect(() => s.seal(randomBytes(4)), throwsStateError);
        expect(() => o.open(Uint8List(20)), throwsStateError);
        expect(s.recordsSealed, 1);
        s.dispose();
        o.dispose();
      });

      test('a sealer or opener cannot be sent to another isolate', () async {
        final Uint8List key = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        AeadRecordCipher maker(Uint8List k) => make(algorithm, k);
        final AeadRecordSealer s =
            aeadRecordSealerWith(maker, secret: key, iv: iv);
        final AeadRecordOpener o =
            aeadRecordOpenerWith(maker, secret: key, iv: iv);
        addTearDown(s.dispose);
        addTearDown(o.dispose);
        await Isolate.spawn<Object>(_ignore, key);
        for (final Object owner in <Object>[s, o]) {
          await expectLater(
              Isolate.spawn<Object>(_ignore, owner),
              throwsA(isA<ArgumentError>().having(
                  (e) => '${e.message}', 'message', contains('unsendable'))),
              reason: '${owner.runtimeType}');
        }
      });
    });

    group('$backend $a: key ratchet', () {
      AeadRecordSealer sealerOf(Uint8List secret, Uint8List iv, int n,
              {AeadRecordCipherMaker? maker}) =>
          aeadRecordSealerWith(maker ?? (Uint8List k) => make(algorithm, k),
              secret: secret, iv: iv, recordsPerKey: n);
      AeadRecordOpener openerOf(Uint8List secret, Uint8List iv, int n,
              {AeadRecordCipherMaker? maker}) =>
          aeadRecordOpenerWith(maker ?? (Uint8List k) => make(algorithm, k),
              secret: secret, iv: iv, recordsPerKey: n);
      Uint8List aadFor(Uint8List p) =>
          Uint8List.fromList(<int>[p.length >> 8, p.length & 0xff]);
      Uint8List layer1(
          Uint8List secret0, Uint8List iv, int n, int record, Uint8List plain) {
        Uint8List secret = secret0;
        for (int e = 0; e < record ~/ n; e++) {
          secret = aeadRecordNextSecret(secret);
        }
        final AeadRecordCipher c = cipher(algorithm, aeadRecordKeyOf(secret));
        return c.seal(plain,
            nonce: Uint8List.fromList(AeadRecordNonce(iv).at(record)),
            aad: aadFor(plain));
      }

      for (final int n in <int>[4, AeadRecordSpec.recordsPerKey]) {
        // At the spec's size, built as callers build them: no recordsPerKey.
        final bool specSize = n == AeadRecordSpec.recordsPerKey;
        test(
            specSize
                ? 'The key changes every 65,536 records, with nothing on the wire'
                : 'records N-1, N, N+1 and 2N cross the boundary, N = $n', () {
          final Uint8List secret = randomBytes(32);
          final Uint8List iv = randomBytes(12);
          AeadRecordCipher maker(Uint8List k) => make(algorithm, k);
          final AeadRecordSealer s = specSize
              ? aeadRecordSealerWith(maker, secret: secret, iv: iv)
              : sealerOf(secret, iv, n);
          final AeadRecordOpener o = specSize
              ? aeadRecordOpenerWith(maker, secret: secret, iv: iv)
              : openerOf(secret, iv, n);
          late List<Uint8List> held;
          addTearDown(s.dispose);
          addTearDown(o.dispose);
          final Uint8List small = Uint8List.fromList(<int>[7]);
          final Set<int> checkpoints = <int>{n - 1, n, n + 1, 2 * n};
          for (int i = 0; i <= 2 * n; i++) {
            final bool check = checkpoints.contains(i);
            final Uint8List p = check ? randomBytes(5) : small;
            if (i == n) {
              held = <Uint8List>[
                aeadRecordHeldSecret(s),
                aeadRecordHeldSecret(o),
              ];
              for (final Uint8List h in held) {
                expect(hexOf(h), hexOf(secret),
                    reason: 'secret_0 still held after $n records');
              }
            }
            final Uint8List r = s.seal(p, aad: aadFor(p));
            final Uint8List back = o.open(r, aad: aadFor(p));
            if (i == n) {
              for (final Uint8List h in held) {
                expect(h.every((int b) => b == 0), isTrue,
                    reason: 'secret_0 left after the key change');
              }
            }
            if (check) {
              expect(back, p, reason: 'record $i');
              expect(r.length, p.length + 16, reason: 'record $i on the wire');
              expect(hexOf(r), hexOf(layer1(secret, iv, n, i, p)),
                  reason: 'record $i under key_${i ~/ n}');
            } else if (back.length != 1 || back[0] != 7) {
              fail('record $i opened wrongly');
            }
          }
          expect(s.recordsSealed, 2 * n + 1);
          expect(o.recordsOpened, 2 * n + 1);
        });
      }

      test('record N under key_0 is refused; under key_1 it opens', () {
        const int n = 4;
        final Uint8List secret = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        final AeadRecordSealer s = sealerOf(secret, iv, n);
        final List<Uint8List> first = <Uint8List>[
          for (int i = 0; i < n; i++) s.seal(Uint8List.fromList(<int>[i]))
        ];
        final Uint8List p = randomBytes(5);
        final Uint8List nonceN = Uint8List.fromList(AeadRecordNonce(iv).at(n));
        final Uint8List underKey0 = cipher(algorithm, aeadRecordKeyOf(secret))
            .seal(p, nonce: nonceN, aad: aadFor(p));
        final Uint8List underKey1 =
            cipher(algorithm, aeadRecordKeyOf(aeadRecordNextSecret(secret)))
                .seal(p, nonce: nonceN, aad: aadFor(p));
        expect(hexOf(s.seal(p, aad: aadFor(p))), hexOf(underKey1));

        final AeadRecordOpener stale = openerOf(secret, iv, n);
        final AeadRecordOpener fresh = openerOf(secret, iv, n);
        for (final Uint8List r in first) {
          stale.open(r);
          fresh.open(r);
        }
        expect(() => stale.open(underKey0, aad: aadFor(p)), throwsTagFailure);
        expect(fresh.open(underKey1, aad: aadFor(p)), p);
      });

      test('sealer and opener agree after 3 epochs', () {
        const int n = 4;
        final Uint8List secret = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        final AeadRecordSealer s = sealerOf(secret, iv, n);
        final AeadRecordOpener o = openerOf(secret, iv, n);
        for (int i = 0; i < 4 * n; i++) {
          final Uint8List p = randomBytes(i + 1);
          final Uint8List r = s.seal(p, aad: aadFor(p));
          expect(hexOf(r), hexOf(layer1(secret, iv, n, i, p)),
              reason: 'record $i');
          expect(o.open(r, aad: aadFor(p)), p, reason: 'record $i');
        }
      });

      test('each epoch gets its derived key, then the key buffer is zeroed',
          () {
        const int n = 4;
        final Uint8List secret = randomBytes(32);
        final List<Uint8List> handed = <Uint8List>[];
        final List<String> seen = <String>[];
        final AeadRecordSealer s =
            sealerOf(secret, randomBytes(12), n, maker: (Uint8List k) {
          handed.add(k);
          seen.add(hexOf(k));
          return make(algorithm, k);
        });
        for (int i = 0; i <= 2 * n; i++) {
          s.seal(Uint8List(1));
        }
        final Uint8List s1 = aeadRecordNextSecret(secret);
        expect(seen, <String>[
          hexOf(aeadRecordKeyOf(secret)),
          hexOf(aeadRecordKeyOf(s1)),
          hexOf(aeadRecordKeyOf(aeadRecordNextSecret(s1))),
        ]);
        for (final Uint8List k in handed) {
          expect(k.every((int b) => b == 0), isTrue);
        }
        s.dispose();
      });

      test('the old secret is zeroed by a ratchet, the current one by dispose',
          () {
        const int n = 4;
        final Uint8List secret = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        for (final bool sealing in <bool>[true, false]) {
          final AeadRecordSealer s = sealerOf(secret, iv, n);
          final AeadRecordOpener o = openerOf(secret, iv, n);
          final Object owner = sealing ? s : o;
          final Uint8List held0 = aeadRecordHeldSecret(owner);
          expect(hexOf(held0), hexOf(secret), reason: 'a copy of secret_0');
          expect(identical(held0, secret), isFalse);
          for (int i = 0; i <= n; i++) {
            o.open(s.seal(Uint8List(1)));
          }
          final Uint8List held1 = aeadRecordHeldSecret(owner);
          expect(held0.every((int b) => b == 0), isTrue,
              reason: 'secret_0 left after the ratchet');
          expect(hexOf(held1), hexOf(aeadRecordNextSecret(secret)));
          s.dispose();
          o.dispose();
          expect(held1.every((int b) => b == 0), isTrue,
              reason: 'secret_1 left after dispose');
        }
        expect(secret.any((int b) => b != 0), isTrue,
            reason: "the caller's buffer is not touched");
      });

      test('a failed ratchet disposes the sealer and poisons the opener', () {
        const int n = 4;
        final Uint8List secret = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        int calls = 0;
        AeadRecordCipher failSecond(Uint8List k) {
          if (++calls == 2) throw StateError('no cipher');
          return make(algorithm, k);
        }

        final AeadRecordSealer s = sealerOf(secret, iv, n, maker: failSecond);
        final List<Uint8List> records = <Uint8List>[
          for (int i = 0; i < n; i++) s.seal(Uint8List(1))
        ];
        expect(
            () => s.seal(Uint8List(1)),
            throwsA(isA<StateError>()
                .having((e) => e.message, 'message', 'no cipher')));
        expect(s.recordsSealed, n);
        expect(
            () => s.seal(Uint8List(1)),
            throwsA(isA<StateError>().having(
                (e) => e.message, 'message', contains('after dispose'))));

        calls = 0;
        final AeadRecordOpener o = openerOf(secret, iv, n, maker: failSecond);
        for (final Uint8List r in records) {
          o.open(r);
        }
        final Uint8List next =
            sealerOf(secret, iv, n).afterRecords(n).seal(Uint8List(1));
        expect(
            () => o.open(next),
            throwsA(isA<StateError>()
                .having((e) => e.message, 'message', 'no cipher')));
        expect(
            () => o.open(next),
            throwsA(isA<StateError>()
                .having((e) => e.message, 'message', contains('poisoned'))));
      });

      test('the old cipher is disposed at a key change, the last by dispose',
          () {
        const int n = 4;
        final Uint8List secret = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        final List<CountingCipher> sealing = <CountingCipher>[];
        final List<CountingCipher> opening = <CountingCipher>[];
        AeadRecordCipherMaker countingInto(List<CountingCipher> made) =>
            (Uint8List k) {
              final CountingCipher c = CountingCipher(make(algorithm, k));
              made.add(c);
              return c;
            };
        List<int> disposes(List<CountingCipher> made) =>
            <int>[for (final CountingCipher c in made) c.disposes];
        final AeadRecordSealer s =
            sealerOf(secret, iv, n, maker: countingInto(sealing));
        final AeadRecordOpener o =
            openerOf(secret, iv, n, maker: countingInto(opening));

        for (int i = 0; i < n; i++) {
          o.open(s.seal(Uint8List(1)));
        }
        expect(disposes(sealing), <int>[0]);
        expect(disposes(opening), <int>[0]);
        o.open(s.seal(Uint8List(1)));
        expect(disposes(sealing), <int>[1, 0], reason: 'after a key change');
        expect(disposes(opening), <int>[1, 0], reason: 'after a key change');
        for (int i = 0; i < 2; i++) {
          s.dispose();
          o.dispose();
          expect(disposes(sealing), <int>[1, 1], reason: 'after dispose');
          expect(disposes(opening), <int>[1, 1], reason: 'after dispose');
        }
      });

      test('a seal which throws does not advance the record number', () {
        final Uint8List secret = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        final CountingCipher counting =
            CountingCipher(cipher(algorithm, aeadRecordKeyOf(secret)));
        final AeadRecordSealer s = sealerOf(
            secret, iv, AeadRecordSpec.recordsPerKey,
            maker: (Uint8List _) => counting);
        final Uint8List r0 = s.seal(Uint8List(1));
        counting.failSeals = true;
        expect(() => s.seal(Uint8List(2)), throwsStateError);
        expect(s.recordsSealed, 1);
        counting.failSeals = false;
        final Uint8List r1 = s.seal(Uint8List(3));
        expect(s.recordsSealed, 2);
        final AeadRecordOpener o =
            openerOf(secret, iv, AeadRecordSpec.recordsPerKey);
        expect(o.open(r0), Uint8List(1));
        expect(o.open(r1), Uint8List(3));
      });

      test('the record cap refuses a long plaintext and a long record', () {
        final Uint8List secret = randomBytes(32);
        final Uint8List iv = randomBytes(12);
        final CountingCipher counting =
            CountingCipher(cipher(algorithm, aeadRecordKeyOf(secret)));
        final AeadRecordSealer s = sealerOf(
            secret, iv, AeadRecordSpec.recordsPerKey,
            maker: (Uint8List _) => counting);
        const int max = AeadRecordSpec.maxRecordLength;
        expect(
            () => s.seal(Uint8List(max + 1)),
            throwsA(isA<ArgumentError>()
                .having((e) => e.message, 'message', contains('at most'))));
        expect(counting.seals, 0);
        expect(s.recordsSealed, 0);
        final Uint8List full = s.seal(Uint8List(max));
        expect(full.length, max + 16);

        final AeadRecordOpener o =
            openerOf(secret, iv, AeadRecordSpec.recordsPerKey);
        expect(o.open(full), hasLength(max));
        final AeadRecordOpener o2 =
            openerOf(secret, iv, AeadRecordSpec.recordsPerKey);
        expect(
            () => o2.open(Uint8List(max + 17)),
            throwsA(isA<AtDecryptionException>()
                .having((e) => e.message, 'message', contains('longer than'))));
        expect(() => o2.open(full), throwsStateError);
        expect(o2.recordsOpened, 0);
      });
    });

    group('$backend $a: dispose', () {
      test('seal and open throw StateError; dispose twice is harmless', () {
        final AeadRecordCipher c = make(algorithm, randomBytes(32));
        final Uint8List nonce = randomBytes(12);
        final Uint8List sealed = c.seal(randomBytes(8), nonce: nonce);
        c.dispose();
        expect(() => c.seal(randomBytes(8), nonce: nonce), throwsStateError);
        expect(() => c.open(sealed, nonce: nonce), throwsStateError);
        c.dispose();
      });
    });

    group('$backend $a: wrong lengths', () {
      for (final int n in <int>[0, 16, 31, 33]) {
        test('a $n-byte key is refused', () {
          expect(() => make(algorithm, Uint8List(n)), throwsArgumentError);
        });
      }

      test('a short or long nonce is refused, and the cipher still works', () {
        final AeadRecordCipher c = cipher(algorithm, randomBytes(32));
        final Uint8List plain = randomBytes(20);
        final Uint8List nonce = randomBytes(12);
        final Uint8List sealed = c.seal(plain, nonce: nonce);
        for (final int n in <int>[0, 8, 11, 13, 16]) {
          expect(() => c.seal(plain, nonce: Uint8List(n)), throwsArgumentError,
              reason: 'seal, $n-byte nonce');
          expect(() => c.open(sealed, nonce: Uint8List(n)), throwsArgumentError,
              reason: 'open, $n-byte nonce');
        }
        expect(c.open(sealed, nonce: nonce), plain);
        expect(hexOf(c.seal(plain, nonce: nonce)), hexOf(sealed));
      });

      test('a record shorter than the tag is refused', () {
        final AeadRecordCipher c = cipher(algorithm, randomBytes(32));
        for (final int n in <int>[0, 1, 15]) {
          expect(
              () => c.open(randomBytes(n), nonce: randomBytes(12)),
              throwsA(isA<AtDecryptionException>().having(
                  (e) => e.message, 'message', contains('shorter than'))));
        }
      });
    });
  }
}

extension _Also<T> on T {
  void also(void Function(T) f) => f(this);
}

extension _SealFirst on AeadRecordSealer {
  /// Seals [count] one-byte records and returns this sealer.
  AeadRecordSealer afterRecords(int count) {
    for (int i = 0; i < count; i++) {
      seal(Uint8List(1));
    }
    return this;
  }
}
