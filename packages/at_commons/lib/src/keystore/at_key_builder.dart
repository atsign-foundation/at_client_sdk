import 'package:at_commons/at_commons.dart';

/// Builder to build instances of AtKey's
abstract class KeyBuilder {
  /// Returns an instance of AtKey
  AtKey build();

  /// Validates AtKey and throws Exception for a given issue
  void validate();

  /// Set simple key without any namespace. For example "phone", "email" etc...
  /// This is required.
  void key(String key);

  /// Each app should write to a specific namespace.
  /// This is required.
  void namespace(String namespace);

  /// Sets the key's lifetime in milliseconds, counted from the write, or from
  /// the start time when there is one; `0` means no expiry.
  void timeToLive(int ttl);

  /// Sets the delay in milliseconds, counted from the write, before the key
  /// becomes available.
  void timeToBirth(int ttb);

  /// Set the current AtSign
  /// This is required.
  void sharedBy(String atSign);
}
