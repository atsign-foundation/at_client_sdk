import 'dart:typed_data';

import 'package:at_chops/src/algorithm/encryption/aead_algorithm.dart';

export 'package:at_chops/src/algorithm/encryption/aead_algorithm.dart';

/// An AEAD cipher kept for the life of a connection, sealing and opening one
/// record per call under a key fixed at construction.
///
/// A record is exactly `ciphertext || tag`, with the [tagLength]-byte tag and
/// nothing else added, so it matches the one-shot AES-256-GCM and
/// ChaCha20-Poly1305 classes byte for byte. The caller supplies a fresh
/// [nonceLength]-byte nonce per record and must never repeat one under a key.
abstract class AeadRecordCipher {
  /// Key length in bytes for every [AeadAlgorithm].
  static const int keyLength = 32;

  /// Nonce length in bytes for every [AeadAlgorithm].
  static const int nonceLength = 12;

  /// Tag length in bytes for every [AeadAlgorithm].
  static const int tagLength = 16;

  /// The algorithm this cipher implements.
  AeadAlgorithm get algorithm;

  /// Seals [plaintext] under [nonce] and returns `ciphertext || tag`.
  ///
  /// [aad] is authenticated but not encrypted; null and empty are the same.
  /// Throws [ArgumentError] for a nonce that is not [nonceLength] bytes and
  /// [StateError] after [dispose].
  Uint8List seal(Uint8List plaintext,
      {required Uint8List nonce, Uint8List? aad});

  /// Opens `ciphertext || tag` and returns the plaintext once the tag
  /// verifies.
  ///
  /// Throws `AtDecryptionException` when the tag does not verify or [sealed]
  /// is shorter than [tagLength], and returns no plaintext.
  Uint8List open(Uint8List sealed, {required Uint8List nonce, Uint8List? aad});

  /// Releases the key and any native resources. Safe to call repeatedly.
  void dispose();
}
