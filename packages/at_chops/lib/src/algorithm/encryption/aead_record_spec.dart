/// What another implementation must match to exchange records with
/// `AeadRecordSealer` and `AeadRecordOpener`.
///
/// Each direction of a connection starts from its own [secretLength]-byte
/// secret_0 and a 12-byte iv, and numbers its records from 0. The numbering
/// never restarts.
///
/// - **Key schedule.** Epoch e covers record numbers `e * recordsPerKey` to
///   `(e + 1) * recordsPerKey - 1` and uses key_e =
///   HKDF-SHA256-Expand(secret_e, [keyLabel], 32), where secret_{e+1} =
///   HKDF-SHA256-Expand(secret_e, [updateLabel], 32). Each is one HMAC-SHA256
///   of the label's ASCII bytes followed by 0x01. The algorithm, AES-256-GCM
///   or ChaCha20-Poly1305, does not enter the derivation.
/// - **Nonce.** For record n it is iv XOR (4 zero bytes then n as 8
///   big-endian bytes).
/// - **Record.** The ciphertext then the 16-byte tag, and nothing else.
/// - **Associated data.** The caller's, for each record: it is authenticated,
///   not sent.
abstract final class AeadRecordSpec {
  /// Length in bytes of secret_0 and of every derived secret and key.
  static const int secretLength = 32;

  /// Records sealed under one key before the next is derived.
  static const int recordsPerKey = 65536;

  /// The HKDF info, as ASCII bytes, that derives an epoch's cipher key.
  static const String keyLabel = 'at_chops aead record key';

  /// The HKDF info, as ASCII bytes, that derives the next epoch's secret.
  static const String updateLabel = 'at_chops aead record secret';

  /// The most plaintext bytes in one record.
  static const int maxRecordLength = 65536;
}
