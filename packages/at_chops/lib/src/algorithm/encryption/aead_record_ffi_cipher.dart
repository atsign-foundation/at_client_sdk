import 'dart:ffi';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:at_chops/src/algorithm/encryption/aead_record_checks.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher.dart';
import 'package:at_chops/src/algorithm/ffi/openssl_ffi_bindings.dart';
import 'package:at_chops/src/algorithm/ffi/secret_buffer.dart';
import 'package:at_chops/src/algorithm/spec/output_length.dart';
import 'package:at_commons/at_commons.dart';
import 'package:ffi/ffi.dart';

/// An [AeadRecordCipher] backed by OpenSSL 3 via Dart FFI, keeping one
/// `EVP_CIPHER_CTX` to encrypt and one to decrypt so each record sets only its
/// nonce.
///
/// The caller **must** call [dispose], on error paths too; a [Finalizer] is a
/// backstop for a dropped instance, not a mechanism. Not safe to share
/// between isolates.
final class AeadRecordFfiCipher extends AeadRecordCipher {
  @override
  final AeadAlgorithm algorithm;

  final _NativeState _state;
  final EvpEncryptInitExDart _encryptInit;
  final EvpDecryptInitExDart _decryptInit;
  final EvpEncryptUpdateDart _encryptUpdate;
  final EvpDecryptUpdateDart _decryptUpdate;
  final EvpEncryptFinalExDart _encryptFinal;
  final EvpDecryptFinalExDart _decryptFinal;
  final EvpCipherCtxCtrlDart _ctrl;

  static final Finalizer<_NativeState> _finalizer =
      Finalizer<_NativeState>((_NativeState state) => state.release());

  /// Creates a cipher for [algorithm] over the 32-byte [key], using [lib].
  ///
  /// Throws [ArgumentError] for a key of any other length, before any native
  /// call.
  factory AeadRecordFfiCipher.fromLib(
      DynamicLibrary lib, AeadAlgorithm algorithm, Uint8List key) {
    checkAeadRecordKey(key);
    final Pointer<EVP_CIPHER> Function() cipherFor = switch (algorithm) {
      AeadAlgorithm.aes256Gcm =>
        lib.lookupFunction<EvpAes256GcmNative, EvpAes256GcmDart>(
            'EVP_aes_256_gcm'),
      AeadAlgorithm.chacha20Poly1305 =>
        lib.lookupFunction<EvpChacha20Poly1305Native, EvpChacha20Poly1305Dart>(
            'EVP_chacha20_poly1305'),
    };
    final ctxNew =
        lib.lookupFunction<EvpCipherCtxNewNative, EvpCipherCtxNewDart>(
            'EVP_CIPHER_CTX_new');
    final ctxFree =
        lib.lookupFunction<EvpCipherCtxFreeNative, EvpCipherCtxFreeDart>(
            'EVP_CIPHER_CTX_free');
    final encryptInit =
        lib.lookupFunction<EvpEncryptInitExNative, EvpEncryptInitExDart>(
            'EVP_EncryptInit_ex',
            isLeaf: true);
    final decryptInit =
        lib.lookupFunction<EvpDecryptInitExNative, EvpDecryptInitExDart>(
            'EVP_DecryptInit_ex',
            isLeaf: true);
    final encryptUpdate =
        lib.lookupFunction<EvpEncryptUpdateNative, EvpEncryptUpdateDart>(
            'EVP_EncryptUpdate',
            isLeaf: true);
    final decryptUpdate =
        lib.lookupFunction<EvpDecryptUpdateNative, EvpDecryptUpdateDart>(
            'EVP_DecryptUpdate',
            isLeaf: true);
    final encryptFinal =
        lib.lookupFunction<EvpEncryptFinalExNative, EvpEncryptFinalExDart>(
            'EVP_EncryptFinal_ex',
            isLeaf: true);
    final decryptFinal =
        lib.lookupFunction<EvpDecryptFinalExNative, EvpDecryptFinalExDart>(
            'EVP_DecryptFinal_ex',
            isLeaf: true);
    final ctrl =
        lib.lookupFunction<EvpCipherCtxCtrlNative, EvpCipherCtxCtrlDart>(
            'EVP_CIPHER_CTX_ctrl',
            isLeaf: true);

    final _NativeState state = _NativeState(ctxFree);
    try {
      state.encryptCtx = ctxNew();
      state.decryptCtx = ctxNew();
      if (state.encryptCtx == nullptr || state.decryptCtx == nullptr) {
        throw StateError('EVP_CIPHER_CTX_new failed');
      }
      final Pointer<Uint8> keyPtr = allocSecret(key.length);
      try {
        keyPtr.asTypedList(key.length).setAll(0, key);
        final Pointer<EVP_CIPHER> cipher = cipherFor();
        if (encryptInit(state.encryptCtx, cipher, nullptr, keyPtr, nullptr) <=
                0 ||
            decryptInit(state.decryptCtx, cipher, nullptr, keyPtr, nullptr) <=
                0) {
          throw AtEncryptionException(
              'EVP_CipherInit_ex (${algorithm.name}) failed');
        }
      } finally {
        freeSecret(keyPtr, key.length);
      }
    } catch (_) {
      state.release();
      rethrow;
    }

    return AeadRecordFfiCipher._(algorithm, state, encryptInit, decryptInit,
        encryptUpdate, decryptUpdate, encryptFinal, decryptFinal, ctrl);
  }

