import 'dart:typed_data';

import 'package:at_chops/src/algorithm/encryption/aead_record_checks.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_dart_cipher.dart';
import 'package:at_chops/src/algorithm/encryption/aead_record_spec.dart';
import 'package:at_commons/at_commons.dart';
import 'package:meta/meta.dart';

/// Builds the cipher for one epoch's key.
typedef AeadRecordCipherMaker = AeadRecordCipher Function(Uint8List key);

/// Seals records in order from one secret, owning the nonce and the key
/// schedule, and produces `ciphertext || tag` with a 16-byte tag, as
/// [AeadRecordSpec] defines.
///
/// `secret` must be 32 uniformly random bytes, fresh for every connection and
/// every direction: never one secret for both directions, never reused after a
/// reconnect, never a password or a raw shared secret. **Use one sealer per
/// secret**, since two sealers from one secret repeat every key, and with the
/// same `iv` every nonce. `iv` is 12 bytes, need not be secret, and must be the
/// same at both ends.
///
/// A sealer belongs to the isolate that made it, and sending it to another
/// throws. `AtPqc.aeadRecordSealer` picks OpenSSL where it can; [dispose]
/// overwrites the held secret and releases the key.
@pragma('vm:isolate-unsendable')
final class AeadRecordSealer {
  final _KeySchedule _schedule;
  final AeadRecordNonce _nonce;
  int _records = 0;

  AeadRecordSealer._(this._schedule, this._nonce);

  /// Creates a pure-Dart sealer for [algorithm] from a copy of [secret] and
  /// [iv].
  ///
  /// [secret] must be 32 uniformly random bytes, fresh for every connection and
  /// every direction: never one secret for both directions, never reused after
  /// a reconnect, never a password or a raw shared secret. [iv] is 12 bytes,
  /// need not be secret, and must be the same at both ends.
  ///
  /// Throws [ArgumentError] for a [secret] or [iv] of any other length.
  factory AeadRecordSealer.pureDart(AeadAlgorithm algorithm,
          {required Uint8List secret, required Uint8List iv}) =>
      aeadRecordSealerWith(
          (Uint8List key) => AeadRecordDartCipher(algorithm, key),
          secret: secret,
          iv: iv);

  /// Records sealed so far; also the number of the next record.
  int get recordsSealed => _records;

  /// Seals [plaintext] as the next record and returns `ciphertext || tag`.
  ///
  /// Throws [ArgumentError], sealing nothing, for a plaintext over
  /// [AeadRecordSpec.maxRecordLength], and [StateError] after [dispose]. With
  /// OpenSSL it throws `AtEncryptionException` when encryption fails, or
  /// [StateError] when OpenSSL returns a wrong length. A key change that fails
  /// disposes this sealer and throws what building the next cipher threw: with
  /// OpenSSL, `AtEncryptionException` or [StateError].
  Uint8List seal(Uint8List plaintext, {Uint8List? aad}) {
    final AeadRecordCipher cipher = _prepare(plaintext);
    final Uint8List sealed =
        cipher.seal(plaintext, nonce: _nonce.at(_records), aad: aad);
    _records++;
    return sealed;
  }

  /// Overwrites the held secret and releases the key and any native resources.
  /// Safe to call repeatedly.
  void dispose() => _schedule.dispose();

  AeadRecordCipher _prepare(Uint8List plaintext) {
    _schedule.checkLive('AeadRecordSealer');
    if (plaintext.length > AeadRecordSpec.maxRecordLength) {
      throw ArgumentError.value(plaintext.length, 'plaintext',
          'must be at most ${AeadRecordSpec.maxRecordLength} bytes');
    }
    return _schedule.cipherFor(_records);
  }
}

/// Opens records in order from one secret, owning the nonce and the key
/// schedule as [AeadRecordSealer] does.
///
/// A record changed, repeated, skipped or out of order is refused. **Records
/// cut from the end cannot be noticed by the opener**, so the caller must send
/// an authenticated last record and treat an end without it as an attack.
/// After any failed [open], every later [open] throws [StateError] without
/// touching the key.
///
/// `secret` must be 32 uniformly random bytes, fresh for every connection and
/// every direction: never one secret for both directions, never reused after a
/// reconnect, never a password or a raw shared secret. `iv` is 12 bytes, need
/// not be secret, and must be the same at both ends.
///
/// An opener belongs to the isolate that made it, and sending it to another
/// throws. `AtPqc.aeadRecordOpener` picks OpenSSL where it can; [dispose]
/// overwrites the held secret and releases the key.
@pragma('vm:isolate-unsendable')
final class AeadRecordOpener {
  final _KeySchedule _schedule;
  final AeadRecordNonce _nonce;
  int _records = 0;
  bool _poisoned = false;

  AeadRecordOpener._(this._schedule, this._nonce);

  /// Creates a pure-Dart opener for [algorithm] from a copy of [secret] and
  /// [iv].
  ///
  /// [secret] must be 32 uniformly random bytes, fresh for every connection and
  /// every direction: never one secret for both directions, never reused after
  /// a reconnect, never a password or a raw shared secret. [iv] is 12 bytes,
  /// need not be secret, and must be the same at both ends.
  ///
  /// Throws [ArgumentError] for a [secret] or [iv] of any other length.
  factory AeadRecordOpener.pureDart(AeadAlgorithm algorithm,
          {required Uint8List secret, required Uint8List iv}) =>
      aeadRecordOpenerWith(
          (Uint8List key) => AeadRecordDartCipher(algorithm, key),
          secret: secret,
          iv: iv);

  /// Records opened so far; also the number of the next record.
  int get recordsOpened => _records;

