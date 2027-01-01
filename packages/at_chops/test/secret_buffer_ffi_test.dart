@Tags(['ffi'])
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:at_chops/at_chops_ffi.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_ffi_cipher.dart';
import 'package:at_chops/src/algorithm/ffi/secret_buffer.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

import 'recording_allocator.dart';

void main() {
  final DynamicLibrary? lib = tryLoadLibCrypto();
  late RecordingAllocator recorder;

  setUp(() {
    recorder = RecordingAllocator();
    secretBufferAllocator = recorder;
  });

  tearDown(() {
    secretBufferAllocator = calloc;
  });

  /// Runs [op] and returns the sizes of the secret buffers it freed, after
  /// checking that each was cleared and none was left allocated.
  Future<List<int>> freedDuring(Future<void> Function() op) async {
    recorder.freed.clear();
    await op();
    expect(recorder.liveCount, 0, reason: 'a secret buffer was not freed');
    for (final f in recorder.freed) {
      expect(f.cleared, isTrue,
          reason: 'a ${f.length}-byte secret buffer was freed uncleared');
    }
    return recorder.freed.map((f) => f.length).toList();
  }

  test('the recording allocator sees a buffer freed without clearing', () {
    final Pointer<Uint8> buf = allocSecret(4);
    buf.asTypedList(4).setAll(0, [1, 2, 3, 4]);
    secretBufferAllocator.free(buf);
    expect(recorder.freed.single.cleared, isFalse);
  });

  test('freeSecret clears the buffer before freeing it', () {
    final Pointer<Uint8> buf = allocSecret(4);
    buf.asTypedList(4).setAll(0, [1, 2, 3, 4]);
    freeSecret(buf, 4);
    expect(recorder.freed.single, (length: 4, cleared: true));
  });

  group('AEAD record FFI', () {
    setUp(() {
      if (lib == null) fail('libcrypto not available on this host');
    });

    final Uint8List key =
        Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
    final Uint8List nonce = Uint8List(12);

    Uint8List filled(int length) =>
        Uint8List(length)..fillRange(0, length, 0x5a);

    for (final AeadAlgorithm a in AeadAlgorithm.values) {
      test('${a.name}: the key and scratch buffers are cleared', () async {
        late AeadRecordFfiCipher c;
        expect(
            await freedDuring(
                () async => c = AeadRecordFfiCipher.fromLib(lib!, a, key)),
            [32]);
        // The second seal outgrows the first pair of scratch buffers.
        expect(
            await freedDuring(() async {
              final Uint8List sealed = c.seal(filled(100), nonce: nonce);
              c.open(sealed, nonce: nonce);
              c.seal(filled(1400), nonce: nonce);
              c.dispose();
            }),
            [116, 116, 1416, 1416]);
      });

      test('${a.name}: a scratch buffer that cannot be allocated leaks nothing',
          () async {
        final AeadRecordFfiCipher c =
            AeadRecordFfiCipher.fromLib(lib!, a, key);
        addTearDown(c.dispose);
        recorder.allocationsBeforeFailure = 1;
        expect(
            await freedDuring(() async => expect(
                () => c.seal(filled(100), nonce: nonce), throwsStateError)),
            [116]);
        recorder.allocationsBeforeFailure = null;
        final Uint8List sealed = c.seal(filled(100), nonce: nonce);
        expect(c.open(sealed, nonce: nonce), filled(100));
      });

      test('${a.name}: a failed open leaves no plaintext in native scratch', () {
        final AeadRecordFfiCipher c =
            AeadRecordFfiCipher.fromLib(lib!, a, key);
        addTearDown(c.dispose);
        final Uint8List plain = filled(1400);
        final Uint8List sealed = c.seal(plain, nonce: nonce);
        final Uint8List tampered = Uint8List.fromList(sealed)..[0] ^= 1;
        // All but the byte the tampering changes.
        bool holdsPlaintext() => recorder.live.any((Uint8List b) =>
            b.length >= 1400 &&
            b.sublist(1, 1400).every((int x) => x == 0x5a));

        expect(() => c.open(tampered, nonce: nonce), throwsException);
        expect(holdsPlaintext(), isFalse,
            reason: 'unverified plaintext left in a native buffer');

        expect(c.open(sealed, nonce: nonce), plain);
        expect(holdsPlaintext(), isTrue,
            reason: 'positive control: open writes plaintext there');
      });
    }
  });

  group('X25519 FFI', () {
    setUp(() {
      if (lib == null) fail('libcrypto not available on this host');
    });

    test('key generation, dh and publicKeyFromPrivate clear their buffers',
        () async {
      final algo = X25519FfiAlgo.fromLib(lib!);
      late ({Uint8List publicKey, Uint8List privateKey}) a, b;

      expect(await freedDuring(() async => a = await algo.generateKeyPair()),
          [32]);
      b = await algo.generateKeyPair();

      late Uint8List ab, ba;
      // Private key copy in, shared secret out.
      expect(
          await freedDuring(
              () async => ab = await algo.dh(a.privateKey, b.publicKey)),
          [32, 32]);
      ba = await algo.dh(b.privateKey, a.publicKey);
      expect(ab, ba);

      late Uint8List pk;
      expect(
          await freedDuring(
              () async => pk = algo.publicKeyFromPrivate(a.privateKey)),
          [32]);
      expect(pk, a.publicKey);
    });
  });

  group('ML-DSA-65 FFI', () {
    setUp(() {
      if (lib == null) fail('libcrypto not available on this host');
      if (!libCryptoSupportsMlDsa65(lib)) {
        fail('libcrypto does not support ML-DSA-65 (requires OpenSSL >= 3.5)');
      }
    });

    test('key generation, keyPairFromSeed and signing clear their buffers',
        () async {
      final algo = MlDsa65FfiAlgo.fromLib(lib!);

      expect(await freedDuring(() => algo.generateKeyPair()), [4032]);

      late ({Uint8List publicKey, Uint8List secretKey}) kp;
      expect(
          await freedDuring(
              () async => kp = await algo.keyPairFromSeed(algo.newSeed())),
          [4032, 32]);

      final Uint8List message = Uint8List.fromList('hello'.codeUnits);
      late Uint8List sig;
      expect(
          await freedDuring(() async =>
              sig = await algo.signBytes(message, secretKey: kp.secretKey)),
          [4032]);
      expect(
          await algo.verifyBytes(message,
              signature: sig, publicKey: kp.publicKey),
          isTrue);
    });

    test('a secret key OpenSSL refuses is still cleared', () async {
      final algo = MlDsa65FfiAlgo.fromLib(lib!);
      // Out-of-range s1/s2 coefficients: OpenSSL will not load this key.
      final Uint8List refused = Uint8List(4032)..fillRange(0, 4032, 0xff);
      expect(
          await freedDuring(() => expectLater(
              algo.signBytes(Uint8List.fromList('hello'.codeUnits),
                  secretKey: refused),
              throwsStateError)),
          [4032]);
    });
  });

  group('ML-KEM-768 FFI', () {
    setUp(() {
      if (lib == null) fail('libcrypto not available on this host');
      if (!libCryptoSupportsMlKem768(lib)) {
        fail('libcrypto does not support ML-KEM-768 (requires OpenSSL >= 3.5.1)');
      }
    });

    test('keyPairFromSeed, encapsulate and decapsulate clear their buffers',
        () async {
      final algo = MlKem768FfiAlgo.fromLib(lib!);

      late ({Uint8List publicKey, Uint8List secretKey}) kp;
      expect(
          await freedDuring(
              () async => kp = await algo.keyPairFromSeed(algo.newSeed())),
          [64]);

      late ({Uint8List ciphertext, Uint8List sharedSecret}) enc;
      expect(
          await freedDuring(
              () async => enc = await algo.encapsulate(kp.publicKey)),
          [32]);

      late Uint8List ss;
      expect(
          await freedDuring(() async =>
              ss = await algo.decapsulate(kp.secretKey, enc.ciphertext)),
          [32]);
      expect(ss, enc.sharedSecret);
      algo.releaseKeyPair(kp);
    });
  });
}