  AeadRecordFfiCipher._(
      this.algorithm,
      this._state,
      this._encryptInit,
      this._decryptInit,
      this._encryptUpdate,
      this._decryptUpdate,
      this._encryptFinal,
      this._decryptFinal,
      this._ctrl) {
    _finalizer.attach(this, _state, detach: this);
  }

  @override
  Uint8List seal(Uint8List plaintext,
      {required Uint8List nonce, Uint8List? aad}) {
    _checkLive('seal');
    checkAeadRecordNonce(nonce);
    checkInlLength(plaintext.length, 'plaintext', 'EVP_EncryptUpdate',
        AtEncryptionException.new);
    final int aadLength = aad?.length ?? 0;
    checkInlLength(
        aadLength, 'aad', 'EVP_EncryptUpdate', AtEncryptionException.new);
    final int length = plaintext.length;

    _state.ensureCapacity(max(length + AeadRecordCipher.tagLength, aadLength));
    final Pointer<EVP_CIPHER_CTX> ctx = _state.encryptCtx;
    _state.nonceBuf.asTypedList(AeadRecordCipher.nonceLength).setAll(0, nonce);
    if (_encryptInit(ctx, nullptr, nullptr, nullptr, _state.nonceBuf) <= 0) {
      throw AtEncryptionException('${algorithm.name} (FFI) nonce init failed');
    }
    if (aadLength > 0) {
      _state.inBuf.asTypedList(aadLength).setAll(0, aad!);
      if (_encryptUpdate(
              ctx, nullptr, _state.outLen, _state.inBuf, aadLength) <=
          0) {
        throw AtEncryptionException('${algorithm.name} (FFI) aad failed');
      }
    }
    if (length > 0) {
      _state.inBuf.asTypedList(length).setAll(0, plaintext);
      if (_encryptUpdate(
              ctx, _state.outBuf, _state.outLen, _state.inBuf, length) <=
          0) {
        throw AtEncryptionException('${algorithm.name} (FFI) encrypt failed');
      }
      checkOutputLength(_state.outLen.value, length,
          operation: 'EVP_EncryptUpdate', label: 'ciphertext');
    }
    if (_encryptFinal(ctx, _state.outBuf + length, _state.outLen) <= 0) {
      throw AtEncryptionException('${algorithm.name} (FFI) final failed');
    }
    checkOutputLength(_state.outLen.value, 0,
        operation: 'EVP_EncryptFinal_ex', label: 'trailer');
    if (_ctrl(ctx, evpCtrlGcmGetTag, AeadRecordCipher.tagLength,
            (_state.outBuf + length).cast()) <=
        0) {
      throw AtEncryptionException('${algorithm.name} (FFI) get tag failed');
    }
    return Uint8List.fromList(
        _state.outBuf.asTypedList(length + AeadRecordCipher.tagLength));
  }

