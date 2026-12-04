import 'package:at_commons/at_commons.dart' show AtEncryptionException;

/// A write that cannot be sealed under the scheme asked of it: the crypto
/// provider its caller named cannot handle the key, or the destination
/// advertises no key under an algorithm this client seals to.
class SealingSchemeMismatchException extends AtEncryptionException {
  SealingSchemeMismatchException(super.message);
}
