/// The AEAD algorithms `AeadRecordSealer` and `AeadRecordOpener` support.
enum AeadAlgorithm {
  /// AES-256-GCM (NIST SP 800-38D).
  aes256Gcm,

  /// ChaCha20-Poly1305 (RFC 8439).
  chacha20Poly1305,
}