  @override
  Uint8List open(Uint8List sealed, {required Uint8List nonce, Uint8List? aad}) {
    _checkLive('open');
    checkAeadRecordNonce(nonce);
    checkAeadRecordSealed(sealed, algorithm);
    checkInlLength(sealed.length, 'sealed', 'EVP_DecryptUpdate',
        AtDecryptionException.new);
    final int aadLength = aad?.length ?? 0;
    checkInlLength(
        aadLength, 'aad', 'EVP_DecryptUpdate', AtDecryptionException.new);
    final int length = sealed.length - AeadRecordCipher.tagLength;

    _state.ensureCapacity(max(sealed.length, aadLength));
    final Pointer<EVP_CIPHER_CTX> ctx = _state.decryptCtx;
    _state.nonceBuf.asTypedList(AeadRecordCipher.nonceLength).setAll(0, nonce);
    if (_decryptInit(ctx, nullptr, nullptr, nullptr, _state.nonceBuf) <= 0) {
      throw AtDecryptionException('${algorithm.name} (FFI) nonce init failed');
    }
    if (aadLength > 0) {
      _state.inBuf.asTypedList(aadLength).setAll(0, aad!);
      if (_decryptUpdate(
              ctx, nullptr, _state.outLen, _state.inBuf, aadLength) <=
          0) {
        throw AtDecryptionException('${algorithm.name} (FFI) aad failed');
      }
    }
    _state.inBuf.asTypedList(sealed.length).setAll(0, sealed);
    if (_ctrl(ctx, evpCtrlGcmSetTag, AeadRecordCipher.tagLength,
            (_state.inBuf + length).cast()) <=
        0) {
      throw AtDecryptionException('${algorithm.name} (FFI) set tag failed');
    }
    try {
      if (length > 0) {
        if (_decryptUpdate(
                ctx, _state.outBuf, _state.outLen, _state.inBuf, length) <=
            0) {
          throw AtDecryptionException('${algorithm.name} (FFI) decrypt failed');
        }
        checkOutputLength(_state.outLen.value, length,
            operation: 'EVP_DecryptUpdate', label: 'plaintext');
      }
      if (_decryptFinal(ctx, _state.outBuf + length, _state.outLen) <= 0) {
        throw AtDecryptionException(aeadRecordAuthFailed(algorithm));
      }
    } catch (_) {
      _state.outBuf.asTypedList(length).fillRange(0, length, 0);
      rethrow;
    }
    return Uint8List.fromList(_state.outBuf.asTypedList(length));
  }

  /// Releases both contexts and every scratch buffer. Safe to call
  /// repeatedly.
  @override
  void dispose() {
    if (_state.released) return;
    _finalizer.detach(this);
    _state.release();
  }

  void _checkLive(String operation) {
    if (_state.released) {
      throw StateError('AeadRecordFfiCipher.$operation called after dispose');
    }
  }
}

/// Every native allocation one [AeadRecordFfiCipher] owns, released once by
/// [dispose] or the finalizer.
final class _NativeState {
  final EvpCipherCtxFreeDart _ctxFree;
  Pointer<EVP_CIPHER_CTX> encryptCtx = nullptr;
  Pointer<EVP_CIPHER_CTX> decryptCtx = nullptr;
  final Pointer<Int32> outLen = calloc<Int32>();
  final Pointer<Uint8> nonceBuf = calloc<Uint8>(AeadRecordCipher.nonceLength);
  Pointer<Uint8> inBuf = nullptr;
  Pointer<Uint8> outBuf = nullptr;
  int _bufLen = 0;
  bool released = false;

  _NativeState(this._ctxFree);

  void ensureCapacity(int length) {
    if (length <= _bufLen) return;
    final int newLen = max(length, _bufLen * 2);
    _freeBuffers();
    final Pointer<Uint8> newIn = allocSecret(newLen);
    try {
      outBuf = allocSecret(newLen);
    } catch (_) {
      freeSecret(newIn, newLen);
      rethrow;
    }
    inBuf = newIn;
    _bufLen = newLen;
  }

  void release() {
    if (released) return;
    released = true;
    if (encryptCtx != nullptr) _ctxFree(encryptCtx);
    if (decryptCtx != nullptr) _ctxFree(decryptCtx);
    encryptCtx = nullptr;
    decryptCtx = nullptr;
    _freeBuffers();
    calloc.free(outLen);
    calloc.free(nonceBuf);
  }

  void _freeBuffers() {
    if (_bufLen == 0) return;
    freeSecret(inBuf, _bufLen);
    freeSecret(outBuf, _bufLen);
    inBuf = nullptr;
    outBuf = nullptr;
    _bufLen = 0;
  }
}
