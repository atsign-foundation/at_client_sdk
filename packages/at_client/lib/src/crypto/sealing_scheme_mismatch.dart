import 'package:at_commons/at_commons.dart' show AtEncryptionException;

/// A write that cannot be sealed under the scheme asked of it: the crypto
/// provider its caller named cannot handle the key, the destination
/// advertises no key under an algorithm this client seals to, or the
/// generation a sender's own record names is a key of another algorithm.
class SealingSchemeMismatchException extends AtEncryptionException {
  SealingSchemeMismatchException(super.message);
}