  /// Opens [sealed] as the next record and returns its plaintext.
  ///
  /// Throws `AtDecryptionException` when the tag does not verify, when [sealed]
  /// is shorter than the tag or longer than [AeadRecordSpec.maxRecordLength]
  /// plus the tag, or when OpenSSL fails to decrypt, and [StateError] when
  /// OpenSSL returns a wrong length. A key change that fails throws what
  /// building the next cipher threw: with OpenSSL, `AtEncryptionException` or
  /// [StateError]. After any of these, every later [open] throws [StateError],
  /// as it does after [dispose].
  Uint8List open(Uint8List sealed, {Uint8List? aad}) {
    if (_poisoned) {
      throw StateError('AeadRecordOpener is poisoned by an earlier failure');
    }
    _schedule.checkLive('AeadRecordOpener');
    final Uint8List plain;
    try {
      if (sealed.length >
          AeadRecordSpec.maxRecordLength + AeadRecordCipher.tagLength) {
        throw AtDecryptionException('record of ${sealed.length} bytes is '
            'longer than ${AeadRecordSpec.maxRecordLength} bytes plus the tag');
      }
      plain = _schedule
          .cipherFor(_records)
          .open(sealed, nonce: _nonce.at(_records), aad: aad);
    } catch (_) {
      _poisoned = true;
      rethrow;
    }
    _records++;
    return plain;
  }

  /// Overwrites the held secret and releases the key and any native resources.
  /// Safe to call repeatedly.
  void dispose() => _schedule.dispose();
}

/// The current epoch's secret and cipher, advanced one epoch at a time.
final class _KeySchedule {
  final AeadRecordCipherMaker _makeCipher;
  final int _recordsPerKey;
  Uint8List _secret;
  AeadRecordCipher _cipher;
  int _epoch = 0;
  bool _disposed = false;

  _KeySchedule._(
      this._makeCipher, this._recordsPerKey, this._secret, this._cipher);

  /// Copies [secret] and builds epoch 0's cipher.
  factory _KeySchedule(
      Uint8List secret, AeadRecordCipherMaker makeCipher, int recordsPerKey) {
    final Uint8List copy = Uint8List.fromList(secret);
    final AeadRecordCipher cipher;
    try {
      cipher = _cipherFrom(copy, makeCipher);
    } catch (_) {
      copy.fillRange(0, copy.length, 0);
      rethrow;
    }
    return _KeySchedule._(makeCipher, recordsPerKey, copy, cipher);
  }

  static AeadRecordCipher _cipherFrom(
      Uint8List secret, AeadRecordCipherMaker makeCipher) {
    final Uint8List key = aeadRecordKeyOf(secret);
    try {
      return makeCipher(key);
    } finally {
      key.fillRange(0, key.length, 0);
    }
  }

  void checkLive(String owner) {
    if (_disposed) throw StateError('$owner used after dispose');
  }

  /// Returns the cipher for record [n], first moving to its epoch.
  AeadRecordCipher cipherFor(int n) {
    while (_epoch < n ~/ _recordsPerKey) {
      _ratchet();
    }
    return _cipher;
  }

  void _ratchet() {
    final Uint8List next = aeadRecordNextSecret(_secret);
    final AeadRecordCipher cipher;
    try {
      cipher = _cipherFrom(next, _makeCipher);
    } catch (_) {
      next.fillRange(0, next.length, 0);
      dispose();
      rethrow;
    }
    _cipher.dispose();
    _secret.fillRange(0, _secret.length, 0);
    _secret = next;
    _cipher = cipher;
    _epoch++;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cipher.dispose();
    _secret.fillRange(0, _secret.length, 0);
  }
}

void _checkSecret(Uint8List secret) {
  if (secret.length != AeadRecordSpec.secretLength) {
    throw ArgumentError.value(secret.length, 'secret',
        'must be ${AeadRecordSpec.secretLength} bytes');
  }
}

void _checkRecordsPerKey(int recordsPerKey) {
  if (recordsPerKey < 1) {
    throw ArgumentError.value(
        recordsPerKey, 'recordsPerKey', 'must be at least 1');
  }
}

/// Builds a sealer whose epochs' ciphers [makeCipher] builds, checking every
/// argument before the first cipher is made.
AeadRecordSealer aeadRecordSealerWith(AeadRecordCipherMaker makeCipher,
    {required Uint8List secret,
    required Uint8List iv,
    int recordsPerKey = AeadRecordSpec.recordsPerKey}) {
  _checkSecret(secret);
  _checkRecordsPerKey(recordsPerKey);
  final AeadRecordNonce nonce = AeadRecordNonce(iv);
  return AeadRecordSealer._(
      _KeySchedule(secret, makeCipher, recordsPerKey), nonce);
}

/// Builds an opener whose epochs' ciphers [makeCipher] builds, checking
/// every argument before the first cipher is made.
AeadRecordOpener aeadRecordOpenerWith(AeadRecordCipherMaker makeCipher,
    {required Uint8List secret,
    required Uint8List iv,
    int recordsPerKey = AeadRecordSpec.recordsPerKey}) {
  _checkSecret(secret);
  _checkRecordsPerKey(recordsPerKey);
  final AeadRecordNonce nonce = AeadRecordNonce(iv);
  return AeadRecordOpener._(
      _KeySchedule(secret, makeCipher, recordsPerKey), nonce);
}

/// The live buffer holding the current epoch's secret of [sealerOrOpener].
@visibleForTesting
Uint8List aeadRecordHeldSecret(Object sealerOrOpener) =>
    switch (sealerOrOpener) {
      AeadRecordSealer s => s._schedule._secret,
      AeadRecordOpener o => o._schedule._secret,
      _ => throw ArgumentError.value(sealerOrOpener, 'sealerOrOpener'),
    };
